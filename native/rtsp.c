#include <Limelight-internal.h>
#include <time.h>

// The core uses the same socket wait for connect, RTSP replies and media.
// Only the thread performing the handshake needs interruptible waits.
static _Thread_local bool handshaking;

int bm_rtsp_handshake(PSERVER_INFORMATION server) {
    handshaking = true;
    int result = performRtspHandshake(server);
    handshaking = false;
    return result;
}

// Cancellation sets the core's atomic flag. The worker remains the sole
// owner of the socket and preserves the original timeout if left alone.
int bm_socket_poll(struct pollfd *fds, nfds_t count, int timeoutMs) {
    if (!handshaking || timeoutMs <= 0) return poll(fds, count, timeoutMs);
    const uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + (uint64_t)timeoutMs * 1000000;
    while (!ConnectionInterrupted) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        if (now >= deadline) return 0;
        int remaining = (int)((deadline - now + 999999) / 1000000);
        int result = poll(fds, count, remaining < 25 ? remaining : 25);
        if (result != 0) return result;
    }
    errno = EINTR;
    return -1;
}
