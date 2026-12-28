#include "network.h"
#include "video.h"
#include <poll.h>
// The core's own connectTcpSocket, with its waits hooked as in its build.
extern int bm_socket_poll(struct pollfd *, nfds_t, int);
#define poll bm_socket_poll
#define setSocketNonBlocking coreNonBlocking
#include <PlatformSockets.c>
#undef setSocketNonBlocking
#undef poll
#include <dlfcn.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_var.h>
#include <pthread.h>
#include <RtpVideoQueue.h>
#include <time.h>
#include <unistd.h>
#undef NDEBUG // Moonlight's private platform headers disable assertions.
#include <assert.h>
#include <stdio.h>

extern int bm_rtsp_handshake(PSERVER_INFORMATION);
extern void bm_rtsp_retry_wait(uint32_t);
extern SOCKET bm_rtsp_connect(struct sockaddr_storage *, SOCKADDR_LEN, unsigned short, int);
extern bool bm_address_held(const struct ifaddrs *, const struct sockaddr_storage *);
extern uint32_t bm_local_mtu(const struct ifaddrs *, const struct sockaddr_storage *);
STREAM_CONFIGURATION StreamConfig;
struct sockaddr_storage LocalAddr;
atomic_bool ConnectionInterrupted;
struct sockaddr_storage RemoteAddr;
SOCKADDR_LEN AddrLen;
uint16_t RtspPortNumber;
int AppVersionQuad[4];
LiLogMessage LogMessageCb;
static int pairFds[2], handshakeResult = 27;
static bool rtpReady;
void bm_rtp_ready(bool value) { rtpReady = value; }

static void checkInterface(void) {
    struct sockaddr link = {.sa_family = AF_LINK};
    struct if_data wired = {.ifi_mtu = 1500}, tunnel = {.ifi_mtu = 1280};
    struct sockaddr_in lan = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(0x0a000008)};
    struct sockaddr_in vpn = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(0x0a000009)};
    struct sockaddr_in6 v6 = {.sin6_family = AF_INET6, .sin6_scope_id = 7};
    assert(inet_pton(AF_INET6, "fe80::3", &v6.sin6_addr) == 1);
    struct ifaddrs list[] = {
        {.ifa_name = "net", .ifa_addr = &link, .ifa_data = &wired},
        {.ifa_name = "tunnel", .ifa_addr = (struct sockaddr *)&vpn},
        {.ifa_name = "tunnel", .ifa_addr = (struct sockaddr *)&v6},
        {.ifa_name = "net", .ifa_addr = (struct sockaddr *)&lan},
        {.ifa_name = "tunnel", .ifa_addr = &link, .ifa_data = &tunnel},
        {0},
    };
    for (unsigned i = 0; i + 1 < sizeof(list) / sizeof(*list); i++) {
        list[i].ifa_flags = IFF_UP;
        list[i].ifa_next = &list[i + 1];
    }
    struct sockaddr_storage local = {0};
    memcpy(&local, &lan, sizeof(lan));
    assert(bm_local_mtu(list, &local) == 1500); // Unrelated tunnel.
    memcpy(&local, &vpn, sizeof(vpn));
    assert(bm_local_mtu(list, &local) == 1280);
    list[3].ifa_addr = (struct sockaddr *)&vpn;
    assert(!bm_local_mtu(list, &local)); // Ambiguous source.
    list[3].ifa_flags = 0;
    assert(bm_local_mtu(list, &local) == 1280);
    memcpy(&local, &v6, sizeof(v6));
    assert(bm_local_mtu(list, &local) == 1280);
    v6.sin6_scope_id++;
    assert(!bm_local_mtu(list, &local));
    v6.sin6_scope_id--;
    list[4].ifa_data = NULL;
    assert(!bm_local_mtu(list, &local) && !bm_local_mtu(NULL, &local));
}

static struct sockaddr_storage address(const char *text, unsigned scope) {
    struct sockaddr_storage result = {0};
    struct sockaddr_in *v4 = (struct sockaddr_in *)&result;
    struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)&result;
    if (inet_pton(AF_INET, text, &v4->sin_addr) == 1) v4->sin_family = AF_INET;
    else {
        assert(inet_pton(AF_INET6, text, &v6->sin6_addr) == 1);
        v6->sin6_family = AF_INET6;
        v6->sin6_scope_id = scope;
    }
    return result;
}

static bool held(const struct ifaddrs *list, const char *text, unsigned scope) {
    struct sockaddr_storage local = address(text, scope);
    return bm_address_held(list, &local);
}

static void checkAddress(void) {
    struct sockaddr link = {.sa_family = AF_LINK};
    struct sockaddr_storage lan = address("10.0.0.8", 0), v6 = address("2001:db8::8", 0), local = address("fe80::3", 7);
    struct ifaddrs list[] = {
        {.ifa_name = "net", .ifa_addr = &link}, {.ifa_name = "none"},
        {.ifa_name = "net", .ifa_addr = (struct sockaddr *)&lan},
        {.ifa_name = "net", .ifa_addr = (struct sockaddr *)&v6},
        {.ifa_name = "net", .ifa_addr = (struct sockaddr *)&local},
    };
    for (unsigned i = 0; i + 1 < sizeof(list) / sizeof(*list); i++) list[i].ifa_next = &list[i + 1];
    assert(held(list, "10.0.0.8", 0) && !held(list, "10.0.0.9", 0) && !held(NULL, "10.0.0.8", 0));
    assert(held(list, "::ffff:10.0.0.8", 0) && !held(list, "::ffff:10.0.0.9", 0));
    // A new temporary address doesn't matter until macOS removes the old one.
    assert(held(list, "2001:db8::8", 0) && !held(list, "2001:db8::9", 0));
    assert(held(list, "fe80::3", 7) && held(list, "fe80::3", 0) && held(list, "fe80::3", 8) && !held(list, "fe80::4", 7));
    // Without a known local address there is nothing to lose.
    assert(held(list, "0.0.0.0", 0) && held(list, "::", 0) && held(list, "::ffff:0.0.0.0", 0));
    assert(bm_address_held(NULL, &(struct sockaddr_storage){0}));
    // The scope macOS itself reports for a link-local socket.
    struct sockaddr_storage scoped = address("fe80::1", if_nametoindex("lo0"));
    int s = socket(AF_INET6, SOCK_DGRAM, 0);
    struct ifaddrs *real;
    if (!bind(s, (struct sockaddr *)&scoped, sizeof(struct sockaddr_in6))) {
        socklen_t size = sizeof(scoped);
        assert(!getsockname(s, (struct sockaddr *)&scoped, &size) && !getifaddrs(&real));
        assert(bm_address_held(real, &scoped));
        freeifaddrs(real);
    }
    close(s);
}

static bool moved(int looks) {
    while (looks-- && !bm_host_moved(true)) usleep(10000);
    return bm_host_moved(true);
}

// 192.0.2.1 is reserved for documentation, so no Mac has it.
static void checkMove(void) {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in host = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof(host);
    assert(!bind(listener, (struct sockaddr *)&host, size) && !getsockname(listener, (struct sockaddr *)&host, &size));
    memcpy(&RemoteAddr, &host, sizeof(host));
    AddrLen = sizeof(host);
    RtspPortNumber = ntohs(host.sin_port);
    LocalAddr = address("192.0.2.1", 0);
    int before = dup(listener);
    close(before);
    assert(!moved(5)); // Bound but not listening, like a host out of reach.
    assert(!listen(listener, 4) && !bm_host_moved(false));
    assert(moved(20));
    LocalAddr = address("127.0.0.1", 0); // It came back.
    assert(!moved(5));
    LocalAddr = address("192.0.2.1", 0);
    assert(!bm_host_moved(true) && moved(20)); // An old answer doesn't count again.
    assert(!bm_host_moved(false));
    int after = dup(listener);
    assert(after == before && !close(after)); // Nothing left open.
    close(listener);
}

static void *interrupt(void *unused) {
    (void)unused;
    usleep(50000);
    ConnectionInterrupted = true;
    // The interruption applies to the handshake thread alone.
    struct pollfd fd = {.fd = pairFds[1], .events = POLLOUT};
    assert(bm_socket_poll(&fd, 1, 1000) == 1 && (fd.revents & POLLOUT));
    return NULL;
}

// A host for the handshake's connections. Unless it is Serial, it waits for the
// one opened ahead before it answers. It then closes (Drop), aborts (Reset) or
// talks on (Hello) that spare, or answers so late (Slow) that it is too old.
// Or a call on this Mac fails: the spare has an error (Broken), its error can't
// be read (Unknown), or it can't stop (Stuck) or start (Blocking) blocking.
enum { Requests = 7 };
typedef enum { Async, Serial, Drop, Reset, Hello, Refused, Silent, Slow, Broken, Unknown, Stuck,
               Blocking, GFE, Fail, Interrupt, Cases } Case;
static Case mode;
static int listener, requests, accepted, connects, idleAtEnd, spareFd;
static uint64_t clockOffset;

uint64_t clock_gettime_nsec_np(clockid_t id) {
    struct timespec now;
    clock_gettime(id, &now);
    return now.tv_sec * 1000000000ull + now.tv_nsec + clockOffset;
}

// Fail the first attempt to open each spare without the host's help.
int connect(int fd, const struct sockaddr *address, socklen_t length) {
    static int (*real)(int, const struct sockaddr *, socklen_t);
    if (!real) real = (typeof(real))dlsym(RTLD_NEXT, "connect");
    struct sockaddr_in other = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof(other);
    spareFd = ++connects % 2 ? -1 : fd; // The next socket can reuse its number.
    if (connects % 2 == 0 && mode == Refused) {
        other.sin_port = htons(1); // Reserved, so nothing listens there.
        return real(fd, (struct sockaddr *)&other, size);
    }
    if (connects % 2 == 0 && mode == Silent) { // Bound without listening, so never answered.
        static int silent;
        if (!silent) {
            silent = socket(AF_INET, SOCK_STREAM, 0);
            assert(!bind(silent, (struct sockaddr *)&other, size));
        }
        assert(!getsockname(silent, (struct sockaddr *)&other, &size));
        return real(fd, (struct sockaddr *)&other, size);
    }
    return real(fd, address, length);
}

int getsockopt(int fd, int level, int name, void *value, socklen_t *size) {
    static int (*real)(int, int, int, void *, socklen_t *);
    if (!real) real = (typeof(real))dlsym(RTLD_NEXT, "getsockopt");
    bool failing = (mode == Broken || mode == Unknown) && fd == spareFd && level == SOL_SOCKET && name == SO_ERROR;
    if (failing && mode == Unknown) {
        errno = EINVAL;
        return -1;
    }
    int result = real(fd, level, name, value, size);
    if (failing) *(int *)value = ECONNRESET;
    return result;
}

// Only the spare gets here. The core's connect uses its own copy above.
int setSocketNonBlocking(SOCKET s, bool enabled) {
    if (mode == (enabled ? Blocking : Stuck)) return -1;
    return coreNonBlocking(s, enabled);
}

static bool readable(int fd, int timeout) {
    struct pollfd wait = {.fd = fd, .events = POLLIN};
    return poll(&wait, 1, timeout) == 1;
}

static int acceptOne(void) {
    assert(readable(listener, 2000));
    int fd = accept(listener, NULL, NULL);
    assert(fd >= 0);
    accepted++;
    return fd;
}

static void *serve(void *unused) {
    (void)unused;
    int next = -1, last = mode == Fail || mode == Interrupt ? 3 : Requests;
    while (requests < last) {
        int fd = next >= 0 ? next : acceptOne();
        next = -1;
        char request;
        ssize_t got = recv(fd, &request, 1, 0);
        if (got <= 0) { // A spare that was given up.
            assert(mode == Hello || (mode >= Slow && mode <= Stuck));
            close(fd);
            continue;
        }
        assert(request == '1' + requests++); // In order, once each.
        bool more = requests < Requests && mode != GFE && mode != Refused && mode != Silent && mode != Blocking;
        if (more && mode != Serial) next = acceptOne();
        if (more && mode == Hello) send(next, "?", 1, 0);
        if (more && (mode == Drop || mode == Reset)) {
            struct linger abort = {.l_onoff = mode == Reset};
            setsockopt(next, SOL_SOCKET, SO_LINGER, &abort, sizeof(abort));
            close(next);
            next = -1;
        }
        if (mode == Slow) clockOffset += 1100000000;
        if (mode == GFE || mode == Blocking) assert(!readable(listener, 5));
        send(fd, &request, 1, 0);
        close(fd);
    }
    // Nothing may be left over, or arrive, once the last request is answered.
    if (next >= 0) {
        char byte;
        assert(readable(next, 2000) && recv(next, &byte, 1, 0) == 0);
        close(next);
        idleAtEnd++;
    }
    assert(!readable(listener, 5));
    return NULL;
}

// The part of the core's transactRtspMessageTcp around its sockets.
static int transact(void) {
    for (int i = 0; i < Requests; i++) {
        if (ConnectionInterrupted) return EINTR;
        SOCKET s = bm_rtsp_connect(&RemoteAddr, AddrLen, RtspPortNumber, 10);
        assert(s != INVALID_SOCKET);
        int value = 0;
        socklen_t size = sizeof(value);
        assert(!(fcntl(s, F_GETFL) & O_NONBLOCK));
        assert(!getsockopt(s, IPPROTO_TCP, TCP_NOOPT, &value, &size) && value);
        assert(!getsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &value, &size) && value);
        char request = '1' + i, reply[2];
        assert(send(s, &request, 1, 0) == 1);
        assert(recv(s, reply, 1, 0) == 1 && *reply == request && !recv(s, reply, 1, 0));
        closeSocket(s);
        if (mode == Fail && i == 2) return 27;
        if (mode == Interrupt && i == 2) ConnectionInterrupted = true;
    }
    return 0;
}

static int openFiles(void) {
    int count = 0;
    for (int fd = 0; fd < 256; fd++) count += fcntl(fd, F_GETFD) >= 0;
    return count;
}

static void checkConnections(void) {
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof(address);
    listener = socket(AF_INET, SOCK_STREAM, 0);
    assert(!bind(listener, (struct sockaddr *)&address, size) && !listen(listener, 8));
    assert(!getsockname(listener, (struct sockaddr *)&address, &size));
    memcpy(&RemoteAddr, &address, size);
    AddrLen = size;
    RtspPortNumber = ntohs(address.sin_port);
    int before = 0;
    for (int i = 0; i < 2 * Cases; i++) { // Twice, for what one case leaves for the next.
        mode = i % Cases;
        AppVersionQuad[3] = mode == GFE ? 0 : -1;
        requests = accepted = connects = idleAtEnd = 0;
        spareFd = -1;
        ConnectionInterrupted = false;
        pthread_t host;
        assert(!pthread_create(&host, NULL, serve, NULL));
        int result = bm_rtsp_handshake(NULL);
        assert(!pthread_join(host, NULL));
        bool early = mode == Fail || mode == Interrupt;
        bool wasted = mode >= Drop && mode <= Stuck; // Every spare had to be replaced.
        assert(result == (mode == Fail ? 27 : mode == Interrupt ? EINTR : 0));
        assert(requests == (early ? 3 : Requests) && idleAtEnd == early);
        assert(connects == (early ? 4 : wasted ? 2 * Requests - 1 : Requests));
        assert(accepted == (mode == Refused || mode == Silent ? Requests : connects));
        if (i == Cases - 1) before = openFiles();
    }
    assert(openFiles() == before);
    ConnectionInterrupted = false;
    clockOffset = 0;
    close(listener);
    listener = 0;
}

// Stand in for the core's handshake using real sockets on this thread.
int performRtspHandshake(PSERVER_INFORMATION server) {
    assert(!rtpReady); // Never carried over from the last session.
    if (listener) return transact();
    if (server) return handshakeResult;
    struct pollfd fd = {.fd = pairFds[0], .events = POLLIN};
    assert(bm_socket_poll(&fd, 1, 5) == 0);
    fd.events = POLLOUT;
    assert(bm_socket_poll(&fd, 1, 1000) == 1 && (fd.revents & POLLOUT));
    fd.events = POLLIN;
    pthread_t worker;
    assert(!pthread_create(&worker, NULL, interrupt, NULL));
    assert(bm_socket_poll(&fd, 1, 1000) == -1 && errno == EINTR);
    assert(!pthread_join(worker, NULL));
    fd.events = POLLOUT;
    assert(bm_socket_poll(&fd, 1, 1000) == -1 && errno == EINTR);

    // A refusal has no socket left to poll. Keep its delay on a live
    // connection, but observe cancellation in the middle of a retry wait.
    ConnectionInterrupted = false;
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    bm_rtsp_retry_wait(40);
    assert(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start >= 40000000);
    assert(!pthread_create(&worker, NULL, interrupt, NULL));
    start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    bm_rtsp_retry_wait(1500);
    assert(ConnectionInterrupted && clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start < 1000000000);
    assert(!pthread_join(worker, NULL));
    return 27;
}

static void checkHandshake(void) {
    assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pairFds));
    rtpReady = true;
    AppVersionQuad[3] = -1;
    assert(bm_rtsp_handshake(NULL) == 27 && !rtpReady);
    // The same thread outside the handshake must still see normal readiness.
    struct pollfd fd = {.fd = pairFds[0], .events = POLLOUT};
    assert(bm_socket_poll(&fd, 1, 1000) == 1 && (fd.revents & POLLOUT));
    ConnectionInterrupted = false;
    close(pairFds[0]);
    close(pairFds[1]);
    // Only Sunshine gets faster pings and a shorter discard, and only once
    // the handshake has succeeded. Its version ends in a negative number.
    SERVER_INFORMATION server;
    for (int i = 0; i < 6; i++) {
        AppVersionQuad[3] = i % 3 == 2 ? 0 : -1;
        handshakeResult = i % 3 == 1 ? 27 : 0;
        assert(bm_rtsp_handshake(&server) == handshakeResult && rtpReady == (i % 3 == 0));
    }
}

extern int bm_name_thread(const char *);
static void *nameThread(void *name) {
    char actual[64];
    assert(!bm_name_thread(name));
    assert(!pthread_getname_np(pthread_self(), actual, sizeof(actual)) && !strcmp(actual, name));
    return (void *)(uintptr_t)qos_class_self();
}

static void checkThread(char *name, qos_class_t expected) {
    pthread_attr_t attr;
    pthread_t thread;
    void *class;
    assert(!pthread_attr_init(&attr) && !pthread_attr_set_qos_class_np(&attr, QOS_CLASS_UTILITY, 0));
    assert(!pthread_create(&thread, &attr, nameThread, name) && !pthread_join(thread, &class));
    assert((uintptr_t)class == expected);
    pthread_attr_destroy(&attr);
}

extern int bm_queue_video_packet(PRTP_VIDEO_QUEUE, PRTP_PACKET, int, PRTPV_QUEUE_ENTRY);
extern int bm_init_video_queue(PLINKED_BLOCKING_QUEUE, int);
extern int bm_offer_video_unit(PLINKED_BLOCKING_QUEUE, void *, PLINKED_BLOCKING_QUEUE_ENTRY);
static int calls;
static RTP_PACKET original;
static RTPV_QUEUE_ENTRY item;
static uint32_t roundTrip, history;
static int probes;

bool LiGetEstimatedRttInfo(uint32_t *rtt, uint32_t *variance) {
    assert(rtt && !variance);
    probes++;
    if (!roundTrip) return false;
    *rtt = roundTrip;
    return true;
}

uint32_t bm_video_decode_history(void) { return history; }

// Simulate the core switching to the next block. A rejected packet must
// never publish a sample, even with a single packet in the current block.
int RtpvAddPacket(PRTP_VIDEO_QUEUE queue, PRTP_PACKET packet, int length, PRTPV_QUEUE_ENTRY entry) {
    assert(packet == &original && entry == &item && length == 1008);
    calls++;
    if (calls == 1) return RTPF_RET_REJECTED;
    queue->bufferLowestSequenceNumber = 104;
    queue->receivedDataPackets = 1;
    queue->receivedParityPackets = 0;
    return RTPF_RET_QUEUED;
}

// Simulate just the pinned queue's capacity check. It does not wait to
// fill the queue before exposing an item to the decoder.
int LbqInitializeLinkedBlockingQueue(PLINKED_BLOCKING_QUEUE queue, int bound) {
    queue->sizeBound = bound;
    queue->currentSize = 0;
    return LBQ_SUCCESS;
}

int LbqGetItemCount(PLINKED_BLOCKING_QUEUE queue) { return queue->currentSize; }

int LbqOfferQueueItem(PLINKED_BLOCKING_QUEUE queue, void *data, PLINKED_BLOCKING_QUEUE_ENTRY entry) {
    assert(entry == &((PQUEUED_DECODE_UNIT)data)->entry);
    if (queue->currentSize == queue->sizeBound) return LBQ_BOUND_EXCEEDED;
    queue->currentSize++;
    return LBQ_SUCCESS;
}

static void checkQueue(int fps, int spacing, int size, int fragments, int expected) {
    bm_network_reset(fps);
    LINKED_BLOCKING_QUEUE queue = {0};
    assert(!bm_init_video_queue(&queue, 15));
    QUEUED_DECODE_UNIT frame = {.decodeUnit = {.fullLength = size}};
    LENTRY pieces[513] = {0};
    for (int i = 1; i < fragments; i++) pieces[i-1].next = &pieces[i];
    frame.decodeUnit.bufferList = pieces;
    for (int i = 0; i <= expected; i++) {
        frame.decodeUnit.enqueueTimeUs = 1000 + i * spacing;
        int status = bm_offer_video_unit(&queue, &frame, &frame.entry);
        assert(status == (i == expected ? LBQ_BOUND_EXCEEDED : LBQ_SUCCESS));
    }
    assert(queue.currentSize == expected && bm_network_snapshot().overflows == 1);
}

int main(void) {
    alarm(30);
    checkInterface();
    checkConnections();
    checkAddress();
    checkMove();
    checkHandshake();
    checkThread("VideoRecv", QOS_CLASS_USER_INTERACTIVE);
    checkThread("VideoDec", QOS_CLASS_USER_INTERACTIVE);
    checkThread("AudioRecv", QOS_CLASS_USER_INTERACTIVE);
    checkThread("ReqIdrFrame", QOS_CLASS_USER_INTERACTIVE);
    checkThread("InputSend", QOS_CLASS_UTILITY);
    checkQueue(120, 300, 5200, 7, 30);
    checkQueue(120, 8333, 5200, 7, 15);
    checkQueue(120, 300, 131073, 200, 15);
    checkQueue(120, 300, 5200, 513, 15);
    checkQueue(60, 300, 5200, 7, 15);
    assert(probes == 2);
    history = 0xffff;
    checkQueue(120, 300, 5200, 7, 30);
    roundTrip = 39;
    checkQueue(60, 300, 5200, 7, 15);
    roundTrip = 40;
    history = 0x7ff;
    checkQueue(120, 300, 5200, 7, 30);
    history = 0xfff;
    checkQueue(120, 300, 5200, 7, 40);
    checkQueue(60, 300, 5200, 7, 20);
    probes = 0;
    checkQueue(60, 16667, 5200, 7, 15);
    checkQueue(60, 300, 131073, 200, 15);
    checkQueue(60, 300, 5200, 513, 15);
    checkQueue(30, 300, 5200, 7, 15);
    assert(!probes);
    bm_network_reset(120);
    assert(!bm_network_snapshot().overflows);
    RTP_VIDEO_QUEUE q = { .bufferHighestSequenceNumber = 99, .bufferDataPackets = 5, .receivedDataPackets = 1 };
    assert(bm_queue_video_packet(&q, &original, 1008, &item) == RTPF_RET_REJECTED);
    assert(calls == 1 && bm_network_snapshot().loss.missing == 0);
    assert(bm_queue_video_packet(&q, &original, 1008, &item) == RTPF_RET_QUEUED);
    bloodmoon_PacketLoss loss = bm_network_snapshot().loss;
    assert(calls == 2 && loss.missing == 8 && loss.unseen == 4 && loss.short_blocks == 1);
    bm_network_frame(&(DECODE_UNIT){ .frameNumber = 5, .frameHostProcessingLatency = 20 });
    bm_network_frame(&(DECODE_UNIT){ .frameNumber = 8 });
    bm_network_status(CONN_STATUS_POOR);
    BMNetwork snapshot = bm_network_snapshot();
    assert(snapshot.poor && snapshot.delivery.frames == 2 && snapshot.delivery.gaps == 2);
    assert(snapshot.delivery.host_ms == 2);
    bm_network_reset(60);
    assert(!bm_network_snapshot().poor && !bm_network_snapshot().delivery.frames && !bm_network_snapshot().loss.missing);
    puts("PASS: lost local addresses, RTSP cancellation, connections opened ahead, Sunshine readiness, thread QoS, video queue forwarding, packet gaps, timing and session reset");
    return 0;
}
