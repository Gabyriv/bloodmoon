#pragma once
#import <AppKit/AppKit.h>

@interface BMLibrary : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate>
@property (readonly) NSWindow *window;
@end
