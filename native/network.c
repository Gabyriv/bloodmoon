#include "network.h"
#include "video.h"
#include <Limelight-internal.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <poll.h>
#include <RtpVideoQueue.h>
#include <os/lock.h>
#include <pthread.h>
#include <string.h>

static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static BMNetwork network;

// One producer, reset before LiStartConnection. Only timestamps cross
// calls. The core still owns every unit, the queue lock and all flushes.
enum { normalLimit = 15 };
static int requestedFps, burstLimit;
static uint64_t enqueued[normalLimit];
static unsigned cursor;

void bm_network_reset(int fps) {
    requestedFps = fps;
    os_unfair_lock_lock(&lock);
    network = (BMNetwork){0};
    os_unfair_lock_unlock(&lock);
}

int bm_init_video_queue(PLINKED_BLOCKING_QUEUE queue, int limit) {
    cursor = 0;
    memset(enqueued, 0, sizeof(enqueued));
    // During a burst the usual cap is a quarter second of video.
    // The hard cap is a third of a second, even on a long round trip.
    burstLimit = limit == normalLimit && (requestedFps == 60 || requestedFps == 120) ? requestedFps / 4 : 0;
    return LbqInitializeLinkedBlockingQueue(queue, burstLimit ? requestedFps / 3 : limit);
}

// A full core queue discards the entire reference chain. Allow a small
// amount of extra room only while compressed frames arrive in a burst.
// Never wait for more frames or change a live queue's bound.
int bm_offer_video_unit(PLINKED_BLOCKING_QUEUE queue, void *data, PLINKED_BLOCKING_QUEUE_ENTRY entry) {
    bool allow = true;
    if (burstLimit) {
        const DECODE_UNIT *unit = &((PQUEUED_DECODE_UNIT)data)->decodeUnit;
        uint64_t before = enqueued[cursor];
        enqueued[cursor] = unit->enqueueTimeUs;
        cursor = (cursor + 1) % normalLimit;
        int depth = LbqGetItemCount(queue);
        if (depth >= normalLimit) {
            allow = bm_allow_burst(before, unit->enqueueTimeUs, unit->fullLength);
            // Also bound the allocation overhead of fragmented units.
            int fragments = 0;
            for (PLENTRY part = unit->bufferList; allow && part; part = part->next) {
                if (++fragments > 512) allow = false;
            }
            if (allow && depth >= burstLimit) {
                // The pinned core uses a try-lock and a cached estimate.
                // No estimate means we keep the usual overflow behavior.
                uint32_t rtt;
                allow = LiGetEstimatedRttInfo(&rtt, NULL) && bm_extend_burst(bm_video_decode_history(), rtt);
            }
        }
    }
    int result = allow ? LbqOfferQueueItem(queue, data, entry) : LBQ_BOUND_EXCEEDED;
    if (result == LBQ_BOUND_EXCEEDED) {
        os_unfair_lock_lock(&lock);
        network.overflows++;
        os_unfair_lock_unlock(&lock);
    }
    return result;
}

void bm_network_status(int status) {
    os_unfair_lock_lock(&lock);
    network.poor = status == CONN_STATUS_POOR;
    os_unfair_lock_unlock(&lock);
}

void bm_network_frame(const DECODE_UNIT *unit) {
    os_unfair_lock_lock(&lock);
    bm_arrival(&network.delivery, (uint32_t)unit->frameNumber, unit->rtpTimestamp,
               unit->receiveTimeUs, unit->frameHostProcessingLatency);
    os_unfair_lock_unlock(&lock);
}

BMNetwork bm_network_snapshot(void) {
    os_unfair_lock_lock(&lock);
    BMNetwork snapshot = network;
    os_unfair_lock_unlock(&lock);
    return snapshot;
}

// VideoStream.c owns the queue on one receive thread. Only inspect the
// core's counters. The packet and entry can be consumed by RtpvAddPacket.
int bm_queue_video_packet(PRTP_VIDEO_QUEUE queue, PRTP_PACKET packet, int length, PRTPV_QUEUE_ENTRY entry) {
    uint16_t last = (uint16_t)queue->bufferHighestSequenceNumber;
    uint32_t expected = queue->bufferDataPackets;
    uint32_t data = queue->receivedDataPackets, parity = queue->receivedParityPackets;
    int result = RtpvAddPacket(queue, packet, length, entry);
    // A single accepted packet in the new block closes the previous one.
    if (result == RTPF_RET_QUEUED && queue->receivedDataPackets + queue->receivedParityPackets == 1) {
        os_unfair_lock_lock(&lock);
        bm_packet_loss(&network.loss, last, (uint16_t)queue->bufferLowestSequenceNumber, expected, data, parity);
        os_unfair_lock_unlock(&lock);
    }
    return result;
}

// Platform.c names each Moonlight thread on that thread, before its loop.
// At the default QoS class, another app's user-initiated work can keep the
// media threads off every core. They block between packets. ReqIdrFrame
// sleeps until they need a new keyframe, and the picture is frozen until its
// request leaves. The event that wakes it passes no priority on. A failure
// to set the class is harmless: the thread keeps the one it had.
int bm_name_thread(const char *name) {
    if (!strcmp(name, "VideoRecv") || !strcmp(name, "VideoDec") || !strcmp(name, "AudioRecv") ||
        !strcmp(name, "ReqIdrFrame")) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    }
    return pthread_setname_np(name);
}

// Whether the Mac still has the local address that Moonlight chose at connect.
// Any doubt counts as yes, including a different scope or an interface that is
// down. macOS lists an IPv4-mapped address as plain IPv4.
bool bm_address_held(const struct ifaddrs *list, const struct sockaddr_storage *local) {
    const struct in6_addr *v6 = &((const struct sockaddr_in6 *)local)->sin6_addr;
    struct in_addr v4 = ((const struct sockaddr_in *)local)->sin_addr;
    int family = local->ss_family;
    if (family == AF_INET6 && IN6_IS_ADDR_V4MAPPED(v6)) {
        memcpy(&v4, v6->s6_addr + 12, sizeof(v4));
        family = AF_INET;
    }
    if (family == AF_INET ? !v4.s_addr : family != AF_INET6 || IN6_IS_ADDR_UNSPECIFIED(v6)) return true;
    for (const struct ifaddrs *it = list; it; it = it->ifa_next) {
        if (!it->ifa_addr || it->ifa_addr->sa_family != family) continue;
        if (family == AF_INET ? ((const struct sockaddr_in *)it->ifa_addr)->sin_addr.s_addr == v4.s_addr :
            IN6_ARE_ADDR_EQUAL(&((const struct sockaddr_in6 *)it->ifa_addr)->sin6_addr, v6)) return true;
    }
    return false;
}

// Call on the main thread while a stream runs. If its address is gone, see
// whether the host's RTSP port accepts a connection from the one macOS picks
// now. A route alone proves little: a default route also claims to reach a VPN
// that just closed. Nothing is sent, and Sunshine closes such a connection.
// Without `look`, only end a check in progress.
bool bm_host_moved(bool look) {
    static SOCKET probe = INVALID_SOCKET;
    static uint64_t deadline;
    static bool answered;
    struct ifaddrs *list;
    bool lost = false;
    if (look && !getifaddrs(&list)) {
        lost = !bm_address_held(list, &LocalAddr);
        freeifaddrs(list);
    }
    if (!lost) answered = false;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (probe != INVALID_SOCKET) {
        struct pollfd fd = {.fd = probe, .events = POLLOUT};
        const bool done = lost && poll(&fd, 1, 0) > 0;
        int error = 0;
        socklen_t size = sizeof(error);
        if (done) answered = !getsockopt(probe, SOL_SOCKET, SO_ERROR, &error, &size) && !error;
        // A better route can appear while an attempt still uses the old one.
        if (done || !lost || now >= deadline) {
            closeSocket(probe);
            probe = INVALID_SOCKET;
        }
    }
    if (lost && !answered && probe == INVALID_SOCKET) {
        LC_SOCKADDR host;
        memcpy(&host, &RemoteAddr, sizeof(host));
        SET_PORT(&host, RtspPortNumber);
        probe = socket(RemoteAddr.ss_family, SOCK_STREAM, IPPROTO_TCP);
        deadline = now + 1000000000;
        if (probe != INVALID_SOCKET && (fcntl(probe, F_SETFL, O_NONBLOCK) ||
            (connect(probe, (struct sockaddr *)&host, AddrLen) && errno != EINPROGRESS))) {
            closeSocket(probe);
            probe = INVALID_SOCKET;
        }
    }
    return answered;
}
