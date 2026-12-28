#include <Limelight-internal.h>
#include <time.h>
#undef NDEBUG
#include <assert.h>
#include <stdio.h>

extern int bm_audio_timeout(SOCKET, int, uint32_t *);
extern int bm_video_timeout(SOCKET, int);
extern void bm_audio_join(PLT_THREAD *);
extern void bm_video_join(PLT_THREAD *);
extern void bm_ping_wait(PLT_THREAD *, uint32_t);
extern void bm_rtp_ready(bool);
extern bool bm_audio_early_start(void);
extern int bm_audio_receive(SOCKET, char *, int, bool, struct sockaddr_storage *, SOCKADDR_LEN *);

static PLT_THREAD worker;
static SOCKET late = INVALID_SOCKET;
static unsigned joins, wakes, waits;
static uint64_t now, tick;
static bool pinging, handshakeEnds;
static uint32_t dropping;

bool PltIsThreadInterrupted(PLT_THREAD *thread) { return atomic_load(&thread->cancelled); }
void PltJoinThread(PLT_THREAD *thread) {
    assert(thread == &worker && PltIsThreadInterrupted(thread));
    joins++;
    if (late != INVALID_SOCKET) assert(!bm_audio_timeout(late, 100, &dropping));
}
int setNonFatalRecvTimeoutMs(SOCKET s, int ms) {
    assert(ms == 100);
    struct timeval timeout = {.tv_usec = ms * 1000};
    return setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
}
int test_wake(pthread_cond_t *cond) {
    (void)cond;
    wakes++;
    return 0;
}
uint64_t test_clock(clockid_t id) {
    assert(id == CLOCK_UPTIME_RAW);
    return now += tick;
}
int test_wait(pthread_cond_t *cond, pthread_mutex_t *lock, const struct timespec *left) {
    (void)cond;
    if (pinging) {
        if (!handshakeEnds) {
            now += left->tv_sec * 1000000000 + left->tv_nsec;
            return ETIMEDOUT;
        }
        handshakeEnds = false;
        now += 200000000;
        unsigned before = wakes;
        assert(!pthread_mutex_unlock(lock));
        bm_rtp_ready(true);
        assert(wakes == before + 1);
        assert(!pthread_mutex_lock(lock));
        return 0;
    }
    assert(left->tv_sec == 0 && left->tv_nsec == (waits ? 300000000 : 500000000));
    now += 200000000;
    if (++waits == 2) atomic_store(&worker.cancelled, true);
    return 0; // Another stream's broadcast, then this worker's stop.
}

static int localSocket(int family) {
    int fd = socket(family, SOCK_DGRAM, 0);
    assert(fd >= 0);
    if (family == AF_INET) {
        struct sockaddr_in sa = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
        assert(!bind(fd, (struct sockaddr *)&sa, sizeof(sa)));
    } else {
        struct sockaddr_in6 sa = {.sin6_family = AF_INET6, .sin6_addr = in6addr_loopback};
        assert(!bind(fd, (struct sockaddr *)&sa, sizeof(sa)));
    }
    return fd;
}

static void checkReceiver(int fd, bool stopped) {
    // The socket stays open until Moonlight closes it after the join.
    char byte;
    ssize_t got = recv(fd, &byte, 1, MSG_DONTWAIT);
    if (stopped) assert(got == 0);
    else assert(got == -1 && errno == EAGAIN);
}

static unsigned pingGap(void) {
    uint64_t start = now;
    bm_ping_wait(&worker, 500);
    return (unsigned)((now - start) / 1000000);
}

// Each connection starts new ping threads, so run each stream on its own.
static void *pingAudio(void *unused) {
    (void)unused;
    assert(pingGap() == 500);
    handshakeEnds = true;
    assert(pingGap() == 200); // Ends with the handshake, not the interval.
    for (int i = 0; i < 9; i++) assert(pingGap() == 100);
    for (int i = 0; i < 9; i++) assert(pingGap() == 500);
    return NULL;
}
static void *pingVideo(void *unused) {
    (void)unused;
    for (int i = 0; i < 9; i++) assert(pingGap() == 100);
    for (int i = 0; i < 9; i++) assert(pingGap() == 500);
    return NULL;
}
static void *pingOther(void *unused) {
    (void)unused;
    for (int i = 0; i < 20; i++) assert(pingGap() == 500);
    return NULL;
}
static void run(void *(*body)(void *)) {
    pthread_t thread;
    assert(!pthread_create(&thread, NULL, body, NULL) && !pthread_join(thread, NULL));
}

static void checkPings(void) {
    pinging = true;
    for (int session = 0; session < 2; session++) {
        bm_rtp_ready(false);
        assert(!bm_audio_early_start());
        run(pingOther); // A handshake that failed, or a host other than Sunshine.
        run(pingAudio);
        assert(bm_audio_early_start());
        run(pingVideo);
    }
    bm_rtp_ready(false);
    pinging = false;
}

int recvUdpSocket(SOCKET s, char *data, int size, bool useSelect,
                  struct sockaddr_storage *from, SOCKADDR_LEN *fromSize) {
    assert(!useSelect && !from && !fromSize);
    ssize_t got = recv(s, data, size, 0);
    return got < 0 && errno == EAGAIN ? 0 : (int)got;
}

static int peer; // Sends to the audio socket under test.
static void sendPackets(char first, int count, size_t size) {
    char packet[64] = {0};
    for (int i = 0; i < count; i++) {
        packet[0] = (char)(first + i);
        assert(send(peer, packet, size, 0) == (ssize_t)size);
    }
}

// The next packet's first byte, 0 for a timeout or -1 for an error.
static int receive(int s) {
    char data[64];
    int got = bm_audio_receive(s, data, sizeof(data), false, NULL, NULL);
    return got > 0 ? data[0] : got;
}

// Act while the hook waits for a gap.
static enum { Quiet, Burst, Stop, Fail } event;
static unsigned gaps;
int test_poll(struct pollfd *fd, nfds_t count, int ms) {
    assert(count == 1 && fd->events == POLLIN && ms == 3);
    gaps++;
    if (event == Burst) sendPackets(101, 10, 32);
    if (event == Stop) bm_audio_join(&worker);
    if (event == Fail) assert(!close(fd->fd));
    event = Quiet;
    fd_set set;
    FD_ZERO(&set);
    FD_SET(fd->fd, &set);
    return select(fd->fd + 1, &set, NULL, NULL, &(struct timeval){0});
}

// Unlike loopback UDP, a local pair delivers before send returns.
static int audioSocket(void) {
    int pair[2];
    assert(!socketpair(AF_UNIX, SOCK_DGRAM, 0, pair));
    peer = pair[1];
    dropping = 100;
    assert(!bm_audio_timeout(pair[0], 100, &dropping));
    return pair[0];
}
static void closeSockets(int s) { assert(!close(s) && !close(peer)); }

static void checkDiscard(void) {
    // Leave a host other than Sunshine to the core's fixed discard.
    int s = audioSocket();
    assert(dropping == 100);
    sendPackets(1, 3, 32);
    for (int i = 1; i <= 3; i++) assert(receive(s) == i);
    assert(receive(s) == 0 && !gaps);
    closeSockets(s);

    for (int session = 0; session < 2; session++) {
        bm_rtp_ready(true);
        s = audioSocket();
        assert(dropping == 0);
        assert(receive(s) == 0 && !gaps); // Silence keeps the discard armed.
        sendPackets(1, 1, 4); // So does a runt.
        assert(receive(s) == 1);
        // A slow audio device leaves packets waiting, and more can arrive in
        // a burst. Drop all but the last, only once.
        sendPackets(1, 20, 32);
        event = Burst;
        assert(receive(s) == 110);
        gaps = 0;
        sendPackets(1, 9, 32);
        for (int i = 1; i <= 9; i++) assert(receive(s) == i);
        assert(receive(s) == 0 && !gaps);
        closeSockets(s);
        bm_rtp_ready(false);
    }

    // Without a gap the discard ends after 500 ms, as it does in the core.
    bm_rtp_ready(true);
    s = audioSocket();
    sendPackets(1, 20, 32);
    tick = 100000000;
    assert(receive(s) == 5 && receive(s) == 6);
    tick = 0;
    closeSockets(s);

    // Stop or fail in the middle. The core sees either on a later read.
    s = localSocket(AF_INET);
    peer = localSocket(AF_INET);
    struct sockaddr_in to;
    socklen_t size = sizeof(to);
    assert(!getsockname(s, (struct sockaddr *)&to, &size) && !connect(peer, (struct sockaddr *)&to, size));
    assert(!bm_audio_timeout(s, 100, &dropping));
    sendPackets(1, 5, 32);
    event = Stop;
    assert(receive(s) == 1);
    checkReceiver(s, true);
    assert(receive(s) == 0 && receive(s) == 0);
    closeSockets(s);
    s = audioSocket();
    sendPackets(1, 5, 32);
    event = Fail;
    assert(receive(s) == 1);
    assert(receive(s) == -1 && errno == EBADF && !close(peer));
    bm_rtp_ready(false);
}

int main(void) {
    checkPings();
    bm_ping_wait(&worker, 500);
    bm_ping_wait(&worker, 500); // Interrupted before the wait.
    assert(waits == 2);
    checkDiscard();
    joins = wakes = 0;

    int a = localSocket(AF_INET), v = localSocket(AF_INET6);
    assert(!bm_audio_timeout(a, 100, &dropping) && !bm_video_timeout(v, 100));
    checkReceiver(a, false);
    checkReceiver(v, false);
    bm_audio_join(&worker);
    checkReceiver(a, true);
    checkReceiver(v, false);
    bm_video_join(&worker);
    checkReceiver(v, true);
    assert(!close(a) && !close(v));

    // A worker can publish its socket after cancellation but before the
    // join completes. Reuse that exact descriptor for an unrelated socket.
    late = localSocket(AF_INET);
    bm_audio_join(&worker);
    int next = localSocket(AF_INET6);
    assert(dup2(next, late) == late);
    int reused = late;
    late = INVALID_SOCKET;
    bm_audio_join(&worker);
    bm_video_join(&worker);
    checkReceiver(reused, false);
    assert(!close(reused) && !close(next));
    // If the socket can't take a loopback peer, leave its timeout intact.
    int pair[2];
    assert(!socketpair(AF_UNIX, SOCK_DGRAM, 0, pair));
    assert(!bm_video_timeout(pair[0], 100));
    bm_video_join(&worker);
    checkReceiver(pair[0], false);
    assert(!close(pair[0]) && !close(pair[1]));
    assert(joins == 6 && wakes == joins);
    puts("PASS: first pings, audio backlog, interrupted RTP receivers, ping deadlines and descriptor reuse");
}
