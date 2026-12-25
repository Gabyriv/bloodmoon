#include "network.h"
#include <RtpVideoQueue.h>
#include <os/lock.h>

static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static BMNetwork network;

void bm_network_reset(void) {
    os_unfair_lock_lock(&lock);
    network = (BMNetwork){0};
    os_unfair_lock_unlock(&lock);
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
