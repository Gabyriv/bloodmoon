#include "network.h"
#include <Video.h> // Moonlight's SS_FRAME_FEC_STATUS
#include <arpa/inet.h>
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

// The pinned core reports data missing at repair or abandonment in big
// endian. Count only data packets, including ones parity can repair. Whole
// missing frames have no report. Always pass the original feedback through.
extern void connectionSendFrameFecStatus(PSS_FRAME_FEC_STATUS status);

void bm_frame_fec_status(PSS_FRAME_FEC_STATUS status) {
    uint16_t total = ntohs(status->totalDataPackets);
    uint16_t received = ntohs(status->receivedDataPackets);
    if (received < total) {
        uint16_t missing = total - received;
        os_unfair_lock_lock(&lock);
        network.missing += missing;
        if (missing > ntohs(status->receivedParityPackets)) network.shortBlocks++;
        os_unfair_lock_unlock(&lock);
    }
    connectionSendFrameFecStatus(status);
}
