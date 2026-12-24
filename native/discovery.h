#pragma once

#import "host.h"

// DNS-SD events and object lifetimes are confined to the main queue.
@interface BMDiscovery : NSObject
@property (readonly) BOOL browsing;
@property (readonly) NSArray<BMEndpoint *> *endpoints;
@property (readonly) NSString *errorMessage;
@property (copy) void (^changed)(void);
- (void)startOnInterface:(uint32_t)index;
- (void)stop;
@end
