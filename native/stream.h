#pragma once

#import <AppKit/AppKit.h>
#import "host.h"

// Prepare on the serial host queue. Start and disconnect on the main thread.
// The callback runs after Moonlight has stopped and released its media state.
@interface BMPlayer : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property BOOL mute, viewOnly;
@property int seconds;
- (BOOL)prepare:(BMHost *)request endpoint:(BMEndpoint *)endpoint selection:(NSString *)selection
          appID:(int)appID resumeOnly:(BOOL)resumeOnly;
- (void)play:(void (^)(int result))completion;
- (void)disconnect;
@end
