#pragma once

#import "host.h"

// Synchronous. Call from the host worker, never a media callback.
// The file is a locator. Reading an old record migrates it before returning.
NSDictionary *BMLoadPairing(BMEndpoint *host, NSDictionary **index, NSString **error);
BOOL BMStoreSettings(BMEndpoint *host, NSString *credential, NSDictionary *settings);
BOOL BMSavePairing(BMEndpoint *host, NSDictionary *identity, NSString **error);
BOOL BMForgetHost(BMEndpoint *host, NSString **error);
