#include <Limelight-internal.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_var.h>
#include <string.h>
#include <time.h>
#include "bloodmoon.h"

// The core uses the same socket wait for connect, RTSP replies and media.
// Only the thread performing the handshake needs interruptible waits.
static _Thread_local bool handshaking;
void bm_rtp_ready(bool);

// Each handshake request uses its own connection. The one for the next request
// opens while the current request is in flight.
enum { Requests = 7, SpareAgeMs = 1000 };
static SOCKET spare = INVALID_SOCKET;
static uint64_t spareStart;
static int connections;

static void closeSpare(void) {
    if (spare != INVALID_SOCKET) closeSocket(spare);
    spare = INVALID_SOCKET;
}

// The first half of the core's connectTcpSocket, which would wait.
static void openSpare(struct sockaddr_storage *host, SOCKADDR_LEN length, unsigned short port) {
    // createSocket ignores a failure to make it nonblocking, which would
    // hold up the current request here.
    spare = createSocket(host->ss_family, SOCK_STREAM, IPPROTO_TCP, false);
    if (spare == INVALID_SOCKET) return;
    if (setSocketNonBlocking(spare, true)) {
        closeSpare();
        return;
    }
    int on = 1;
    setsockopt(spare, IPPROTO_TCP, TCP_NOOPT, &on, sizeof(on));
    LC_SOCKADDR address;
    memcpy(&address, host, length);
    SET_PORT(&address, port);
    spareStart = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (connect(spare, (struct sockaddr *)&address, length) && errno != EINPROGRESS) closeSpare();
}

// Nothing has been sent on a spare, so any doubt about it only costs the
// connection the core would have made. One the host closed is readable. Wolf
// hangs up after 2.5 idle seconds, so never use one that is close to that.
static SOCKET takeSpare(void) {
    struct pollfd fd = {.fd = spare, .events = POLLIN | POLLOUT};
    int error = 0;
    socklen_t size = sizeof(error);
    if (spare == INVALID_SOCKET || poll(&fd, 1, 0) != 1 || fd.revents != POLLOUT ||
        getsockopt(spare, SOL_SOCKET, SO_ERROR, &error, &size) || error ||
        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - spareStart > SpareAgeMs * 1000000ull ||
        setSocketNonBlocking(spare, false)) {
        closeSpare();
        return INVALID_SOCKET;
    }
    SOCKET ready = spare;
    spare = INVALID_SOCKET;
    return ready;
}

SOCKET bm_rtsp_connect(struct sockaddr_storage *host, SOCKADDR_LEN length, unsigned short port, int timeoutSec) {
    SOCKET s = takeSpare();
    if (s == INVALID_SOCKET) s = connectTcpSocket(host, length, port, timeoutSec);
    if (s != INVALID_SOCKET && IS_SUNSHINE() && ++connections < Requests) openSpare(host, length, port);
    return s;
}

// Match the source selected by Moonlight's UDP route lookup. A tunnel
// on a different interface must not change the size used for LAN traffic.
uint32_t bm_local_mtu(const struct ifaddrs *list, const struct sockaddr_storage *local) {
    const char *name = NULL;
    for (const struct ifaddrs *it = list; it; it = it->ifa_next) {
        if (!it->ifa_addr || !it->ifa_name || !(it->ifa_flags & IFF_UP) ||
            it->ifa_addr->sa_family != local->ss_family) continue;
        if (local->ss_family == AF_INET) {
            const struct sockaddr_in *src = (const struct sockaddr_in *)local;
            if (src->sin_addr.s_addr != ((const struct sockaddr_in *)it->ifa_addr)->sin_addr.s_addr) continue;
        } else if (local->ss_family == AF_INET6) {
            const struct sockaddr_in6 *src = (const struct sockaddr_in6 *)local;
            const struct sockaddr_in6 *entry = (const struct sockaddr_in6 *)it->ifa_addr;
            if (!IN6_ARE_ADDR_EQUAL(&src->sin6_addr, &entry->sin6_addr) ||
                src->sin6_scope_id != entry->sin6_scope_id) continue;
        } else continue;
        if (name && strcmp(name, it->ifa_name)) return 0;
        name = it->ifa_name;
    }
    for (const struct ifaddrs *it = list; it && name; it = it->ifa_next) {
        if (it->ifa_addr && it->ifa_addr->sa_family == AF_LINK && it->ifa_name &&
            !strcmp(name, it->ifa_name) && it->ifa_data) {
            return ((const struct if_data *)it->ifa_data)->ifi_mtu;
        }
    }
    return 0;
}

int bm_rtsp_handshake(PSERVER_INFORMATION server) {
    // At this point the core has resolved its address and applied any
    // remote cap. It has yet to announce a packet size to Sunshine.
    struct ifaddrs *list;
    if (StreamConfig.packetSize > 1024 && !ConnectionInterrupted && !getifaddrs(&list)) {
        uint32_t mtu = bm_local_mtu(list, &LocalAddr);
        freeifaddrs(list);
        StreamConfig.packetSize = bm_packet_budget(StreamConfig.packetSize, mtu, LocalAddr.ss_family == AF_INET6);
    }
    bm_rtp_ready(false);
    handshaking = true;
    connections = 0;
    int result = performRtspHandshake(server);
    closeSpare();
    handshaking = false;
    if (!result && IS_SUNSHINE()) bm_rtp_ready(true);
    return result;
}

// Cancellation sets the core's atomic flag. The worker remains the sole
// owner of the socket and preserves the original timeout if left alone.
static int handshakeWait(struct pollfd *fds, nfds_t count, uint32_t timeoutMs) {
    const uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + (uint64_t)timeoutMs * 1000000;
    while (!ConnectionInterrupted) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        if (now >= deadline) return 0;
        uint32_t remaining = (uint32_t)((deadline - now + 999999) / 1000000);
        int result = poll(fds, count, remaining < 25 ? (int)remaining : 25);
        if (!count && result < 0 && errno == EINTR) continue;
        if (result != 0) return result;
    }
    errno = EINTR;
    return -1;
}

int bm_socket_poll(struct pollfd *fds, nfds_t count, int timeoutMs) {
    if (!handshaking || timeoutMs <= 0) return poll(fds, count, timeoutMs);
    return handshakeWait(fds, count, (uint32_t)timeoutMs);
}

// Polling without descriptors is a timed wait. Only cancellation can shorten
// the pause before the next RTSP connect, even if a signal wakes this thread.
void bm_rtsp_retry_wait(uint32_t ms) {
    handshakeWait(NULL, 0, ms);
}
