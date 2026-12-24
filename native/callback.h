#pragma once
#include <Limelight.h>

void bm_allow_wake(bool allowed);
int bm_wake_mouse(short x, short y);
int bm_submit_decode_unit(PDECODE_UNIT unit);
int bm_run_callback(void);
