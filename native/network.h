#pragma once

#include <Limelight.h>
#include "bloodmoon.h"

// One connection at a time. Snapshots do not reference Moonlight buffers.
typedef struct {
    bloodmoon_Delivery delivery;
    uint64_t missing;
    uint64_t shortBlocks;
    bool poor;
} BMNetwork;

void bm_network_reset(void);
void bm_network_status(int status);
void bm_network_frame(const DECODE_UNIT *unit);
BMNetwork bm_network_snapshot(void);
