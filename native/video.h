#pragma once

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __OBJC__
#import <CoreMedia/CoreMedia.h>
@class AVSampleBufferDisplayLayer, BMUpscaler;
// Decoder completion borrows this surface and publishes a display sample. In
// a deep burst it can return first. The next call then reports a failure.
int bm_video_queue_image(CVPixelBufferRef image, bool hdr);
// Main thread only. Attach before starting Moonlight, detach after it stops.
void bm_video_attach(AVSampleBufferDisplayLayer *layer, BMUpscaler *scaler);
CMVideoDimensions bm_video_dimensions(void);
CMSampleBufferRef bm_video_take(void) CF_RETURNS_RETAINED;
#endif
// Present now or arm one decoder wake within this refresh. Passing zero
// disables the wake for the timer fallback and the retry itself.
void bm_video_present(double deadline);
void bm_video_cancel_wait(void);
// Main thread only. While hidden, a processed stream keeps its newest source
// image and spends GPU time only on the ones bm_video_present can show.
void bm_video_set_hidden(bool hidden);
uint64_t bm_video_frames(void);
// Main thread. Zero until the display layer accepts a picture this session.
double bm_video_first_submission(void);
bool bm_video_hdr(void);
bool bm_video_processed(void);
double bm_video_average_fps(void);
double bm_video_average_wait_ms(void);

// Main-thread counters. A busy refresh can leave a frame pending.
typedef struct {
    uint64_t paired, rejected, busy, surfaceDrops, catchUpDrops;
    // Images never needed while hidden. Deliberate, so not part of the drops.
    uint64_t hiddenSkips;
    double maxWaitMs;
} BMPacingStats;
BMPacingStats bm_video_pacing(void);

// The negotiated format and decoded count are readable on either thread.
int bm_video_format(void);
uint64_t bm_video_decoded(void);
uint64_t bm_video_dropped(void);
double bm_video_decode_ms(void);
// Recent unqueued decode times as a bit mask for the video receiver.
uint32_t bm_video_decode_history(void);

// Moonlight's serial worker owns decoder configuration, decode and reset.
void bm_video_input(uint32_t number, uint64_t receivedUs, uint64_t readyUs, int pending);
// config is a VPS for HEVC or a sequence OBU for AV1. All slices are borrowed.
int bm_video_setup(int format, int width, int height, int fps, void *context, int flags);
int bm_video_decode(const uint8_t *config, size_t configLength, const uint8_t *sps, size_t spsLength,
                    const uint8_t *pps, size_t ppsLength, const uint8_t *sample, size_t length, int hdr);
void bm_video_reset(void);
