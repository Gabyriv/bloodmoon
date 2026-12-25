#include "network.h"
#include <Video.h>
#include <arpa/inet.h>
#undef NDEBUG // Moonlight's private platform headers disable assertions.
#include <assert.h>

extern void bm_frame_fec_status(PSS_FRAME_FEC_STATUS status);
static PSS_FRAME_FEC_STATUS forwarded;
static int calls;

void connectionSendFrameFecStatus(PSS_FRAME_FEC_STATUS status) {
    forwarded = status;
    calls++;
}

int main(void) {
    bm_network_reset();
    SS_FRAME_FEC_STATUS status = { .totalDataPackets = htons(201), .receivedDataPackets = htons(198),
                                   .receivedParityPackets = htons(3) };
    SS_FRAME_FEC_STATUS original = status;
    bm_frame_fec_status(&status);
    assert(calls == 1 && forwarded == &status && !memcmp(&status, &original, sizeof(status)));
    assert(bm_network_snapshot().missing == 3 && !bm_network_snapshot().shortBlocks);
    status.receivedParityPackets = htons(2);
    bm_frame_fec_status(&status);
    status.receivedDataPackets = htons(202);
    bm_frame_fec_status(&status);
    assert(calls == 3 && bm_network_snapshot().missing == 6 && bm_network_snapshot().shortBlocks == 1);
    bm_network_frame(&(DECODE_UNIT){ .frameNumber = 5, .frameHostProcessingLatency = 20 });
    bm_network_frame(&(DECODE_UNIT){ .frameNumber = 8 });
    bm_network_status(CONN_STATUS_POOR);
    BMNetwork snapshot = bm_network_snapshot();
    assert(snapshot.poor && snapshot.delivery.frames == 2 && snapshot.delivery.gaps == 2);
    assert(snapshot.delivery.host_ms == 2);
    bm_network_reset();
    assert(!bm_network_snapshot().poor && !bm_network_snapshot().delivery.frames && !bm_network_snapshot().missing);
    return 0;
}
