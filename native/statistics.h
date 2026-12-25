#pragma once
#import <AppKit/AppKit.h>

// Main-thread snapshot taken once a second during playback.
typedef struct {
    double fps, decodeMs, waitMs;
    double incoming, mbps, jitterMs, hostMs;
    uint64_t missing, shortBlocks;
    BOOL poor;
    uint32_t rttMs;
    uint64_t gaps, drops;
    uint64_t paired, busy, rejected, surfaceDrops;
    double maxWaitMs;
    int64_t underruns;
    uint32_t queuedFrames;
    uint64_t silentFrames;
    BOOL hostAudio;
} BMStatistics;

@interface BMStatisticsView : NSView
- (void)update:(BMStatistics)sample;
@end
