#pragma once

#import <AppKit/AppKit.h>

// The same original landscape is drawn at the current window/backing scale
// and at build time for the Finder icon.
@interface BMNightSky : NSView
@property CGFloat sidebarWidth;
@property (nonatomic) BOOL compact;
@end
NSImage *BMMoonMark(CGFloat size);
