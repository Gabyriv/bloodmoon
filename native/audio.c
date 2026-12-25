#include "audio.h"
#include "bloodmoon.h"
#include <opus/opus_multistream.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

// One Moonlight audio receive thread and one Core Audio consumer. Only
// the owner advances each counter. Leave space for a burst, a device pull
// and the full 200 ms protected backlog. Startup still needs only 10 ms.
enum { CAPACITY = 16384, MAX_PACKET = 960 };
// Blood 0.0.22 emits an opaque function pointer for a mutable struct argument.
// This is AudioCallback.pull in src/audio.blood. Resolve it before starting I/O.
typedef bloodmoon_AudioSpan (*AudioPull)(bloodmoon_Playout *, uint64_t, uint64_t, uint32_t);
static struct {
    OpusMSDecoder *decoder;
    int packetFrames;
    float pcm[CAPACITY * 2];
    _Atomic uint64_t writeAt, readAt;
    uint64_t decoded, concealed, overflow;
    bloodmoon_Playout playout;
    AudioPull pull;
} audio;

// The playout state belongs to Core Audio. Publish only scalar snapshots.
static _Atomic int64_t underruns = -1;
static _Atomic uint32_t queued;
static _Atomic uint64_t silent;
int64_t bm_audio_underruns(void) {
    return atomic_load_explicit(&underruns, memory_order_relaxed);
}
uint32_t bm_audio_queued_frames(void) {
    return atomic_load_explicit(&queued, memory_order_relaxed);
}
uint64_t bm_audio_silent_frames(void) {
    return atomic_load_explicit(&silent, memory_order_relaxed);
}

static int initialize(int config, const POPUS_MULTISTREAM_CONFIGURATION opus,
                      void *context, int flags) {
    (void)context;
    (void)flags;
    audio = (typeof(audio)){0};
    atomic_store(&underruns, -1);
    atomic_store(&queued, 0);
    atomic_store(&silent, 0);
    if (config != AUDIO_CONFIGURATION_STEREO || !opus || opus->channelCount != 2 ||
        opus->sampleRate != 48000 || opus->samplesPerFrame <= 0 || opus->samplesPerFrame > MAX_PACKET) {
        fprintf(stderr, "Unsupported audio format. Continuing without sound.\n");
        return 0;
    }
    int error;
    audio.packetFrames = opus->samplesPerFrame;
    audio.decoder = opus_multistream_decoder_create(opus->sampleRate, opus->channelCount,
        opus->streams, opus->coupledStreams, opus->mapping, &error);
    audio.pull = (AudioPull)bm_audio_callback(&audio.playout, CAPACITY, MAX_PACKET);
    atomic_store(&underruns, 0);
    if (!audio.decoder || !audio.pull || !bm_output_start()) {
        atomic_store(&underruns, -1);
        if (audio.decoder) opus_multistream_decoder_destroy(audio.decoder);
        audio.decoder = NULL;
        fprintf(stderr, "Local audio unavailable. Use --mute to leave sound on the host.\n");
    }
    return 0;
}

static void decode(char *packet, int length) {
    if (!audio.decoder || length < 0) return;
    float samples[MAX_PACKET * 2];
    // Moonlight signals a missing packet with (NULL, 0). Opus supplies PLC.
    int frames = opus_multistream_decode_float(audio.decoder, (unsigned char *)packet,
                                               length, samples, audio.packetFrames, 0);
    if (frames < 0) return;
    if (!packet || !length) audio.concealed += frames;
    audio.decoded += frames;

    uint64_t write = atomic_load_explicit(&audio.writeAt, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&audio.readAt, memory_order_acquire);
    bloodmoon_AudioSpan span = bm_audio_write(read, write, frames, CAPACITY);
    if (!span.count) {
        audio.overflow += frames;
        return;
    }
    memcpy(audio.pcm + 2 * span.start, samples, 2 * span.first * sizeof(float));
    memcpy(audio.pcm, samples + 2 * span.first, 2 * (span.count - span.first) * sizeof(float));
    atomic_store_explicit(&audio.writeAt, write + frames, memory_order_release);
}

// Consume a little more input than usual when recovering from a long
// stall. Both channels use the same phase. Even the last interpolation
// reads strictly inside the count + compress frames already published.
static void catch_up(float *out, bloodmoon_AudioSpan span) {
    for (uint32_t i = 0; i < span.count; i++) {
        uint32_t offset = i * span.compress;
        uint32_t a = (span.start + i + offset / span.count) % CAPACITY;
        uint32_t b = (a + 1) % CAPACITY;
        float fraction = (float)(offset % span.count) / span.count;
        for (uint32_t ch = 0; ch < 2; ch++) {
            float x = audio.pcm[2 * a + ch], y = audio.pcm[2 * b + ch];
            out[2 * i + ch] = x + (y - x) * fraction;
        }
    }
}

void bm_audio_render(float *samples, uint32_t frames) {
    if (!audio.pull) {
        memset(samples, 0, (size_t)frames * 2 * sizeof(float));
        return;
    }
    uint64_t read = atomic_load_explicit(&audio.readAt, memory_order_relaxed);
    uint64_t write = atomic_load_explicit(&audio.writeAt, memory_order_acquire);
    bloodmoon_AudioSpan span = audio.pull(&audio.playout, read, write, frames);
    if (span.count) {
        if (span.compress) {
            catch_up(samples, span);
        } else {
            memcpy(samples, audio.pcm + 2 * span.start, 2 * span.first * sizeof(float));
            memcpy(samples + 2 * span.first, audio.pcm, 2 * (span.count - span.first) * sizeof(float));
        }
        read += span.skipped + span.count + span.compress;
        atomic_store_explicit(&audio.readAt, read, memory_order_release);
    }
    atomic_store_explicit(&queued, (uint32_t)(write - read), memory_order_relaxed);
    if (span.count < frames) {
        if (audio.playout.played) atomic_fetch_add_explicit(&silent, frames - span.count, memory_order_relaxed);
        atomic_store_explicit(&underruns, (int64_t)audio.playout.underruns, memory_order_relaxed);
        memset(samples + 2 * span.count, 0, (size_t)(frames - span.count) * 2 * sizeof(float));
    }
}

static void stop(void) {
    // Moonlight may still be in decode(). It joins the receiver before cleanup.
    if (audio.decoder) bm_output_stop();
}

static void cleanup(void) {
    if (!audio.decoder) return;
    opus_multistream_decoder_destroy(audio.decoder);
    audio.decoder = NULL;
    fprintf(stderr, "Stereo audio at 48 kHz: %llu frames decoded, %llu sent to Core Audio, "
            "%llu concealed, %llu discarded, %llu underruns.\n",
            audio.decoded, audio.playout.played, audio.concealed, audio.overflow + audio.playout.trimmed,
            audio.playout.underruns);
    fprintf(stderr, "Silence added after startup: %.1f ms.\n", bm_audio_silent_frames() / 48.0);
}

AUDIO_RENDERER_CALLBACKS bm_audio_callbacks(void) {
    // The core's optional 30-packet queue flushes when a backlog overflows.
    // Decode straight into the ring on the audio receiver. Never wait for
    // Core Audio here, including when the ring is full.
    return (AUDIO_RENDERER_CALLBACKS){
        .init = initialize, .decodeAndPlaySample = decode, .stop = stop, .cleanup = cleanup,
        .capabilities = CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION | CAPABILITY_DIRECT_SUBMIT,
    };
}
