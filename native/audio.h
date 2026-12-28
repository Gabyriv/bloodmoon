#pragma once

#include <Limelight.h>

AUDIO_RENDERER_CALLBACKS bm_audio_callbacks(void);
// Called once at audio initialization after a successful handshake.
bool bm_audio_early_start(void);

// The decoder produces interleaved stereo at 48 kHz. The Core Audio output
// thread pulls exactly the number of frames requested by the device.
bool bm_output_start(void);
void bm_output_stop(void);
// Main-thread snapshots. A negative underrun count means no local output.
int64_t bm_audio_underruns(void);
uint32_t bm_audio_queued_frames(void);
uint64_t bm_audio_silent_frames(void);
void bm_audio_render(float *samples, uint32_t frames);
