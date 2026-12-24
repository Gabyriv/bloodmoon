#pragma once

#import <AppKit/AppKit.h>
#import "host.h"

// Mirrors VideoProfile in src/quality.blood. Formats use VIDEO_FORMAT_* bits.
typedef struct { int32_t height, fps, kbps, formats; } BMVideoProfile;
BMVideoProfile bm_profile(int height, int fps, int codec, int hdr, int mbps);
int bm_hardware_formats(void);

// Prepare on the serial host queue. Start and disconnect on the main thread.
// The callback runs after Moonlight has stopped and released its media state.
@interface BMPlayer : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property BOOL mute, viewOnly;
@property int seconds;
// On the main thread, before preparing a connection. Returns nil on success.
- (NSString *)configureVideo:(BMVideoProfile)profile screen:(NSScreen *)screen;
- (BOOL)prepare:(BMHost *)request endpoint:(BMEndpoint *)endpoint selection:(NSString *)selection
          appID:(int)appID resumeOnly:(BOOL)resumeOnly;
- (void)play:(void (^)(int result))completion;
- (void)disconnect;
@end
