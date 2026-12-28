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
    int result = performRtspHandshake(server);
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
