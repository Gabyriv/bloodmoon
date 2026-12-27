#include "network.h"
#include <RtpVideoQueue.h>
#include <os/lock.h>
#include <pthread.h>
#include <string.h>

static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static BMNetwork network;

// One producer, reset before LiStartConnection. Only timestamps cross
// calls. The core still owns every unit, the queue lock and all flushes.
// For a short burst, allow the same quarter second at 120 fps that
// Moonlight's 15 slots already cover at 60 fps.
enum { normalLimit = 15, burstLimit = 2 * normalLimit };
static int requestedFps;
static bool burstEnabled;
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
    burstEnabled = requestedFps == 120 && limit == normalLimit;
    return LbqInitializeLinkedBlockingQueue(queue, burstEnabled ? burstLimit : limit);
}

// A full core queue discards the entire reference chain. Allow a small
// amount of extra room only while compressed frames arrive in a burst.
// Never wait for more frames or change a live queue's bound.
int bm_offer_video_unit(PLINKED_BLOCKING_QUEUE queue, void *data, PLINKED_BLOCKING_QUEUE_ENTRY entry) {
    bool allow = true;
    if (burstEnabled) {
        const DECODE_UNIT *unit = &((PQUEUED_DECODE_UNIT)data)->decodeUnit;
        uint64_t before = enqueued[cursor];
        enqueued[cursor] = unit->enqueueTimeUs;
        cursor = (cursor + 1) % normalLimit;
        if (LbqGetItemCount(queue) >= normalLimit) {
            allow = bm_allow_burst(before, unit->enqueueTimeUs, unit->fullLength);
            // Also bound the allocation overhead of fragmented units.
            int fragments = 0;
            for (PLENTRY part = unit->bufferList; allow && part; part = part->next) {
                if (++fragments > 512) allow = false;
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
// media threads off every core. They block between packets. A failure to
// set the class is harmless: the thread keeps the one it had.
int bm_name_thread(const char *name) {
    if (!strcmp(name, "VideoRecv") || !strcmp(name, "VideoDec") || !strcmp(name, "AudioRecv")) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    }
    return pthread_setname_np(name);
}
