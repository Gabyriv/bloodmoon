#pragma once

#include <Limelight.h>
#include "bloodmoon.h"

// One connection at a time. Snapshots do not reference Moonlight buffers.
typedef struct {
    bloodmoon_Delivery delivery;
    bloodmoon_PacketLoss loss;
    uint64_t overflows;
    bool poor;
} BMNetwork;

void bm_network_reset(int fps);
void bm_network_status(int status);
void bm_network_frame(const DECODE_UNIT *unit);
BMNetwork bm_network_snapshot(void);
// True once the stream's own address is gone and the host answers from another.
bool bm_host_moved(bool look);
