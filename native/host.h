#pragma once

#import <Foundation/Foundation.h>
#include <Limelight.h>
#include "bloodmoon.h"

NSString *BMStateDirectory(void);
BOOL BMPrivateDirectory(NSString *path);

// Address data is safe for the library to keep. Only a request reads the key.
@interface BMEndpoint : NSObject
@property (readonly) NSString *name, *address, *recordPath;
@property (readonly) int port;
@property (readonly) BOOL paired;
+ (instancetype)parse:(NSString *)text;
+ (instancetype)discovered:(const char *)target port:(uint16_t)port;
+ (NSArray<BMEndpoint *> *)saved;
@end

@interface BMApp : NSObject
@property (readonly) NSString *name;
@property (readonly) int identifier;
@end

// One synchronous transaction per instance, run on the library's serial queue.
// The main thread can cancel a transfer without accessing its credentials.
@interface BMHost : NSObject
@property (atomic) BOOL cancelled;
@property (copy) NSString *expectedCredential;
@property BOOL recovering;
@property double lostAt; // System uptime when this recovery began.
@property (readonly) BOOL retryable;
@property (readonly) NSString *errorMessage;
@property (readonly) int runningID;
@property (readonly) NSString *credential;
@property (readonly) NSDictionary *settings;
- (int)pair:(BMEndpoint *)endpoint showPIN:(void (^)(NSString *pin))show;
- (int)forget:(BMEndpoint *)endpoint;
- (NSArray<BMApp *> *)library:(BMEndpoint *)endpoint;
- (int)launch:(BMEndpoint *)endpoint selection:(NSString *)selection appID:(int)appID
    resumeOnly:(BOOL)resumeOnly hostAudio:(BOOL)hostAudio
    config:(PSTREAM_CONFIGURATION)config server:(PSERVER_INFORMATION)server;
@end

typedef enum { BMHostBusy = -1, BMNoSession = 0, BMLaunch = 1, BMResume = 2 } BMSessionAction;
BMEndpoint *BMCLIEndpoint(const char *host, int port);
int bm_pair(const char *host, int http_port);
int bm_forget(const char *host, int http_port);
int bm_list(const char *host, int http_port);
// Releases the strings returned in server after LiStopConnection().
void bm_host_cleanup(void);
