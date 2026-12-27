#include <PlatformSockets.h>
#include <PlatformThreads.h>
#include <time.h>
#undef NDEBUG
#include <assert.h>
#include <stdio.h>

extern int bm_audio_timeout(SOCKET, int);
extern int bm_video_timeout(SOCKET, int);
extern void bm_audio_join(PLT_THREAD *);
extern void bm_video_join(PLT_THREAD *);
extern void bm_ping_wait(PLT_THREAD *, uint32_t);

static PLT_THREAD worker;
static SOCKET late = INVALID_SOCKET;
static unsigned joins, wakes, waits;
static uint64_t now;

bool PltIsThreadInterrupted(PLT_THREAD *thread) { return atomic_load(&thread->cancelled); }
void PltJoinThread(PLT_THREAD *thread) {
    assert(thread == &worker && PltIsThreadInterrupted(thread));
    joins++;
    if (late != INVALID_SOCKET) assert(!bm_audio_timeout(late, 100));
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
    return now;
}
int test_wait(pthread_cond_t *cond, pthread_mutex_t *lock, const struct timespec *left) {
    (void)cond;
    (void)lock;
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

int main(void) {
    bm_ping_wait(&worker, 500);
    bm_ping_wait(&worker, 500); // Interrupted before the wait.
    assert(waits == 2);

    int a = localSocket(AF_INET), v = localSocket(AF_INET6);
    assert(!bm_audio_timeout(a, 100) && !bm_video_timeout(v, 100));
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
    puts("PASS: interrupted RTP receivers, ping deadlines and descriptor reuse");
}
