#include "audio.h"
#include "bloodmoon.h"
#include <opus/opus_multistream.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

// One Moonlight decoder thread and one real-time Core Audio consumer. Only
// the owner advances each counter. Publish a whole packet before it is read.
enum { CAPACITY = 8192, MAX_PACKET = 960 };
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

// The playout state belongs to Core Audio. Publish only a scalar counter.
static _Atomic int64_t underruns = -1;
int64_t bm_audio_underruns(void) {
    return atomic_load_explicit(&underruns, memory_order_relaxed);
}

static int initialize(int config, const POPUS_MULTISTREAM_CONFIGURATION opus,
                      void *context, int flags) {
    (void)context;
    (void)flags;
    audio = (typeof(audio)){0};
    atomic_store(&underruns, -1);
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

void bm_audio_render(float *samples, uint32_t frames) {
    if (!audio.pull) {
        memset(samples, 0, (size_t)frames * 2 * sizeof(float));
        return;
    }
    uint64_t read = atomic_load_explicit(&audio.readAt, memory_order_relaxed);
    uint64_t write = atomic_load_explicit(&audio.writeAt, memory_order_acquire);
    bloodmoon_AudioSpan span = audio.pull(&audio.playout, read, write, frames);
    if (span.count) {
        memcpy(samples, audio.pcm + 2 * span.start, 2 * span.first * sizeof(float));
        memcpy(samples + 2 * span.first, audio.pcm, 2 * (span.count - span.first) * sizeof(float));
        atomic_store_explicit(&audio.readAt, read + span.skipped + span.count, memory_order_release);
    }
    if (span.count < frames) {
        atomic_store_explicit(&underruns, (int64_t)audio.playout.underruns, memory_order_relaxed);
        memset(samples + 2 * span.count, 0, (size_t)(frames - span.count) * 2 * sizeof(float));
    }
}

static void stop(void) {
    // Moonlight may still be in decode(). It joins that thread before cleanup.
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
}

AUDIO_RENDERER_CALLBACKS bm_audio_callbacks(void) {
    return (AUDIO_RENDERER_CALLBACKS){
        .init = initialize, .decodeAndPlaySample = decode, .stop = stop, .cleanup = cleanup,
        .capabilities = CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION,
    };
}
