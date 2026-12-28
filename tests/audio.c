// Run the real Moonlight audio callbacks with an in-memory output device.
#include "audio.h"
#include <assert.h>
#include <math.h>
#include <opus/opus.h>
#include <stdio.h>

static bool active, early;
bool bm_audio_early_start(void) { return early; }
bool bm_output_start(void) { assert(!active); active = true; return true; }
void bm_output_stop(void) { assert(active); active = false; }

static void check_silence(int frames) {
    float samples[2048];
    for (int i = 0; i < 2 * frames; i++) samples[i] = 1;
    bm_audio_render(samples, frames);
    for (int i = 0; i < 2 * frames; i++) assert(samples[i] == 0);
}

static void feed(AUDIO_RENDERER_CALLBACKS callbacks, OpusEncoder *encoder,
                 const float *source, int frames, int slots) {
    for (int i = 0; i < slots * 480; i += frames) {
        unsigned char packet[1500];
        int length = opus_encode_float(encoder, source, frames, packet, sizeof(packet));
        assert(length > 0);
        callbacks.decodeAndPlaySample((char *)packet, length);
    }
}

static void check_bursts(AUDIO_RENDERER_CALLBACKS callbacks, OPUS_MULTISTREAM_CONFIGURATION config,
                         OpusEncoder *encoder, const float *source) {
    int frames = config.samplesPerFrame;
    assert(callbacks.init(AUDIO_CONFIGURATION_STEREO, &config, NULL, 0) == 0 && active);
    check_silence(480);
    assert(bm_audio_silent_frames() == 0 && bm_audio_underruns() == 0);
    float samples[960];
    feed(callbacks, encoder, source, frames, 2);
    bm_audio_render(samples, 480);
    assert(bm_audio_queued_frames() == 480);
    for (int gap = 0; gap < 10; gap++) {
        // Withhold 140 ms of packets every 520 ms, then release them at once.
        for (int i = 0; i < 14; i++) bm_audio_render(samples, 480);
        feed(callbacks, encoder, source, frames, 15);
        bm_audio_render(samples, 480);
        assert(bm_audio_queued_frames() == (gap ? 6720 : 960));
        for (int i = 0; i < 37; i++) {
            feed(callbacks, encoder, source, frames, 1);
            bm_audio_render(samples, 480);
        }
    }
    assert(bm_audio_underruns() == 2 && bm_audio_silent_frames() == 12000);
    // Verify the actual stereo output across many wraps while catching up.
    float previous = samples[958];
    for (int i = 0; i < 1100; i++) {
        uint32_t before = bm_audio_queued_frames();
        feed(callbacks, encoder, source, frames, 1);
        bm_audio_render(samples, 480);
        assert(before - bm_audio_queued_frames() <= 8);
        double left = 0, right = 0;
        for (int n = 0; n < 480; n++) {
            assert(fabsf(samples[2 * n] - previous) < 0.15f);
            previous = samples[2 * n];
            left += fabs(samples[2 * n]);
            right += fabs(samples[2 * n + 1]);
        }
        assert(left > 48 && right < left * 0.1);
    }
    assert(bm_audio_queued_frames() == 1440);
    assert(bm_audio_underruns() == 2 && bm_audio_silent_frames() == 12000);
    callbacks.stop();
    callbacks.cleanup();
}

// One packet group per pull. Set the reserve just above the high mark,
// or empty it once and keep delivering exactly the requested frames.
static void check_clock(AUDIO_RENDERER_CALLBACKS callbacks, OPUS_MULTISTREAM_CONFIGURATION config,
                        OpusEncoder *encoder, const float *source, bool low) {
    int packet = config.samplesPerFrame;
    assert(!callbacks.init(AUDIO_CONFIGURATION_STEREO, &config, NULL, 0) && active);
    float samples[960];
    feed(callbacks, encoder, source, packet, low ? 2 : 4);
    bm_audio_render(samples, 480);
    if (low) bm_audio_render(samples, 480);
    uint32_t start = bm_audio_queued_frames();
    assert(start == (low ? 0 : 1440));
    float last = samples[958];
    for (int i = 0; i < 700; i++) {
        uint32_t before = bm_audio_queued_frames();
        feed(callbacks, encoder, source, packet, 1);
        bm_audio_render(samples, 480);
        uint32_t after = bm_audio_queued_frames();
        assert(low ? after >= before && after <= before + 1 : after <= before && before <= after + 1);
        if (i < 280) assert(after == start);
        for (int j = 0; j < 480; j++) {
            if (i > 280) {
                assert(fabsf(samples[2 * j] - last) < 0.15f);
                assert(fabsf(samples[2 * j + 1]) < 0.05f);
            }
            last = samples[2 * j];
        }
    }
    assert(low ? bm_audio_queued_frames() > 80 : bm_audio_queued_frames() < start - 80);
    assert(!bm_audio_underruns() && !bm_audio_silent_frames());
    callbacks.stop();
    callbacks.cleanup();
}

static void check_first_batch(AUDIO_RENDERER_CALLBACKS callbacks, OPUS_MULTISTREAM_CONFIGURATION config,
                              OpusEncoder *encoder, const float *source) {
    float samples[1024];
    early = true;
    assert(callbacks.init(AUDIO_CONFIGURATION_STEREO, &config, NULL, 0) == 0 && active);
    // A partial 30 ms batch, then a full one every 40 ms.
    feed(callbacks, encoder, source, config.samplesPerFrame, 3);
    for (int i = 0; i < 5; ++i) check_silence(240);
    assert(bm_audio_queued_frames() == 1440);
    for (int i = 0; i < 3; ++i) bm_audio_render(samples, 240);
    for (int i = 0; i < 80; ++i) {
        assert(bm_audio_queued_frames() == 720);
        feed(callbacks, encoder, source, config.samplesPerFrame, 4);
        for (int j = 0; j < 8; ++j) bm_audio_render(samples, 240);
    }
    assert(bm_audio_queued_frames() == 720);
    assert(!bm_audio_underruns() && !bm_audio_silent_frames());
    callbacks.stop();
    callbacks.cleanup();
    early = false;
    assert(callbacks.init(AUDIO_CONFIGURATION_STEREO, &config, NULL, 0) == 0 && active);
    feed(callbacks, encoder, source, config.samplesPerFrame, 3);
    bm_audio_render(samples, 240);
    assert(bm_audio_queued_frames() == 1200);
    callbacks.stop();
    callbacks.cleanup();
}

int main(void) {
    check_silence(256); // No playout callback until initialization.
    AUDIO_RENDERER_CALLBACKS callbacks = bm_audio_callbacks();
    assert(callbacks.capabilities & CAPABILITY_DIRECT_SUBMIT);
    OPUS_MULTISTREAM_CONFIGURATION config = {
        .sampleRate = 48000, .channelCount = 2, .streams = 1, .coupledStreams = 1,
        .mapping = {0, 1}, .samplesPerFrame = 240,
    };
    int error;
    OpusEncoder *encoder = opus_encoder_create(48000, 2, OPUS_APPLICATION_AUDIO, &error);
    assert(encoder && error == OPUS_OK);
    float source[960], samples[1024];
    for (int i = 0; i < 480; i++) {
        source[2 * i] = 0.5f * sinf(2 * M_PI * i / 48);
        source[2 * i + 1] = 0;
    }
    for (int frames = 240; frames <= 480; frames *= 2) {
        config.samplesPerFrame = frames;
        assert(callbacks.init(AUDIO_CONFIGURATION_STEREO, &config, NULL, 0) == 0 && active);
        check_silence(256);
        assert(bm_audio_underruns() == 0);
        unsigned char packet[1500];
        int length = opus_encode_float(encoder, source, frames, packet, sizeof(packet));
        assert(length > 0);
        callbacks.decodeAndPlaySample((char *)packet, length);
        check_silence(256); // Still buffering.
        callbacks.decodeAndPlaySample(NULL, 0); // One missing packet.
        for (int i = 0; i < 100; i++) {
            length = opus_encode_float(encoder, source, frames, packet, sizeof(packet));
            assert(length > 0);
            callbacks.decodeAndPlaySample((char *)packet, length);
            bm_audio_render(samples, frames);
            if (i < 5) continue;
            double left = 0, right = 0;
            for (int n = 0; n < frames; n++) {
                left += fabs(samples[2 * n]);
                right += fabs(samples[2 * n + 1]);
            }
            assert(left > frames * 0.1 && right < left * 0.1);
        }
        for (int i = 0; i < 80; i++) callbacks.decodeAndPlaySample((char *)packet, length);
        // After trimming a backlog, survive a second 512-frame device pull
        // before the next network packet. A true underrun must output silence.
        bm_audio_render(samples, 512);
        bm_audio_render(samples, 512);
        double tail = 0;
        for (int i = 480; i < 512; i++) tail += fabs(samples[2 * i]);
        assert(tail > 0.5);
        for (int i = 0; i < 3; i++) bm_audio_render(samples, 480);
        check_silence(480);
        assert(bm_audio_underruns() == 1);
        // 30 ms queued is just short of a 512-frame pull plus 20 ms of recovery.
        for (int i = 0; i < 1440 / frames; i++) callbacks.decodeAndPlaySample((char *)packet, length);
        check_silence(512);
        callbacks.decodeAndPlaySample((char *)packet, length);
        bm_audio_render(samples, 512);
        double resumed = 0;
        for (int i = 0; i < 512; i++) resumed += fabs(samples[2 * i]);
        assert(resumed > 1);
        callbacks.stop();
        callbacks.decodeAndPlaySample(NULL, 0);
        callbacks.cleanup();
        assert(!active);
        check_first_batch(callbacks, config, encoder, source);
        check_bursts(callbacks, config, encoder, source);
        check_clock(callbacks, config, encoder, source, true);
        check_clock(callbacks, config, encoder, source, false);
    }
    opus_encoder_destroy(encoder);
    puts("PASS: stereo Opus, packet loss, ring wraparound, clock correction and recovery");
}
