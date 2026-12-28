// Inject exact samples and cursor positions without an encoder or a device.
#include "../native/audio.c"
#include <assert.h>
#include <math.h>

bool bm_audio_early_start(void) { return false; }
bool bm_output_start(void) { return true; }
void bm_output_stop(void) {}

static void prepare(uint32_t available) {
    audio = (typeof(audio)){0};
    audio.pull = (AudioPull)bm_audio_callback(&audio.playout, CAPACITY, MAX_PACKET);
    audio.playout.playing = 1;
    audio.readAt = CAPACITY - 1;
    audio.writeAt = audio.readAt + available;
    // Poison every unpublished slot, including the first one after wrap.
    for (unsigned i = 0; i < 2 * CAPACITY; i++) audio.pcm[i] = NAN;
}

static void pair(unsigned offset, float value) {
    unsigned i = (CAPACITY - 1 + offset) % CAPACITY;
    audio.pcm[2 * i] = value;
    audio.pcm[2 * i + 1] = -value;
}

static void check_drift_after_gap(unsigned offset) {
    prepare(0);
    audio.playout.playing = 0;
    memset(audio.pcm, 0, sizeof(audio.pcm));
    float out[512 * 2];
    // Eight minutes of 5 ms packets at +50 ppm. Hold arrivals for 25 ms
    // after ten seconds, then deliver the backlog on the next pull.
    for (uint64_t t = 0; t < 48000 * 480; t += 512) {
        uint64_t host = (t + offset) * 20001 / 20000;
        if (host < 480000 || host >= 481200)
            audio.writeAt = CAPACITY - 1 + (host / 240 + 1) * 240;
        bm_audio_render(out, 512);
    }
    assert(audio.playout.underruns == 1 && audio.playout.trimmed == 0);
}

int main(void) {
    float out[4];
    prepare(4);
    for (unsigned i = 0; i < 4; i++) pair(i, (i + 1) / 8.f);
    bm_audio_render(out, 1);
    assert(out[0] == 0.125f && out[1] == -0.125f);
    pair(0, NAN); // The producer can already reuse the previous slot.
    audio.phase = 512;
    bm_audio_render(out, 1);
    // Halfway along a linear ramp, using the saved previous stereo pair.
    assert(out[0] == 0.3125f && out[1] == -0.3125f);

    for (unsigned count = 1; count <= 2; count++) {
        prepare(count);
        audio.phase = 512;
        audio.previous[0] = 0.5f;
        audio.previous[1] = -0.5f;
        for (unsigned i = 0; i < count; i++) pair(i, 0.5f);
        bm_audio_render(out, count);
        for (unsigned i = 0; i < count; i++)
            assert(out[2 * i] == 0.5f && out[2 * i + 1] == -0.5f);
    }

    // After a trim or underrun, never interpolate across the discontinuity.
    prepare(1922);
    pair(961, 0.25f);
    audio.phase = 512;
    bm_audio_render(out, 1);
    assert(audio.playout.trimmed == 961 && audio.phase == 0);
    assert(out[0] == 0.25f && out[1] == -0.25f);
    prepare(1);
    pair(0, 0.75f);
    audio.phase = 512;
    bm_audio_render(out, 2);
    assert(audio.playout.underruns == 1 && audio.phase == 0);
    assert(out[0] == 0.75f && out[1] == -0.75f && out[2] == 0 && out[3] == 0);
    for (unsigned offset = 0; offset < 240; offset += 20) check_drift_after_gap(offset);
    puts("PASS: saved stereo history, published lookahead, phase reset and drift after a gap");
}
