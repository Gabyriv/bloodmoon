#include "audio.h"
#include <opus/opus_multistream.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

// One Moonlight decoder thread and one real-time Core Audio consumer. Only
// the owner advances each counter. Publish a whole packet before it is read.
enum { CAPACITY = 8192, MAX_PACKET = 960, RESERVE = 480, RECOVERY = 960, MAX_DELAY = 1920 };
static struct {
    OpusMSDecoder *decoder;
    int packetFrames;
    float pcm[CAPACITY * 2];
    _Atomic uint64_t writeAt, readAt;
    uint64_t decoded, concealed, overflow;
    uint64_t played, trimmed, underruns;
    bool playing;
} audio;

static int initialize(int config, const POPUS_MULTISTREAM_CONFIGURATION opus,
                      void *context, int flags) {
    (void)context;
    (void)flags;
    audio = (typeof(audio)){0};
    if (config != AUDIO_CONFIGURATION_STEREO || !opus || opus->channelCount != 2 ||
        opus->sampleRate != 48000 || opus->samplesPerFrame <= 0 || opus->samplesPerFrame > MAX_PACKET) {
        fprintf(stderr, "Unsupported audio format. Continuing without sound.\n");
        return 0;
    }
    int error;
    audio.packetFrames = opus->samplesPerFrame;
    audio.decoder = opus_multistream_decoder_create(opus->sampleRate, opus->channelCount,
        opus->streams, opus->coupledStreams, opus->mapping, &error);
    if (!audio.decoder || !bm_output_start()) {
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
    if (write - read + frames > CAPACITY) {
        audio.overflow += frames;
        return;
    }
    int start = write % CAPACITY;
    int first = start + frames > CAPACITY ? CAPACITY - start : frames;
    memcpy(audio.pcm + 2 * start, samples, 2 * first * sizeof(float));
    memcpy(audio.pcm, samples + 2 * first, 2 * (frames - first) * sizeof(float));
    atomic_store_explicit(&audio.writeAt, write + frames, memory_order_release);
}

void bm_audio_render(float *samples, uint32_t frames) {
    uint64_t read = atomic_load_explicit(&audio.readAt, memory_order_relaxed);
    uint64_t write = atomic_load_explicit(&audio.writeAt, memory_order_acquire);
    uint32_t available = (uint32_t)(write - read);
    // Retain 10 ms after the first pull. After starvation, rebuffer 20 ms
    // so the next device callback can be serviced even if a packet is late.
    uint32_t threshold = frames + (audio.underruns ? RECOVERY : RESERVE);
    if (threshold > CAPACITY - MAX_PACKET) threshold = CAPACITY - MAX_PACKET;
    if (!audio.playing && available < threshold) {
        memset(samples, 0, 2 * frames * sizeof(float));
        return;
    }
    // Drop stale audio after a device stall, keeping the same recovery margin.
    if (available > frames + MAX_DELAY) {
        uint32_t skip = available - frames - RECOVERY;
        audio.trimmed += skip;
        read += skip;
        available -= skip;
    }
    uint32_t count = available < frames ? available : frames;
    uint32_t start = read % CAPACITY;
    uint32_t first = start + count > CAPACITY ? CAPACITY - start : count;
    memcpy(samples, audio.pcm + 2 * start, 2 * first * sizeof(float));
    memcpy(samples + 2 * first, audio.pcm, 2 * (count - first) * sizeof(float));
    atomic_store_explicit(&audio.readAt, read + count, memory_order_release);
    audio.played += count;
    audio.playing = count == frames;
    if (!audio.playing) {
        memset(samples + 2 * count, 0, 2 * (frames - count) * sizeof(float));
        audio.underruns++;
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
            audio.decoded, audio.played, audio.concealed, audio.overflow + audio.trimmed, audio.underruns);
}

AUDIO_RENDERER_CALLBACKS bm_audio_callbacks(void) {
    return (AUDIO_RENDERER_CALLBACKS){
        .init = initialize, .decodeAndPlaySample = decode, .stop = stop, .cleanup = cleanup,
        .capabilities = CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION,
    };
}
