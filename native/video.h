#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __OBJC__
@class AVSampleBufferDisplayLayer;
// Main thread only. Attach before starting the worker, detach with nil after it stops.
void bm_video_attach(AVSampleBufferDisplayLayer *layer);
#endif

// One serial worker owns decode and reset. The input slices need only outlive this call.
// Supply both raw parameter sets on an IDR, neither on a P frame. Returns -1 to request an IDR.
int bm_video_decode(const uint8_t *sps, size_t sps_length, const uint8_t *pps, size_t pps_length,
                    const uint8_t *avcc, size_t length);
void bm_video_reset(void);

// Number of decoded frames submitted to the renderer since attach, readable on any thread.
uint64_t bm_video_frames(void);

// Includes frames discarded because the renderer applied backpressure.
uint64_t bm_video_decoded(void);
// Read only after Moonlight has joined the decoder thread.
double bm_video_average_fps(void);
