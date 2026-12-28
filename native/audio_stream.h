// The build includes this ahead of Moonlight's src/AudioStream.c, and nowhere
// else. Its receiver sets the socket's timeout right after it decides how many
// packets to discard. Pass that count on. Renaming the local breaks the build.
#include "Limelight-internal.h"

int bm_audio_timeout(SOCKET s, int ms, uint32_t *packetsToDrop);
#define setNonFatalRecvTimeoutMs(s, ms) bm_audio_timeout(s, ms, &packetsToDrop)
