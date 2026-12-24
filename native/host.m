#import "host.h"
#import <Foundation/Foundation.h>
#import <arpa/inet.h>
#import <curl/curl.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>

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
    NSInteger n = value.integerValue;
    if (n < 0 || n > INT_MAX || ![value isEqualToString:@(n).stringValue]) return -1;
    return (int)n;
}

// The host capability bits differ from the client's VIDEO_FORMAT bits for AV1.
static int serverFormats(int codecs) {
    int formats = 0;
    if (codecs & SCM_H264) formats |= VIDEO_FORMAT_H264;
    if (codecs & SCM_HEVC) formats |= VIDEO_FORMAT_H265;
    if (codecs & SCM_HEVC_MAIN10) formats |= VIDEO_FORMAT_H265_MAIN10;
    if (codecs & SCM_AV1_MAIN8) formats |= VIDEO_FORMAT_AV1_MAIN8;
    if (codecs & SCM_AV1_MAIN10) formats |= VIDEO_FORMAT_AV1_MAIN10;
    return formats;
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
@property NSString *name, *path, *clientID, *cert, *key, *pin;
@property int httpPort, httpsPort;
@end

@implementation BMHost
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
    if (!endpoint || self.cancelled) return NO;
    LiSetLoggingCallback(moonlightLog);
    _name = endpoint.name;
    _httpPort = endpoint.port;
    _path = endpoint.recordPath;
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
        if (!lstat(_path.fileSystemRepresentation, &st) || errno != ENOENT) {
            [self fail:@"Refusing to overwrite pairing state. Verify the host and back up its record first."];
            return NO;
        }
        _clientID = [token() substringToIndex:16];
    } else {
        if (!endpoint.paired) {
            [self fail:@"Missing or insecure pairing file. Pair with this host and port first."];
            return NO;
        }
        NSDictionary *record = [NSDictionary dictionaryWithContentsOfURL:[NSURL fileURLWithPath:_path] error:NULL];
        for (NSString *key in @[@"id", @"cert", @"key", @"pin", @"httpsPort"]) {
            if (![record[key] isKindOfClass:NSString.class] || ![record[key] length]) {
                [self fail:@"Invalid pairing record."];
                return NO;
            }
        }
        _clientID = record[@"id"];
        _cert = record[@"cert"];
        _key = record[@"key"];
        _pin = record[@"pin"];
        _httpsPort = number(record[@"httpsPort"]);
        if (_httpsPort < 1 || _httpsPort > 65535 ||
            [[NSData alloc] initWithBase64EncodedString:_pin options:0].length != 32 ||
            _clientID.length != 16 || strspn(_clientID.UTF8String, "0123456789ABCDEF") != 16) {
            [self fail:@"Invalid host pin, port or client ID."];
            return NO;
        }
    }
    return YES;
}

- (int)savePairing {
    NSDictionary *record = @{@"id": _clientID, @"cert": _cert, @"key": _key,
                             @"pin": _pin, @"httpsPort": @(_httpsPort).stringValue};
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:record
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (!data) return [self fail:@"Could not encode pairing record."];
    // Publish the complete record atomically, without replacing another pairing.
    NSString *temporary = [_path stringByAppendingFormat:@".%@.tmp", token()];
    int fd = open(temporary.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0) return [self fail:@"Could not create a new pairing record."];
    size_t offset = 0;
    while (offset < data.length) {
        ssize_t n = write(fd, (const uint8_t *)data.bytes + offset, data.length - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        offset += n;
    }
    if (close(fd) || offset != data.length ||
        renamex_np(temporary.fileSystemRepresentation, _path.fileSystemRepresentation, RENAME_EXCL)) {
        unlink(temporary.fileSystemRepresentation);
        return [self fail:@"Could not save pairing record."];
    }
    return 0;
}

- (NSData *)request:(NSString *)path query:(NSString *)query tls:(BOOL)tls timeout:(long)timeout {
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
    long status = 0;
    CURLcode result = CURLE_OK;
#define SET(option, value) do { result = curl_easy_setopt(curl, CURLOPT_##option, value); \
                                if (result != CURLE_OK) goto done; } while (0)
    SET(URL, url.UTF8String);
    SET(PROXY, "");
    SET(FOLLOWLOCATION, 0L);
    SET(NOSIGNAL, 1L);
    SET(CONNECTTIMEOUT_MS, 5000L);
    SET(TIMEOUT_MS, timeout ?: 300000L);
    SET(WRITEFUNCTION, receiveBody);
    SET(WRITEDATA, (__bridge void *)data);
    // Let Moonlight clean up its own pending pairing on cancellation.
    if (![path isEqual:@"/unpair"]) {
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
    }
#undef SET
    result = curl_easy_perform(curl);
    if (result == CURLE_OK) result = curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
done:
    curl_easy_cleanup(curl);
    if (result == CURLE_SSL_PINNEDPUBKEYNOTMATCH) {
        [self fail:@"Server identity changed. Verify the host before pairing again."];
    }
    if (result != CURLE_OK || status != 200) {
        fprintf(stderr, "Bloodmoon: %s failed (HTTP %ld, %s).\n", path.UTF8String, status,
                curl_easy_strerror(result));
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
    PHTTP_REQUEST_DATA request;
    int status;
    while ((status = LiNextPairingStep(context, &request, body.bytes, body.length)) == LI_PS_SEND_REQ) {
        NSString *path = @(request->path);
        if (request->useHttps) _pin = serverPin(request->unverifiedCertPem);
        if (!request->timeoutMs && !self.cancelled) show(@(pin));
        body = [self request:path query:@(request->query) tls:request->useHttps timeout:request->timeoutMs];
        if ([path isEqualToString:@"/serverinfo"]) {
            _httpsPort = number(field([self responseRoot:body], @"HttpsPort"));
            if (_httpsPort < 1 || _httpsPort > 65535) body = nil;
        }
        LiFreeHttpRequestData(request);
    }
    LiFreePairingPin(pin);
    LiFreePairingContext(context);
    if (status == LI_PS_INCORRECT_PIN) return [self fail:@"Incorrect PIN. Pair again for a new PIN."];
    if (status == LI_PS_ALREADY_IN_PROGRESS) return [self fail:@"Sunshine already has a pairing request in progress."];
    if (status != LI_PS_OK || !_pin) return [self fail:@"Pairing failed. Check Sunshine and try again."];
    return [self savePairing];
}

- (NSXMLElement *)get:(NSString *)path arguments:(NSString *)args {
    NSString *query = [NSString stringWithFormat:@"uniqueid=%@&uuid=%@%@", _clientID, token(), args];
    return [self responseRoot:[self request:path query:query tls:YES timeout:args.length ? 120000 : 5000]];
}

- (NSArray<BMApp *> *)apps {
    NSXMLElement *root = [self get:@"/applist" arguments:@""];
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

- (NSXMLElement *)serverInfo {
    NSXMLElement *info = [self get:@"/serverinfo" arguments:@""];
    if (!info) return nil;
    if (number(field(info, @"PairStatus")) != 1) {
        [self fail:@"Sunshine does not recognize this client."];
        return nil;
    }
    NSString *state = field(info, @"state");
    BOOL busy = [state hasSuffix:@"_SERVER_BUSY"];
    _runningID = busy ? number(field(info, @"currentgame")) : 0;
    if ((busy && _runningID <= 0) || (!busy && ![state hasSuffix:@"_SERVER_FREE"])) {
        [self fail:@"Unknown Sunshine session state."];
        return nil;
    }
    return info;
}

- (NSArray<BMApp *> *)library:(BMEndpoint *)endpoint {
    if (![self prepare:endpoint pairing:NO] || ![self serverInfo]) return nil;
    return [self apps];
}

- (int)launch:(BMEndpoint *)endpoint selection:(NSString *)selection appID:(int)appID
    resumeOnly:(BOOL)resumeOnly hostAudio:(BOOL)hostAudio
    config:(PSTREAM_CONFIGURATION)config server:(PSERVER_INFORMATION)server {
    if (!config || !server || active.address) return [self fail:@"Invalid or already active stream."];
    if (![self prepare:endpoint pairing:NO]) return -1;
    NSArray *apps = [self apps];
    if (!apps) return -1;
    // The GUI checks both fields in case an ID was reassigned after refresh.
    // The CLI accepts either an ID or an unambiguous title.
    int chosen = 0;
    for (BMApp *app in apps) {
        if (appID ? (app.identifier == appID && [selection isEqual:app.name]) :
            ([selection isEqual:app.name] || number(selection) == app.identifier)) {
            if (chosen) return [self fail:@"Ambiguous app name or ID."];
            chosen = app.identifier;
        }
    }
    if (!chosen) return [self fail:@"No matching Sunshine app. Check the app list."];
    NSXMLElement *info = [self serverInfo];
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
    config->supportedVideoFormats &= serverFormats(codecs);
    if (!config->supportedVideoFormats) {
        return [self fail:hdr ? @"Sunshine cannot stream HDR with this codec. Check the host or turn off HDR." :
            @"Sunshine and this Mac have no shared codec for this setting. Try Automatic."];
    }
    // Preserve the original default. For other automatic modes, the core
    // negotiates AV1, then HEVC, then H.264 from the mutually supported set.
    if (config->height == 1080 && config->fps == 60 && (config->supportedVideoFormats & VIDEO_FORMAT_H264)) {
        config->supportedVideoFormats = VIDEO_FORMAT_H264;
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
    active.address = strdup(_name.UTF8String);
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

int bm_list(const char *host, int port) {
    @autoreleasepool {
        BMHost *client = [BMHost new];
        if (![client prepare:BMCLIEndpoint(host, port) pairing:NO]) return -1;
        NSArray *apps = [client apps];
        if (!apps) return -1;
        for (BMApp *app in apps) printf("%d\t%s\n", app.identifier, app.name.UTF8String);
        return 0;
    }
}
