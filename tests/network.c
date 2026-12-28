#include "network.h"
#include "video.h"
#include <PlatformSockets.h>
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
extern int bm_socket_poll(struct pollfd *, nfds_t, int);
extern void bm_rtsp_retry_wait(uint32_t);
extern uint32_t bm_local_mtu(const struct ifaddrs *, const struct sockaddr_storage *);
STREAM_CONFIGURATION StreamConfig;
struct sockaddr_storage LocalAddr;
atomic_bool ConnectionInterrupted;
int AppVersionQuad[4];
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

static void *interrupt(void *unused) {
    (void)unused;
    usleep(50000);
    ConnectionInterrupted = true;
    // The interruption applies to the handshake thread alone.
    struct pollfd fd = {.fd = pairFds[1], .events = POLLOUT};
    assert(bm_socket_poll(&fd, 1, 1000) == 1 && (fd.revents & POLLOUT));
    return NULL;
}

// Stand in for the core's handshake using real sockets on this thread.
int performRtspHandshake(PSERVER_INFORMATION server) {
    assert(!rtpReady); // Never carried over from the last session.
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
    checkInterface();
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
    puts("PASS: RTSP cancellation, Sunshine readiness, thread QoS, video queue forwarding, packet gaps, timing and session reset");
    return 0;
}
