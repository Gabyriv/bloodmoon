#pragma once

#import <AppKit/AppKit.h>
#import "host.h"

typedef bloodmoon_VideoProfile BMVideoProfile;
int bm_hardware_formats(void);

// Prepare on the serial host queue. Start and disconnect on the main thread.
// The callback runs after Moonlight has stopped and released its media state.
@interface BMPlayer : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property BOOL mute, viewOnly, relativeMouse, disableGamepads, showStatistics;
@property (copy) void (^relativeChanged)(BOOL relative);
// Runs at most once, when the user closes a windowed stream in the active app.
// The connection is still stopping. Wait for play:'s completion to reuse it.
@property (copy) void (^closing)(void);
@property int seconds;
// Only the interactive library can opt in to a rate change via resume.
@property BOOL adaptBitrate;
@property int reductions;
@property (readonly) int resumeKbps;
@property (readonly) BOOL stopping, retryable, closedByUser;
@property (readonly) BOOL failedEncryptedSetup;
@property (readonly) double playedSeconds;
// Set by an owner that reconnects. The stream may then leave a lost address
// early and reports the system uptime at which it would have timed out.
@property BOOL recovers;
@property (readonly) double timeoutAt;
@property (readonly) NSString *failureMessage;
// On the main thread, before preparing a connection. Returns nil on success.
- (NSString *)configureVideo:(BMVideoProfile)profile screen:(NSScreen *)screen;
- (BOOL)prepare:(BMHost *)request endpoint:(BMEndpoint *)endpoint selection:(NSString *)selection
          appID:(int)appID resumeOnly:(BOOL)resumeOnly;
- (void)play:(void (^)(int result))completion;
- (void)disconnect;
@end
