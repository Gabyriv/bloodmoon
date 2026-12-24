#import "discovery.h"
#import <dns_sd.h>
#include <arpa/inet.h>

// Keep each interface's advertisement separate until display. Removing a
// Wi-Fi record should not remove an identical service still on Ethernet.
@interface BMService : NSObject
@property DNSServiceRef resolver;
@property BMEndpoint *endpoint;
@end
@implementation BMService
- (void)dealloc {
    if (_resolver) DNSServiceRefDeallocate(_resolver);
}
@end

@implementation BMDiscovery {
    DNSServiceRef _browser;
    NSMutableDictionary<NSString *, BMService *> *_services;
}

- (BOOL)browsing { return _browser != NULL; }

- (NSArray<BMEndpoint *> *)endpoints {
    NSMutableDictionary *unique = [NSMutableDictionary dictionary];
    for (BMService *service in _services.objectEnumerator) {
        if (service.endpoint) unique[service.endpoint.address] = service.endpoint;
    }
    NSArray *names = [unique.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    return [unique objectsForKeys:names notFoundMarker:NSNull.null];
}

- (void)notify {
    if (_changed) _changed();
}

- (void)stop {
    if (_browser) DNSServiceRefDeallocate(_browser);
    _browser = NULL;
    [_services removeAllObjects];
    _errorMessage = nil;
}

- (void)dealloc { [self stop]; }

- (void)failed:(DNSServiceErrorType)error {
    [self stop];
    _errorMessage = error == kDNSServiceErr_PolicyDenied || error == kDNSServiceErr_NoAuth ?
        @"Allow local network access in System Settings." : @"Bonjour unavailable. Enter an address or try again.";
    [self notify];
}

static void resolved(DNSServiceRef ref, DNSServiceFlags flags, uint32_t index, DNSServiceErrorType error,
                     const char *fullName, const char *host, uint16_t port, uint16_t size,
                     const unsigned char *txt, void *context) {
    (void)flags; (void)index; (void)fullName; (void)size; (void)txt;
    BMDiscovery *browser = (__bridge BMDiscovery *)context;
    for (NSString *key in browser->_services) {
        BMService *service = browser->_services[key];
        if (service.resolver != ref) continue;
        if (error) {
            [browser->_services removeObjectForKey:key];
        } else {
            // Display the actual SRV target and port, never a service's self-reported alias.
            NSString *name = @(host);
            if ([name hasSuffix:@"."]) name = [name substringToIndex:name.length - 1];
            service.endpoint = [BMEndpoint parse:[NSString stringWithFormat:@"%@:%u", name, ntohs(port)]];
        }
        [browser notify];
        return;
    }
}

static void found(DNSServiceRef ref, DNSServiceFlags flags, uint32_t index, DNSServiceErrorType error,
                  const char *name, const char *type, const char *domain, void *context) {
    (void)ref;
    BMDiscovery *browser = (__bridge BMDiscovery *)context;
    if (error) { [browser failed:error]; return; }
    NSString *key = [NSString stringWithFormat:@"%u/%s", index, name];
    if (!(flags & kDNSServiceFlagsAdd)) {
        [browser->_services removeObjectForKey:key];
        [browser notify];
        return;
    }
    if (browser->_services[key] || browser->_services.count >= 64) return;
    DNSServiceRef resolver;
    if (DNSServiceResolve(&resolver, 0, index, name, type, domain, resolved, context)) return;
    BMService *service = [BMService new];
    service.resolver = resolver;
    if (DNSServiceSetDispatchQueue(resolver, dispatch_get_main_queue())) return;
    browser->_services[key] = service;
}

- (void)startOnInterface:(uint32_t)index {
    [self stop];
    _services = [NSMutableDictionary dictionary];
    DNSServiceRef browser;
    DNSServiceErrorType error = DNSServiceBrowse(&browser, 0, index, "_nvstream._tcp", "local.",
                                                 found, (__bridge void *)self);
    if (!error) {
        _browser = browser;
        error = DNSServiceSetDispatchQueue(browser, dispatch_get_main_queue());
    }
    if (error) [self failed:error];
    else [self notify];
}
@end
