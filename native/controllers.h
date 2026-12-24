#pragma once

#import <Foundation/Foundation.h>

// Owns GameController handlers only while this window has control.
@interface BMControllers : NSObject
- (void)start;
- (void)stop;
@end
