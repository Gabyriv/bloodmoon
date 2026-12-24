#pragma once

#include <Limelight.h>

// Calls are synchronous. One client process owns one active stream.
int bm_pair(const char *host, int http_port);
int bm_list(const char *host, int http_port);
int bm_launch(const char *host, int http_port, const char *app, bool resume_only, bool host_audio,
              PSTREAM_CONFIGURATION config, PSERVER_INFORMATION server);
// Releases the strings returned in server after LiStopConnection().
void bm_host_cleanup(void);
