// Link only into a separate test executable. Exercise the production Blood
// entry point and C ABI with a deterministic 64-bit clock, without any GPU.
#include "../native/host.h"
#include "../native/pattern.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

struct Sun { uint64_t now; uint32_t warmup, height; int fault; };
enum { STALL = 1, POINTERS, LOST, FLUSH, FINAL_WRITE };

int32_t sun_console(void) { return 1; }
int32_t sun_list(void) {
    // Give the Python decoder the actual marker cells from the C generator.
    uint32_t tile[16][256];
    for (unsigned i = 0; i < 7200; ++i) {
        frame_id(tile, i);
        for (unsigned x = 8; x < 256; x += 16) putchar(tile[8][x] & 1 ? '1' : '0');
        putchar('\n');
    }
    return 1;
}

Sun *sun_open(Settings o) {
    assert((o.pattern_height == 2160 || o.pattern_height == 1080) && !o.display);
    assert(o.fps == 120 && o.mbps == 7 && o.hevc && !o.save);
    Sun *s = calloc(1, sizeof(*s));
    assert(s);
    s->now = 10000000000ULL;
    s->warmup = o.warmup;
    s->height = o.pattern_height;
    const char *fault = getenv("SUN_TEST_FAULT");
    s->fault = fault ? atoi(fault) : 0;
    return s;
}

Mode sun_mode(Sun *s) { return (Mode){s->height * 16 / 9, s->height, 0, 0}; }
uint64_t sun_time(Sun *s) { return s->now; }
int32_t sun_wait(Sun *s, uint64_t until) {
    assert(until > s->now);
    s->now = until;
    return 1;
}
Frame sun_frame(Sun *s, uint32_t tick, uint64_t instant, uint64_t end) {
    assert(instant == s->now && instant < end);
    if (s->fault == POINTERS) { s->now += 3000; return (Frame){ .kind = POINTER_ONLY }; }
    if (s->fault == LOST) return (Frame){ .kind = FAILED_FRAME };
    Frame f = { .kind = ENCODED, .source_us = instant, .acquired_us = instant,
                .bytes = tick ? 3530 : 24000, .idr = tick == 0 };
    if (s->warmup) {
        assert(tick == 8 - s->warmup);
        --s->warmup;
        s->now += 22000;
    } else s->now += s->fault == STALL && tick == 7 ? 40500 : 1500;
    f.ready_us = s->now;
    // The final file write runs after the timestamp used for the deadline.
    if (s->fault == FINAL_WRITE && end - instant <= 8334) s->now = end + 137;
    return f;
}
int32_t sun_finish(Sun *s) { return s->fault != FLUSH; }
void sun_close(Sun *s) { free(s); }
