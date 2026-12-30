#pragma once

#import <AppKit/AppKit.h>

// Main thread only. Construct once the first picture is ready and release
// control before stopping Moonlight or whenever the window loses focus.
@interface BMInput : NSObject
@property (readonly) BOOL controlling, relative;
@property (nonatomic) BOOL rawMotion;
- (instancetype)initWithWindow:(NSWindow *)window width:(short)width height:(short)height gamepads:(BOOL)gamepads;
- (BOOL)handleEvent:(NSEvent *)event;
// Retry only while this player's Moonlight connection is live.
- (void)retryReleases;
- (void)releaseControl;
- (void)toggleRelative;
@end
