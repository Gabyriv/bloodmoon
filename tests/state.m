// Run by tests/host.py against a temporary legacy record. Only this binary
// replaces the three Keychain calls, so it can simulate a denied operation
// without changing the user's Keychain or its lock state.
#import "state.h"
#import <Security/Security.h>
#include <assert.h>

static NSData *stored;
static NSString *account;
static BOOL denyAdd, badRead, denyDelete;

OSStatus testItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    assert(!result && !stored);
    if (denyAdd) return errSecInteractionNotAllowed;
    NSDictionary *item = (__bridge NSDictionary *)attributes;
    stored = item[(id)kSecValueData];
    account = item[(id)kSecAttrAccount];
    assert(stored.length && account.length);
    return errSecSuccess;
}

OSStatus testItemCopy(CFDictionaryRef query, CFTypeRef *result) {
    assert([account isEqual:((__bridge NSDictionary *)query)[(id)kSecAttrAccount]]);
    NSData *value = badRead ? [NSData data] : stored;
    *result = CFBridgingRetain(value);
    return errSecSuccess;
}

OSStatus testItemDelete(CFDictionaryRef query) {
    assert([account isEqual:((__bridge NSDictionary *)query)[(id)kSecAttrAccount]]);
    if (denyDelete) return errSecAuthFailed;
    account = nil;
    stored = nil;
    return errSecSuccess;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2 && getenv("BLOODMOON_STATE_DIR"));
        BMEndpoint *host = [BMEndpoint parse:@(argv[1])];
        assert([host.name isEqual:@"127.0.0.1"]);
        NSData *legacy = [NSData dataWithContentsOfFile:host.recordPath];
        assert(legacy.length);
        NSString *error = nil;
        denyAdd = YES;
        assert(!BMLoadPairing(host, NULL, &error) && error && !stored);
        assert([legacy isEqual:[NSData dataWithContentsOfFile:host.recordPath]]);
        denyAdd = NO;
        badRead = YES;
        assert(!BMLoadPairing(host, NULL, NULL) && !stored);
        assert([legacy isEqual:[NSData dataWithContentsOfFile:host.recordPath]]);
        badRead = NO;

        NSDictionary *identity = [NSPropertyListSerialization propertyListWithData:legacy
            options:0 format:NULL error:NULL];
        // A competing first write loses the exclusive rename and rolls back.
        assert(!BMSavePairing(host, identity, NULL) && !stored);
        assert([legacy isEqual:[NSData dataWithContentsOfFile:host.recordPath]]);
        assert([BMLoadPairing(host, NULL, NULL) isEqual:identity] && stored);
        badRead = YES;
        error = nil;
        assert(!BMLoadPairing(host, NULL, &error) && error);
        badRead = NO;
        denyDelete = YES;
        assert(!BMForgetHost(host, NULL) && stored && host.paired);
        assert([BMLoadPairing(host, NULL, NULL) isEqual:identity]);
        denyDelete = NO;
        assert(BMForgetHost(host, NULL) && !stored && !host.paired);
    }
}
