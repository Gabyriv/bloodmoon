#pragma once

#include <Limelight.h>

AUDIO_RENDERER_CALLBACKS bm_audio_callbacks(void);

// The decoder produces interleaved stereo at 48 kHz. The Core Audio output
// thread pulls exactly the number of frames requested by the device.
bool bm_output_start(void);
void bm_output_stop(void);
void bm_audio_render(float *samples, uint32_t frames);
