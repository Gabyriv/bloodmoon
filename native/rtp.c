#include <Limelight-internal.h>
#include <time.h>
#include "audio.h"

// Each receiver sets its timeout once, before testing its stop flag.
// Keep the live packet path in Moonlight, including its timeout fallback.
static atomic_int audioSocket = INVALID_SOCKET, videoSocket = INVALID_SOCKET;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;

// Sunshine registers a session at ANNOUNCE and ignores every earlier ping.
// It captures sound once a ping matches, so it has no backlog to discard.
// GFE needs a ping before PLAY and does send a backlog. It is never ready
// here, which leaves the core's own ping interval and discard in place.
static bool ready;
static enum { AudioLive, AudioWaiting, AudioDiscarded } audioStart; // Receiver only.

void bm_rtp_ready(bool value) {
    pthread_mutex_lock(&lock);
    ready = value;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
}

bool bm_audio_early_start(void) {
    pthread_mutex_lock(&lock);
    bool early = ready;
    pthread_mutex_unlock(&lock);
    return early;
}

int bm_audio_timeout(SOCKET s, int ms) {
    atomic_store(&audioSocket, s);
    pthread_mutex_lock(&lock);
    audioStart = ready ? AudioWaiting : AudioLive;
    pthread_mutex_unlock(&lock);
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

// The core discards the first 500 ms of audio. With Sunshine, discard only
// what arrived before the receiver started or is still arriving in a burst.
// Live packets are at least 5 ms apart, so a 3 ms gap ends it. Then report
// one timeout, which the core takes as proof that nothing older is queued.
int bm_audio_receive(SOCKET s, char *data, int size, bool useSelect,
                     struct sockaddr_storage *from, SOCKADDR_LEN *fromSize) {
    if (audioStart == AudioDiscarded) {
        audioStart = AudioLive;
        return 0;
    }
    int length = recvUdpSocket(s, data, size, useSelect, from, fromSize);
    if (audioStart != AudioWaiting || length <= 0) return length;
    struct pollfd fd = {.fd = s, .events = POLLIN};
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 500000000;
    while (poll(&fd, 1, 3) > 0 && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline) {
        ssize_t next = recv(s, data, size, MSG_DONTWAIT);
        if (next <= 0) break; // Stopped, or an error the next read reports.
        length = (int)next;
    }
    if (length >= (int)sizeof(RTP_PACKET)) audioStart = AudioDiscarded;
    return length;
}

// Avoid polling for cancellation every 50 ms during each 500 ms RTP
// ping interval. Another worker's shutdown must not send a ping early.
// Once Sunshine is ready, ping at once. Then repeat every 100 ms, up to
// ten pings per stream, so a lost one costs less picture or sound.
void bm_ping_wait(PLT_THREAD *thread, uint32_t ms) {
    static _Thread_local unsigned fast; // Each connection starts new threads.
    pthread_mutex_lock(&lock);
    const bool early = !ready;
    if (ready && fast < 9) {
        fast++;
        ms = 100;
    }
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t deadline = now + (uint64_t)ms * 1000000;
    while (!PltIsThreadInterrupted(thread) && !(early && ready) && now < deadline) {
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
