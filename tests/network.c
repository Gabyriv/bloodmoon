#include "network.h"
#include <RtpVideoQueue.h>
#undef NDEBUG // Moonlight's private platform headers disable assertions.
#include <assert.h>
#include <stdio.h>

extern int bm_queue_video_packet(PRTP_VIDEO_QUEUE, PRTP_PACKET, int, PRTPV_QUEUE_ENTRY);
static int calls;
static RTP_PACKET original;
static RTPV_QUEUE_ENTRY item;

// Simulate the core switching to the next block. A rejected packet must
// never publish a sample, even with a single packet in the current block.
int RtpvAddPacket(PRTP_VIDEO_QUEUE queue, PRTP_PACKET packet, int length, PRTPV_QUEUE_ENTRY entry) {
    assert(packet == &original && entry == &item && length == 1008);
    calls++;
    if (calls == 1) return RTPF_RET_REJECTED;
    queue->bufferLowestSequenceNumber = 104;
    queue->receivedDataPackets = 1;
    queue->receivedParityPackets = 0;
    return RTPF_RET_QUEUED;
}

int main(void) {
    bm_network_reset();
    RTP_VIDEO_QUEUE q = { .bufferHighestSequenceNumber = 99, .bufferDataPackets = 5, .receivedDataPackets = 1 };
    assert(bm_queue_video_packet(&q, &original, 1008, &item) == RTPF_RET_REJECTED);
    assert(calls == 1 && bm_network_snapshot().loss.missing == 0);
    assert(bm_queue_video_packet(&q, &original, 1008, &item) == RTPF_RET_QUEUED);
    bloodmoon_PacketLoss loss = bm_network_snapshot().loss;
    assert(calls == 2 && loss.missing == 8 && loss.unseen == 4 && loss.short_blocks == 1);
    bm_network_frame(&(DECODE_UNIT){ .frameNumber = 5, .frameHostProcessingLatency = 20 });
    bm_network_frame(&(DECODE_UNIT){ .frameNumber = 8 });
    bm_network_status(CONN_STATUS_POOR);
    BMNetwork snapshot = bm_network_snapshot();
    assert(snapshot.poor && snapshot.delivery.frames == 2 && snapshot.delivery.gaps == 2);
    assert(snapshot.delivery.host_ms == 2);
    bm_network_reset();
    assert(!bm_network_snapshot().poor && !bm_network_snapshot().delivery.frames && !bm_network_snapshot().loss.missing);
    puts("PASS: video queue forwarding, packet gaps, timing and session reset");
    return 0;
}
