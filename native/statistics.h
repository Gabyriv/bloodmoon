#pragma once
#import <AppKit/AppKit.h>

// Main-thread snapshot taken once a second during playback.
typedef struct {
    double fps, decodeMs, waitMs;
    uint32_t rttMs;
    uint64_t gaps, drops;
    int64_t underruns;
    BOOL hostAudio;
} BMStatistics;

@interface BMStatisticsView : NSView
- (void)update:(BMStatistics)sample;
@end
