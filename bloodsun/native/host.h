#ifndef BLOODSUN_HOST_H
#define BLOODSUN_HOST_H
#include <stdint.h>

// Keep the C boundary free of COM types. All times use the host's QPC epoch.
typedef struct Sun Sun;
typedef struct {
    uint32_t display, pattern_height, fps, mbps, hevc, save, warmup;
} Settings;
typedef struct { uint32_t width, height, refresh_num, refresh_den; } Mode;
enum { FAILED_FRAME = -1, IDLE, POINTER_ONLY, STALE, ENCODED };
typedef struct {
    int32_t kind;
    uint32_t accumulated;
    uint64_t source_us, acquired_us, ready_us;
    uint32_t bytes, idr;
} Frame;

int32_t sun_console(void);
int32_t sun_list(void);
Sun *sun_open(Settings settings);
Mode sun_mode(Sun *s);
uint64_t sun_time(Sun *s);
int32_t sun_wait(Sun *s, uint64_t until);
Frame sun_frame(Sun *s, uint32_t tick, uint64_t instant, uint64_t end);
int32_t sun_finish(Sun *s);
void sun_close(Sun *s);
#endif
