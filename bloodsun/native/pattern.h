#ifndef BLOODSUN_PATTERN_H
#define BLOODSUN_PATTERN_H
#include <stdint.h>
#include <string.h>

static inline void background(uint32_t *pixels, uint32_t w, uint32_t h) {
    for (uint32_t y = 0; y < h; ++y) {
        for (uint32_t x = 0; x < w; ++x) {
            uint32_t r = (x / 3 + y / 7) & 255;
            uint32_t g = (y / 2 + ((x ^ y) & 32)) & 255;
            uint32_t b = ((x / 48 + y / 48) & 1) ? 216 : 36;
            if (y > h * 3 / 4) r = g = b = ((x >> (y / 32 % 5)) & 1) ? 235 : 18;
            pixels[y*w + x] = 0xff000000u | (r << 16) | (g << 8) | b;
        }
    }
}

// Black, white, 13 little-endian data bits and even parity.
static inline void frame_id(uint32_t marker[16][256], uint32_t tick) {
    uint32_t bits = 2 | (tick << 2);
    for (uint32_t i = 0; i < 13; ++i) bits ^= ((tick >> i) & 1) << 15;
    for (uint32_t x = 0; x < 256; ++x) marker[0][x] = (bits >> (x / 16)) & 1 ? 0xffffffffu : 0xff000000u;
    for (uint32_t y = 1; y < 16; ++y) memcpy(marker[y], marker[0], sizeof(marker[0]));
}
#endif
