// Run manually on macOS. Only this Mac can see the synthetic advertisements.
#import "discovery.h"
#import <dns_sd.h>
#include <arpa/inet.h>
#include <assert.h>

static DNSServiceRef publish(NSString *target, uint16_t port) {
    DNSServiceRef ref;
    assert(!DNSServiceRegister(&ref, 0, kDNSServiceInterfaceIndexLocalOnly,
        NSUUID.UUID.UUIDString.UTF8String, "_nvstream._tcp", "local.", target.UTF8String,
        htons(port), 0, NULL, NULL, NULL));
    return ref;
}

static void waitFor(BOOL (^condition)(void)) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!condition() && end.timeIntervalSinceNow > 0) {
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.03]];
    }
    assert(condition());
}

int main(void) {
    @autoreleasepool {
        BMEndpoint *targetHost = [BMEndpoint discovered:"Game-Room.local." port:49000];
        assert([targetHost.address isEqual:@"game-room.local:49000"]);
        assert([targetHost.recordPath.lastPathComponent isEqual:@"game-room.local-49000.plist"]);
        assert(![BMEndpoint discovered:"host:1234." port:49000]);
        assert(![BMEndpoint discovered:"host.." port:49000]);
        BMDiscovery *browser = [BMDiscovery new];
        NSString *name = [NSUUID.UUID.UUIDString.lowercaseString stringByAppendingString:@".local"];
        NSString *target = [name stringByAppendingString:@"."];
        NSArray *(^matches)(void) = ^NSArray *{
            NSMutableArray *ports = [NSMutableArray array];
            for (BMEndpoint *host in browser.endpoints) {
                if ([host.name isEqual:name]) [ports addObject:@(host.port)];
            }
            return ports;
        };
        [browser startOnInterface:kDNSServiceInterfaceIndexLocalOnly];
        assert(browser.browsing && !browser.errorMessage);
        DNSServiceRef first = publish(target, 47989);
        DNSServiceRef second = publish(target, 48989);
        DNSServiceRef duplicate = publish(target, 48989);
        waitFor(^BOOL { return [matches() isEqual:@[@47989, @48989]]; });
        DNSServiceRefDeallocate(first);
        DNSServiceRefDeallocate(second);
        waitFor(^BOOL { return [matches() isEqual:@[@48989]]; });
        DNSServiceRefDeallocate(duplicate);
        waitFor(^BOOL { return !matches().count; });
        [browser stop];
        assert(!browser.browsing && !browser.endpoints.count);
        puts("PASS: local Bonjour discovery, custom ports, deduplication and removal");
    }
}
