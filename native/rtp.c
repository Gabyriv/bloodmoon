#include <PlatformSockets.h>
#include <PlatformThreads.h>
#include <time.h>

// Each receiver sets its timeout once, before testing its stop flag.
// Keep the live packet path in Moonlight, including its timeout fallback.
static atomic_int audioSocket = INVALID_SOCKET, videoSocket = INVALID_SOCKET;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;

int bm_audio_timeout(SOCKET s, int ms) {
    atomic_store(&audioSocket, s);
    return setNonFatalRecvTimeoutMs(s, ms);
}

int bm_video_timeout(SOCKET s, int ms) {
    atomic_store(&videoSocket, s);
    return setNonFatalRecvTimeoutMs(s, ms);
}

// Darwin rejects shutdown on unconnected UDP sockets. Once interrupted,
// give this socket a loopback peer so shutdown can wake recvfrom without
// sending a packet. On failure, the original receive timeout still applies.
static void interruptReceive(SOCKET s) {
    struct sockaddr_storage addr;
    socklen_t size = sizeof(addr);
    if (s == INVALID_SOCKET || getsockname(s, (struct sockaddr *)&addr, &size)) return;
    if (addr.ss_family == AF_INET) {
        ((struct sockaddr_in *)&addr)->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    } else if (addr.ss_family == AF_INET6) {
        struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)&addr;
        v6->sin6_addr = in6addr_loopback;
        v6->sin6_scope_id = 0;
    } else return;
    if (!connect(s, (struct sockaddr *)&addr, size)) shutdown(s, SHUT_RD);
}

// Avoid polling for cancellation every 50 ms during each 500 ms RTP
// ping interval. Another worker's shutdown must not send a ping early.
void bm_ping_wait(PLT_THREAD *thread, uint32_t ms) {
    pthread_mutex_lock(&lock);
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t deadline = now + (uint64_t)ms * 1000000;
    while (!PltIsThreadInterrupted(thread) && now < deadline) {
        uint64_t left = deadline - now;
        struct timespec timeout = { .tv_sec = left / 1000000000, .tv_nsec = left % 1000000000 };
        if (pthread_cond_timedwait_relative_np(&changed, &lock, &timeout)) break;
        now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    }
    pthread_mutex_unlock(&lock);
}

// The pinned audio and video paths interrupt their receiver before the
// first join. Moonlight retains ownership until all workers have exited.
static void joinMedia(PLT_THREAD *thread, atomic_int *slot) {
    if (PltIsThreadInterrupted(thread)) {
        interruptReceive(atomic_exchange(slot, INVALID_SOCKET));
        pthread_mutex_lock(&lock);
        pthread_cond_broadcast(&changed);
        pthread_mutex_unlock(&lock);
    }
    PltJoinThread(thread);
    // A late-starting worker can publish its socket after the exchange.
    // It sees the stop flag before receiving. Never carry it into a retry.
    atomic_store(slot, INVALID_SOCKET);
}

void bm_audio_join(PLT_THREAD *thread) { joinMedia(thread, &audioSocket); }
void bm_video_join(PLT_THREAD *thread) { joinMedia(thread, &videoSocket); }
