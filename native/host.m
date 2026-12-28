#import "host.h"
#import <Foundation/Foundation.h>
#import <arpa/inet.h>
#import <curl/curl.h>
#import "state.h"
#import <sys/stat.h>
#import <unistd.h>

_Static_assert(LI_PS_OK == 0 && LI_PS_SEND_REQ == 1, "Check the status codes in pairing.blood");

static void moonlightLog(const char *format, ...) {
    if (!getenv("BLOODMOON_VERBOSE")) return;
    va_list args;
    va_start(args, format);
    vfprintf(stderr, format, args);
    va_end(args);
}

static NSString *token(void) {
    return [NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""];
}

static NSString *field(NSXMLElement *node, NSString *key) {
    NSArray *matches = [node elementsForName:key];
    return matches.count == 1 ? [matches.firstObject stringValue] : nil;
}

static int number(NSString *value) {
    NSData *bytes = [value dataUsingEncoding:NSUTF8StringEncoding];
    return bm_number(bytes.bytes, bytes.length);
}

static size_t receiveBody(char *bytes, size_t size, size_t count, void *context) {
    NSMutableData *data = (__bridge NSMutableData *)context;
    if (!size || count > (1024 * 1024 - data.length) / size) return 0;
    [data appendBytes:bytes length:size * count];
    return size * count;
}

// Moonlight verifies the pairing exchange. Convert its self-signed identity
// from hexadecimal SPKI to libcurl's base64 pin for the final TLS challenge.
static NSString *serverPin(const char *pem) {
    PSERVER_IDENTITY identity = NULL;
    if (!pem || LiComputeServerIdentityFromCert(pem, NULL, 0, &identity) != LI_SID_OK) {
        LiFreeServerIdentity(identity);
        return nil;
    }
    const char *hex = identity->serverId + strlen(LI_SID_PREFIX_SPKI);
    unsigned char hash[32];
    bool ok = strlen(hex) == 2 * sizeof(hash);
    for (size_t i = 0; ok && i < sizeof(hash); i++) {
        ok = sscanf(hex + 2 * i, "%2hhx", &hash[i]) == 1;
    }
    LiFreeServerIdentity(identity);
    return ok ? [[NSData dataWithBytes:hash length:sizeof(hash)] base64EncodedStringWithOptions:0] : nil;
}

static SERVER_INFORMATION active;

// Carry the authenticated peer into Moonlight. Resolving a multi-address
// name again can make the core probe and select a different interface.
static NSString *streamAddress(CURL *curl) {
    char *ip = NULL;
    if (curl_easy_getinfo(curl, CURLINFO_PRIMARY_IP, &ip) != CURLE_OK || !ip) return nil;
    struct in_addr v4;
    struct in6_addr v6;
    if (inet_pton(AF_INET, ip, &v4) == 1) return @(ip);
    // A link-local address without its interface scope isn't usable.
    if (inet_pton(AF_INET6, ip, &v6) == 1 && !IN6_IS_ADDR_LINKLOCAL(&v6)) return @(ip);
    return nil;
}

void bm_host_cleanup(void) {
    free((void *)active.address);
    free((void *)active.serverInfoAppVersion);
    free((void *)active.serverInfoGfeVersion);
    free((void *)active.rtspSessionUrl);
    LiInitializeServerInformation(&active);
}

@interface BMApp ()
@property (readwrite) NSString *name;
@property (readwrite) int identifier;
@end
@implementation BMApp
@end

static int cancelled(void *context, curl_off_t total, curl_off_t now, curl_off_t sent, curl_off_t uploaded) {
    (void)total; (void)now; (void)sent; (void)uploaded;
    return ((__bridge BMHost *)context).cancelled;
}

@interface BMHost ()
@property NSString *name, *clientID, *cert, *key, *pin;
@property int httpPort, httpsPort;
@end

@implementation BMHost {
    BOOL _cancelled;
    CURLM *_transfer;
    dispatch_semaphore_t _stop;
    NSString *_streamAddress, *_peer;
    BOOL _unreached, _looking;
    double _stateAt; // When the last overlapped /serverinfo reply arrived.
}

- (instancetype)init {
    self = [super init];
    if (self) _stop = dispatch_semaphore_create(0);
    return self;
}

- (BOOL)cancelled {
    @synchronized (self) { return _cancelled; }
}

- (void)setCancelled:(BOOL)cancelled {
    @synchronized (self) {
        _cancelled = cancelled;
        if (cancelled && _transfer) curl_multi_wakeup(_transfer);
        if (cancelled) dispatch_semaphore_signal(_stop);
    }
}

// A silent host can leave libcurl's progress callback asleep for a second.
// Keep I/O on the worker. Only the wakeup comes from the main thread.
// Two reads each get `limit` ms from the last reply, as if one followed the
// other. Sunshine answers them in turn, so the list starts first and the state
// is the newer of the two.
- (CURLcode)perform:(CURL *)curl alongside:(CURL *)list limit:(long)limit
         response:(long *)response failed:(CURL **)failed {
    CURLM *multi = curl_multi_init();
    if (!multi) return CURLE_FAILED_INIT;
    CURLMcode status = list ? curl_multi_add_handle(multi, list) : CURLM_OK;
    if (status != CURLM_OK) {
        curl_multi_cleanup(multi);
        return CURLE_FAILED_INIT;
    }
    if (curl_multi_add_handle(multi, curl) != CURLM_OK) {
        if (list) curl_multi_remove_handle(multi, list);
        curl_multi_cleanup(multi);
        return CURLE_FAILED_INIT;
    }
    @synchronized (self) { _transfer = multi; }
    CURLcode result = CURLE_ABORTED_BY_CALLBACK;
    int remaining = list ? 2 : 1;
    CURL *waiting = list;
    double deadline = NSProcessInfo.processInfo.systemUptime + limit / 1000.0;
    while (!self.cancelled) {
        int running = 0;
        status = curl_multi_perform(multi, &running);
        if (status != CURLM_OK) break;
        int pending;
        CURLMsg *message;
        while ((message = curl_multi_info_read(multi, &pending))) {
            if (message->msg != CURLMSG_DONE) continue;
            // Either failure ends both reads, even if the other request is
            // still waiting for its first byte.
            CURLcode code = message->data.result;
            *response = 0;
            if (code == CURLE_OK) code = curl_easy_getinfo(message->easy_handle, CURLINFO_RESPONSE_CODE, response);
            if (code != CURLE_OK || *response != 200) {
                result = code;
                *failed = message->easy_handle;
                goto done;
            }
            remaining--;
            const double now = NSProcessInfo.processInfo.systemUptime;
            if (message->easy_handle == list) waiting = curl;
            else _stateAt = now;
            deadline = now + limit / 1000.0;
        }
        if (!running) {
            result = remaining ? CURLE_FAILED_INIT : CURLE_OK;
            break;
        }
        const double left = deadline - NSProcessInfo.processInfo.systemUptime;
        if (list && left <= 0) {
            result = CURLE_OPERATION_TIMEDOUT;
            *failed = waiting;
            break;
        }
        status = curl_multi_poll(multi, NULL, 0, list && left < 1 ? (int)(left * 1000) + 1 : 1000, NULL);
        if (status != CURLM_OK) break;
    }
done:
    @synchronized (self) { _transfer = NULL; }
    if (list) curl_multi_remove_handle(multi, list);
    curl_multi_remove_handle(multi, curl);
    // Both transfers use the same host and are now detached. A completed
    // transfer doesn't guarantee every resolver thread has finished. Only
    // an IPv4 literal is known to have skipped DNS altogether.
    struct in_addr address;
    const char *name = _name.UTF8String;
    if (name && inet_pton(AF_INET, name, &address) == 1) {
        curl_multi_cleanup(multi);
    } else {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ curl_multi_cleanup(multi); });
    }
    return status == CURLM_OK ? result : CURLE_FAILED_INIT;
}

- (int)fail:(NSString *)message {
    if (!_errorMessage) _errorMessage = message;
    fprintf(stderr, "Bloodmoon: %s\n", message.UTF8String);
    return -1;
}

- (NSXMLElement *)responseRoot:(NSData *)data {
    if (!data) return nil;
    NSString *xml = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!xml || [xml containsString:@"<!DOCTYPE"]) {
        [self fail:@"Invalid Sunshine XML."];
        return nil;
    }
    NSXMLDocument *document = [[NSXMLDocument alloc] initWithXMLString:xml
        options:NSXMLNodeLoadExternalEntitiesNever error:NULL];
    NSXMLElement *root = document.rootElement;
    int status = number([root attributeForName:@"status_code"].stringValue);
    if (![root.name isEqualToString:@"root"] || status != 200) {
        [self fail:[NSString stringWithFormat:@"Sunshine request failed (XML status %d).", status]];
        return nil;
    }
    return root;
}

- (BOOL)prepare:(BMEndpoint *)endpoint pairing:(BOOL)pairing {
    _peer = nil; // Only the attempt that found it may use it.
    if (!endpoint || self.cancelled) return NO;
    LiSetLoggingCallback(moonlightLog);
    _name = endpoint.name;
    _httpPort = endpoint.port;
    NSString *dir = BMStateDirectory();
    if (pairing) {
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
            attributes:@{NSFilePosixPermissions: @0700} error:NULL];
    }
    if (!BMPrivateDirectory(dir)) {
        [self fail:pairing ? @"Use a private state directory owned by you (mode 0700)." :
                              @"No private Bloodmoon state directory. Pair with this host first."];
        return NO;
    }
    if (pairing) {
        struct stat st;
        if (!lstat(endpoint.recordPath.fileSystemRepresentation, &st) || errno != ENOENT) {
            [self fail:@"Refusing to overwrite pairing state. Verify the host and back up its record first."];
            return NO;
        }
        _clientID = [token() substringToIndex:16];
    } else {
        NSString *error = nil;
        NSDictionary *index = nil;
        NSDictionary *record = BMLoadPairing(endpoint, &index, &error);
        _credential = index[@"credential"];
        if ([index[@"settings"] isKindOfClass:NSDictionary.class]) _settings = index[@"settings"];
        if (!record) {
            [self fail:error];
            return NO;
        }
        // A pairing may be replaced between library selection and resume.
        // Compare before sending anything to the new identity.
        if (_expectedCredential && ![_credential isEqual:_expectedCredential]) {
            [self fail:@"This pairing changed. Refresh the app list before reconnecting."];
            return NO;
        }
        _clientID = record[@"id"];
        _cert = record[@"cert"];
        _key = record[@"key"];
        _pin = record[@"pin"];
        _httpsPort = number(record[@"httpsPort"]);
    }
    return YES;
}

- (NSData *)request:(NSString *)path query:(NSString *)query tls:(BOOL)tls timeout:(long)timeout
            appList:(NSMutableData *)apps {
    static dispatch_once_t once;
    static CURLcode initialized;
    dispatch_once(&once, ^{ initialized = curl_global_init(CURL_GLOBAL_DEFAULT); });
    CURL *curl = initialized == CURLE_OK ? curl_easy_init() : NULL;
    if (!curl) {
        [self fail:@"Could not initialize libcurl."];
        return nil;
    }
    NSString *url = [NSString stringWithFormat:@"%@://%@:%d%@?%@", tls ? @"https" : @"http",
                     _name, tls ? _httpsPort : _httpPort, path, query];
    NSMutableData *data = [NSMutableData data];
    CURL *list = NULL, *failed = curl;
    struct curl_slist *peer = NULL;
    BOOL unsent, lookup;
    long status = 0;
    CURLcode result = CURLE_OK;
#define SET(option, value) do { result = curl_easy_setopt(curl, CURLOPT_##option, value); \
                                if (result != CURLE_OK) goto done; } while (0)
    SET(URL, url.UTF8String);
    SET(PROXY, "");
    SET(FOLLOWLOCATION, 0L);
    SET(NOSIGNAL, 1L);
    SET(CONNECTTIMEOUT_MS, 5000L);
    SET(TIMEOUT_MS, apps ? 2 * timeout : timeout ?: 300000L);
    SET(WRITEFUNCTION, receiveBody);
    SET(WRITEDATA, (__bridge void *)data);
    // Some Sunshine versions wait for the first TLS connection to close
    // before sending the second reply. Close each as soon as it finishes.
    if (apps) SET(FORBID_REUSE, 1L);
    // Let Moonlight clean up its own pending pairing on cancellation.
    BOOL cleanup = [path isEqual:@"/unpair"];
    if (!cleanup) {
        if (self.cancelled) { result = CURLE_ABORTED_BY_CALLBACK; goto done; }
        SET(NOPROGRESS, 0L);
        SET(XFERINFOFUNCTION, cancelled);
        SET(XFERINFODATA, (__bridge void *)self);
    }
    if (tls) {
        if (!_pin.length) {
            result = CURLE_SSL_PINNEDPUBKEYNOTMATCH;
            goto done;
        }
        struct curl_blob cert = {(void *)_cert.UTF8String, strlen(_cert.UTF8String), CURL_BLOB_COPY};
        struct curl_blob key = {(void *)_key.UTF8String, strlen(_key.UTF8String), CURL_BLOB_COPY};
        SET(SSLCERTTYPE, "PEM");
        SET(SSLKEYTYPE, "PEM");
        SET(SSLCERT_BLOB, &cert);
        SET(SSLKEY_BLOB, &key);
        // Sunshine's self-signed certificate has no matching DNS identity.
        // libcurl verifies this pin independently before transmitting any HTTP data.
        SET(PINNEDPUBLICKEY, [@"sha256//" stringByAppendingString:_pin].UTF8String);
        SET(SSL_VERIFYPEER, 0L);
        SET(SSL_VERIFYHOST, 0L);
        // The URL keeps the name and the pin is checked again. Only the lookup is skipped.
        if (_peer) {
            peer = curl_slist_append(NULL, [NSString stringWithFormat:@"%@:%d:%@", _name, _httpsPort, _peer].UTF8String);
            SET(RESOLVE, peer);
        }
    }
#undef SET
    if (apps) {
        // Only these two reads can overlap. Copy the complete TLS configuration,
        // including the pin and client identity, before either connection starts.
        if (!tls || ![path isEqual:@"/serverinfo"] || !(list = curl_easy_duphandle(curl))) {
            result = CURLE_FAILED_INIT;
            goto done;
        }
        NSString *listURL = [NSString stringWithFormat:@"https://%@:%d/applist?uniqueid=%@&uuid=%@",
                             _name, _httpsPort, _clientID, token()];
        result = curl_easy_setopt(list, CURLOPT_URL, listURL.UTF8String);
        if (result == CURLE_OK) result = curl_easy_setopt(list, CURLOPT_WRITEDATA, (__bridge void *)apps);
        if (result != CURLE_OK) goto done;
    }
    if (cleanup) {
        result = curl_easy_perform(curl);
        if (result == CURLE_OK) result = curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    } else {
        result = [self perform:curl alongside:list limit:timeout response:&status failed:&failed];
    }
    if (result == CURLE_OK && status == 200 && tls && ([path isEqual:@"/launch"] || [path isEqual:@"/resume"])) {
        _streamAddress = streamAddress(curl);
    }
    // If an address stayed silent for 200 ms before this one answered, the
    // launch or resume after these reads would wait for it again.
    if (result == CURLE_OK && status == 200 && apps) {
        curl_off_t found = 0, connected = 0;
        curl_easy_getinfo(curl, CURLINFO_NAMELOOKUP_TIME_T, &found);
        curl_easy_getinfo(curl, CURLINFO_CONNECT_TIME_T, &connected);
        if (connected - found >= CURL_HET_DEFAULT * 1000) _peer = streamAddress(curl);
    }
done:
    // Only a read that never got a TCP connection may be tried again at once.
    // If two overlap, that is the one that failed, whatever the other did.
    // Anything else could have reached a server, and /resume is never a read.
    unsent = NO;
    if (result == CURLE_COULDNT_CONNECT || result == CURLE_COULDNT_RESOLVE_HOST || result == CURLE_OPERATION_TIMEDOUT) {
        curl_off_t connected = 0;
        unsent = curl_easy_getinfo(failed, CURLINFO_CONNECT_TIME_T, &connected) == CURLE_OK && !connected;
    }
    _unreached = unsent && ([path isEqual:@"/applist"] || [path isEqual:@"/serverinfo"]);
    // The address went away during this attempt. If there was no TCP connection
    // and libcurl wrote no byte of HTTP, no server can have seen the request.
    // Look the name up as usual. Recovery has its own retries and a time limit
    // for each attempt.
    lookup = NO;
    if (peer && unsent && !_recovering && !self.cancelled) {
        long sent = -1;
        lookup = curl_easy_getinfo(curl, CURLINFO_REQUEST_SIZE, &sent) == CURLE_OK && sent == 0;
    }
    if (failed != curl) path = @"/applist";
    if (list) curl_easy_cleanup(list);
    curl_easy_cleanup(curl);
    curl_slist_free_all(peer);
    if (lookup) {
        _peer = nil;
        return [self request:path query:query tls:tls timeout:timeout appList:apps];
    }
    if (result == CURLE_SSL_PINNEDPUBKEYNOTMATCH) {
        [self fail:@"Server identity changed. Verify the host before pairing again."];
    }
    if (result != CURLE_OK || status != 200) {
        _retryable = result == CURLE_OPERATION_TIMEDOUT || result == CURLE_COULDNT_CONNECT ||
            result == CURLE_COULDNT_RESOLVE_HOST || result == CURLE_RECV_ERROR || result == CURLE_SEND_ERROR ||
            result == CURLE_GOT_NOTHING || result == CURLE_PARTIAL_FILE;
        if (!_looking || !_unreached) {
            fprintf(stderr, "Bloodmoon: %s failed (HTTP %ld, %s).\n", path.UTF8String, status,
                    curl_easy_strerror(result));
        }
        if (!_errorMessage) _errorMessage = result == CURLE_OPERATION_TIMEDOUT ?
            @"The request timed out. Check Sunshine and try again." :
            @"Couldn’t reach Sunshine. Check the address, local network access and host status.";
        return nil;
    }
    return data;
}

- (int)pair:(BMEndpoint *)endpoint showPIN:(void (^)(NSString *))show {
    if (![self prepare:endpoint pairing:YES]) return -1;
    PCLIENT_KEYPAIR client = LiGenerateClientKeyPair(NULL);
    if (!client) return [self fail:@"Could not generate client identity."];
    _cert = @(client->clientCertPem);
    _key = @(client->clientKeyPem);
    LiFreeClientKeyPair(client);
    char *pin = LiGeneratePairingPin();
    if (!pin) return [self fail:@"Could not generate pairing PIN."];
    PAIRING_CONFIG config = {.clientCertPem = _cert.UTF8String, .clientKeyPem = _key.UTF8String,
                             .clientDeviceName = "Bloodmoon", .uniqueId = _clientID.UTF8String, .pin = pin};
    PPAIRING_CONTEXT context = LiAllocatePairingContext(&config);
    NSData *body = nil;
    bloodmoon_PairStep step = bloodmoon_PairStep_Start;
    int status;
    for (;;) {
        PHTTP_REQUEST_DATA request = NULL;
        // Cancellation can race a successful transfer. Give Moonlight a
        // missing response so it can clean up before advancing the exchange.
        if (self.cancelled) body = nil;
        status = LiNextPairingStep(context, &request, body.bytes, body.length);
        const char *path = request && request->path ? request->path : "";
        step = bm_pair_step(step, status, (const uint8_t *)path, strlen(path),
            request && request->useHttps, request && !request->timeoutMs, self.cancelled, _pin.length != 0);
        if (status != LI_PS_SEND_REQ || !request) break;

        body = nil;
        if (step != bloodmoon_PairStep_Abort) {
            if (step == bloodmoon_PairStep_Verify) _pin = serverPin(request->unverifiedCertPem);
            if (step == bloodmoon_PairStep_ShowPIN) show(@(pin));
            body = [self request:@(path) query:@(request->query ?: "")
                             tls:request->useHttps timeout:request->timeoutMs appList:nil];
            if (step == bloodmoon_PairStep_Info) {
                _httpsPort = number(field([self responseRoot:body], @"HttpsPort"));
                if (_httpsPort < 1 || _httpsPort > 65535) body = nil;
            }
        }
        LiFreeHttpRequestData(request);
    }
    LiFreePairingPin(pin);
    LiFreePairingContext(context);
    if (status == LI_PS_INCORRECT_PIN) return [self fail:@"Incorrect PIN. Pair again for a new PIN."];
    if (status == LI_PS_ALREADY_IN_PROGRESS) return [self fail:@"Sunshine already has a pairing request in progress."];
    if (step != bloodmoon_PairStep_Save) return [self fail:@"Pairing failed. Check Sunshine and try again."];
    NSDictionary *identity = @{@"id": _clientID, @"cert": _cert, @"key": _key,
                               @"pin": _pin, @"httpsPort": @(_httpsPort).stringValue};
    NSString *error = nil;
    return BMSavePairing(endpoint, identity, &error) ? 0 : [self fail:error];
}

- (NSXMLElement *)get:(NSString *)path arguments:(NSString *)args {
    NSString *query = [NSString stringWithFormat:@"uniqueid=%@&uuid=%@%@", _clientID, token(), args];
    long timeout = args.length ? (_recovering ? 10000 : 120000) : 5000;
    return [self responseRoot:[self request:path query:query tls:YES timeout:timeout appList:nil]];
}

- (NSArray<BMApp *> *)appsFromRoot:(NSXMLElement *)root {
    if (!root) return nil;
    NSMutableArray *result = [NSMutableArray array];
    NSMutableSet *identifiers = [NSMutableSet set];
    for (NSXMLElement *entry in [root elementsForName:@"App"]) {
        int identifier = number(field(entry, @"ID"));
        NSString *name = field(entry, @"AppTitle");
        if (identifier <= 0 || !name.length || [identifiers containsObject:@(identifier)]) {
            [self fail:@"Malformed app list."];
            return nil;
        }
        BMApp *entryApp = [BMApp new];
        entryApp.name = name;
        entryApp.identifier = identifier;
        [identifiers addObject:@(identifier)];
        [result addObject:entryApp];
    }
    return result;
}

- (NSXMLElement *)validatedInfo:(NSXMLElement *)info {
    if (!info) return nil;
    if (number(field(info, @"PairStatus")) != 1) {
        [self fail:@"Sunshine does not recognize this client."];
        return nil;
    }
    NSData *state = [field(info, @"state") dataUsingEncoding:NSUTF8StringEncoding];
    _runningID = bm_running_app(state.bytes, state.length, number(field(info, @"currentgame")));
    if (_runningID < 0) {
        [self fail:@"Unknown Sunshine session state."];
        return nil;
    }
    return info;
}

- (int)forget:(BMEndpoint *)endpoint {
    if (!endpoint || self.cancelled) return -1;
    NSString *error = nil;
    return BMForgetHost(endpoint, &error) ? 0 : [self fail:error];
}

// Read the status, and the app list if there is one, together. Neither changes anything on the host.
- (NSData *)statusWithAppList:(NSMutableData *)list timeout:(long)timeout {
    NSString *query = [NSString stringWithFormat:@"uniqueid=%@&uuid=%@", _clientID, token()];
    return [self request:@"/serverinfo" query:query tls:YES timeout:timeout appList:list];
}

- (NSArray<BMApp *> *)library:(BMEndpoint *)endpoint {
    if (![self prepare:endpoint pairing:NO]) return nil;
    NSMutableData *list = [NSMutableData data];
    NSData *response = [self statusWithAppList:list timeout:5000];
    if (![self validatedInfo:[self responseRoot:response]]) return nil;
    return [self appsFromRoot:[self responseRoot:list]];
}

// While recovering, look for the host again soon if a read never reached it.
// Start over each time, so /resume always follows a fresh pairing, app list and
// status check. Every other failure ends this attempt.
- (int)launch:(BMEndpoint *)endpoint selection:(NSString *)selection appID:(int)appID
    resumeOnly:(BOOL)resumeOnly hostAudio:(BOOL)hostAudio
    config:(PSTREAM_CONFIGURATION)config server:(PSERVER_INFORMATION)server {
    const int formats = config ? config->supportedVideoFormats : 0;
    for (;;) {
        const double start = NSProcessInfo.processInfo.systemUptime;
        int status = [self attempt:endpoint selection:selection appID:appID resumeOnly:resumeOnly
                         hostAudio:hostAudio config:config server:server];
        if (!status || !_recovering || !_unreached) return status;
        const double now = NSProcessInfo.processInfo.systemUptime;
        const double pause = bm_look_again(now - _lostAt, now - start);
        if (pause < 0) return status;
        dispatch_semaphore_wait(_stop, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(pause * NSEC_PER_SEC)));
        if (self.cancelled) return status;
        config->supportedVideoFormats = formats;
        _errorMessage = nil;
        _retryable = _unreached = NO;
        _looking = YES;
    }
}

- (int)attempt:(BMEndpoint *)endpoint selection:(NSString *)selection appID:(int)appID
    resumeOnly:(BOOL)resumeOnly hostAudio:(BOOL)hostAudio
    config:(PSTREAM_CONFIGURATION)config server:(PSERVER_INFORMATION)server {
    if (_recovering && (!resumeOnly || appID <= 0 || !_expectedCredential)) {
        return [self fail:@"Reconnect needs the original pairing and app."];
    }
    if (!config || !server || active.address) return [self fail:@"Invalid or already active stream."];
    if (![self prepare:endpoint pairing:NO]) return -1;
    NSMutableData *list = [NSMutableData data];
    const double begin = NSProcessInfo.processInfo.systemUptime;
    NSData *response = [self statusWithAppList:list timeout:5000];
    if (!response) return -1;
    NSArray *apps = [self appsFromRoot:[self responseRoot:list]];
    if (!apps) return -1;
    int numeric = number(selection);
    int chosen = 0;
    for (BMApp *app in apps) {
        chosen = bm_select_app(chosen, app.identifier, [selection isEqual:app.name], numeric, appID);
        if (chosen < 0) return [self fail:@"Ambiguous app name or ID."];
    }
    if (!chosen) return [self fail:@"No matching Sunshine app. Check the app list."];
    NSXMLElement *info = [self validatedInfo:[self responseRoot:response]];
    // Sunshine ignores the app in /resume and joins whichever one is running.
    // If the app list came well after the state, check that it's still this one.
    // All of these reads share the 10 s that two in a row may take.
    const double now = NSProcessInfo.processInfo.systemUptime;
    if (info && _runningID == chosen && now - _stateAt > 0.1) {
        long left = MAX(1, MIN(5000, (long)((begin + 10 - now) * 1000)));
        info = [self validatedInfo:[self responseRoot:[self statusWithAppList:nil timeout:left]]];
    }
    if (!info) return -1;
    BMSessionAction action = bm_session_action(_runningID, chosen, resumeOnly);
    if (action == BMHostBusy) return [self fail:@"Another app is active. Resume it or quit it in Sunshine before switching apps."];
    if (action == BMNoSession) return [self fail:@"No app is running. Refresh the app list to launch it."];
    BOOL resume = action == BMResume;
    NSString *version = field(info, @"appversion");
    NSString *gfe = field(info, @"GfeVersion");
    int codecs = number(field(info, @"ServerCodecModeSupport"));
    if (!version.length || codecs < 0) return [self fail:@"Sunshine did not report valid video capabilities."];
    BOOL hdr = (config->supportedVideoFormats & VIDEO_FORMAT_MASK_10BIT) != 0;
    config->supportedVideoFormats = bm_host_formats(config->supportedVideoFormats, codecs,
                                                     config->height, config->fps, config->streamingRemotely == STREAM_CFG_REMOTE);
    if (!config->supportedVideoFormats) {
        return [self fail:hdr ? @"Sunshine cannot stream HDR with this codec. Check the host or turn off HDR." :
            @"Sunshine and this Mac have no shared codec for this setting. Try Automatic."];
    }

    arc4random_buf(config->remoteInputAesKey, sizeof(config->remoteInputAesKey));
    uint32_t keyID = arc4random();
    uint32_t iv = htonl(keyID);
    memset(config->remoteInputAesIv, 0, sizeof(config->remoteInputAesIv));
    memcpy(config->remoteInputAesIv, &iv, sizeof(iv));
    NSMutableString *key = [NSMutableString string];
    for (size_t i = 0; i < sizeof(config->remoteInputAesKey); i++) {
        [key appendFormat:@"%02x", (unsigned char)config->remoteInputAesKey[i]];
    }
    NSString *args = [NSString stringWithFormat:
        @"&appid=%d&mode=%dx%dx%d&hdrMode=%d&additionalStates=1&sops=0&rikey=%@&rikeyid=%d"
         "&localAudioPlayMode=%d&surroundAudioInfo=%d&remoteControllersBitmap=0&gcmap=0&gcpersist=0%s",
        chosen, config->width, config->height, config->fps, hdr, key, (int32_t)keyID, hostAudio,
        SURROUNDAUDIOINFO_FROM_AUDIO_CONFIGURATION(config->audioConfiguration),
        LiGetLaunchUrlQueryParameters()];
    NSXMLElement *reply = [self get:resume ? @"/resume" : @"/launch" arguments:args];
    if (!reply) return -1;
    NSString *url = field(reply, @"sessionUrl0");
    NSURLComponents *session = url ? [NSURLComponents componentsWithString:url] : nil;
    if (number(field(reply, resume ? @"resume" : @"gamesession")) != 1 ||
        !session.host.length || session.port.integerValue < 1 || session.port.integerValue > 65535 ||
        (![session.scheme isEqual:@"rtspenc"] && ![session.scheme isEqual:@"rtsp"])) {
        return [self fail:@"Sunshine did not return a streaming session."];
    }
    active.address = strdup((_streamAddress ?: _name).UTF8String);
    active.serverInfoAppVersion = strdup(version.UTF8String);
    active.serverInfoGfeVersion = gfe ? strdup(gfe.UTF8String) : NULL;
    active.serverCodecModeSupport = codecs;
    active.rtspSessionUrl = strdup(url.UTF8String);
    if (!active.address || !active.serverInfoAppVersion || !active.rtspSessionUrl) {
        bm_host_cleanup();
        return [self fail:@"Could not retain session information."];
    }
    *server = active;
    return 0;
}
@end

BMEndpoint *BMCLIEndpoint(const char *host, int port) {
    return host ? [BMEndpoint parse:[NSString stringWithFormat:@"%s:%d", host, port]] : nil;
}

int bm_pair(const char *host, int port) {
    @autoreleasepool {
        int status = [[BMHost new] pair:BMCLIEndpoint(host, port) showPIN:^(NSString *pin) {
            fprintf(stderr, "Sunshine pairing PIN: %s\n", pin.UTF8String);
        }];
        if (!status) puts("Paired with Sunshine.");
        return status;
    }
}

int bm_forget(const char *host, int port) {
    @autoreleasepool {
        if ([[BMHost new] forget:BMCLIEndpoint(host, port)]) return -1;
        puts("Forgot this host on this Mac.");
        return 0;
    }
}

int bm_list(const char *host, int port) {
    @autoreleasepool {
        BMHost *client = [BMHost new];
        if (![client prepare:BMCLIEndpoint(host, port) pairing:NO]) return -1;
        NSArray *apps = [client appsFromRoot:[client get:@"/applist" arguments:@""]];
        if (!apps) return -1;
        for (BMApp *app in apps) printf("%d\t%s\n", app.identifier, app.name.UTF8String);
        return 0;
    }
}
