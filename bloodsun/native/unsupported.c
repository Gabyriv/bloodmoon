// Allow CLI and scheduling tests on development hosts. Never substitute
// software rendering, a local desktop or synthetic results for Windows NVENC.
#include "host.h"
#include <stdio.h>
int32_t sun_console(void) { return 0; }
int32_t sun_list(void) {
    fprintf(stderr, "Bloodsun capture requires Windows x64 and an NVIDIA GPU.\n");
    return 0;
}
Sun *sun_open(Settings settings) { (void)settings; sun_list(); return NULL; }
Mode sun_mode(Sun *s) { (void)s; return (Mode){0}; }
uint64_t sun_time(Sun *s) { (void)s; return 0; }
int32_t sun_wait(Sun *s, uint64_t until) { (void)s; (void)until; return 0; }
Frame sun_frame(Sun *s, uint32_t tick, uint64_t instant, uint64_t end) {
    (void)s; (void)tick; (void)instant; (void)end;
    return (Frame){ .kind = FAILED_FRAME };
}
int32_t sun_finish(Sun *s) { (void)s; return 0; }
void sun_close(Sun *s) { (void)s; }
