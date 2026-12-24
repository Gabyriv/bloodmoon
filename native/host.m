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

static int fail(const char *message) {
    fprintf(stderr, "Bloodmoon: %s\n", message);
    return -1;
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

static NSXMLElement *responseRoot(NSData *data) {
    if (!data) return nil;
    NSString *xml = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!xml || [xml containsString:@"<!DOCTYPE"]) {
        fail("Invalid Sunshine XML.");
        return nil;
    }
    NSXMLDocument *document = [[NSXMLDocument alloc] initWithXMLString:xml
        options:NSXMLNodeLoadExternalEntitiesNever error:NULL];
    NSXMLElement *root = document.rootElement;
    int status = number([root attributeForName:@"status_code"].stringValue);
    if (![root.name isEqualToString:@"root"] || status != 200) {
        fprintf(stderr, "Bloodmoon: Sunshine request failed (XML status %d).\n", status);
        return nil;
    }
    return root;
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

@interface BMHost : NSObject
@property NSString *name, *path, *clientID, *cert, *key, *pin;
@property int httpPort, httpsPort;
@end

@implementation BMHost
- (instancetype)initWithHost:(const char *)host port:(int)port pairing:(BOOL)pairing {
    self = [super init];
    if (!self) return nil;
    if (!host || !*host || strlen(host) > 240 || port < 1 || port > 65535 ||
        strspn(host, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-") != strlen(host) ||
        *host == '.' || strstr(host, "..")) {
        fail("Expected a bare DNS name or IPv4 address and a valid HTTP port.");
        return nil;
    }
    LiSetLoggingCallback(moonlightLog);
    _name = @(host).lowercaseString;
    _httpPort = port;
    NSString *dir = NSProcessInfo.processInfo.environment[@"BLOODMOON_STATE_DIR"] ?:
        [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Bloodmoon"];
    struct stat st;
    if (pairing) {
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
            attributes:@{NSFilePosixPermissions: @0700} error:NULL];
    }
    _path = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%d.plist", _name, port]];
    if (lstat(dir.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode) ||
        st.st_uid != geteuid() || (st.st_mode & 077)) {
        fail(pairing ? "Use a private state directory owned by you (mode 0700)." :
                       "No private Bloodmoon state directory. Pair with this host first.");
        return nil;
    }
    int stateStatus = lstat(_path.fileSystemRepresentation, &st);
    if (pairing) {
        if (stateStatus == 0 || errno != ENOENT) {
            fprintf(stderr, "Refusing to overwrite pairing state at %s. "
                            "To pair again, move this file to a private backup first.\n", _path.fileSystemRepresentation);
            return nil;
        }
        _clientID = [token() substringToIndex:16];
    } else {
        if (stateStatus != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 077) ||
            st.st_size > 65536) {
            fail("Missing or insecure pairing file. Pair with this host and port first.");
            return nil;
        }
        NSDictionary *record = [NSDictionary dictionaryWithContentsOfURL:[NSURL fileURLWithPath:_path] error:NULL];
        for (NSString *key in @[@"id", @"cert", @"key", @"pin", @"httpsPort"]) {
            if (![record[key] isKindOfClass:NSString.class] || ![record[key] length]) {
                fail("Invalid pairing record.");
                return nil;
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
            fail("Invalid host pin, port or client ID.");
            return nil;
        }
    }
    return self;
}

- (int)savePairing {
    NSDictionary *record = @{@"id": _clientID, @"cert": _cert, @"key": _key,
                             @"pin": _pin, @"httpsPort": @(_httpsPort).stringValue};
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:record
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (!data) return fail("Could not encode pairing record.");
    // Publish the complete record atomically, without replacing another pairing.
    NSString *temporary = [_path stringByAppendingFormat:@".%@.tmp", token()];
    int fd = open(temporary.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0) return fail("Could not create a new pairing record.");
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
        return fail("Could not save pairing record.");
    }
    return 0;
}

- (NSData *)request:(NSString *)path query:(NSString *)query tls:(BOOL)tls timeout:(long)timeout {
    static dispatch_once_t once;
    static CURLcode initialized;
    dispatch_once(&once, ^{ initialized = curl_global_init(CURL_GLOBAL_DEFAULT); });
    CURL *curl = initialized == CURLE_OK ? curl_easy_init() : NULL;
    if (!curl) {
        fail("Could not initialize libcurl.");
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
        fprintf(stderr, "Server identity changed. Verify the host before moving %s and pairing again.\n",
                _path.fileSystemRepresentation);
    }
    if (result != CURLE_OK || status != 200) {
        fprintf(stderr, "Bloodmoon: %s failed (HTTP %ld, %s).\n", path.UTF8String, status,
                curl_easy_strerror(result));
        return nil;
    }
    return data;
}

- (int)pair {
    PCLIENT_KEYPAIR client = LiGenerateClientKeyPair(NULL);
    if (!client) return fail("Could not generate client identity.");
    _cert = @(client->clientCertPem);
    _key = @(client->clientKeyPem);
    LiFreeClientKeyPair(client);
    char *pin = LiGeneratePairingPin();
    if (!pin) return fail("Could not generate pairing PIN.");
    PAIRING_CONFIG config = {.clientCertPem = _cert.UTF8String, .clientKeyPem = _key.UTF8String,
                             .clientDeviceName = "Bloodmoon", .uniqueId = _clientID.UTF8String, .pin = pin};
    PPAIRING_CONTEXT context = LiAllocatePairingContext(&config);
    NSData *body = nil;
    PHTTP_REQUEST_DATA request;
    int status;
    while ((status = LiNextPairingStep(context, &request, body.bytes, body.length)) == LI_PS_SEND_REQ) {
        NSString *path = @(request->path);
        if (request->useHttps) _pin = serverPin(request->unverifiedCertPem);
        if (!request->timeoutMs) fprintf(stderr, "Sunshine pairing PIN: %s\n", pin);
        body = [self request:path query:@(request->query) tls:request->useHttps timeout:request->timeoutMs];
        if ([path isEqualToString:@"/serverinfo"]) {
            _httpsPort = number(field(responseRoot(body), @"HttpsPort"));
            if (_httpsPort < 1 || _httpsPort > 65535) body = nil;
        }
        LiFreeHttpRequestData(request);
    }
    LiFreePairingPin(pin);
    LiFreePairingContext(context);
    if (status == LI_PS_INCORRECT_PIN) return fail("Incorrect PIN. Run pair again for a new PIN.");
    if (status != LI_PS_OK || !_pin) {
        fprintf(stderr, "Bloodmoon: pairing failed (Moonlight status %d).\n", status);
        return -1;
    }
    if ([self savePairing]) return -1;
    puts("Paired with Sunshine.");
    return 0;
}

- (NSXMLElement *)get:(NSString *)path arguments:(NSString *)args {
    NSString *query = [NSString stringWithFormat:@"uniqueid=%@&uuid=%@%@", _clientID, token(), args];
    return responseRoot([self request:path query:query tls:YES timeout:args.length ? 120000 : 5000]);
}

- (int)appID:(NSString *)app {
    NSXMLElement *root = [self get:@"/applist" arguments:@""];
    if (!root) return -1;
    int chosen = 0;
    for (NSXMLElement *entry in [root elementsForName:@"App"]) {
        int identifier = number(field(entry, @"ID"));
        NSString *name = field(entry, @"AppTitle");
        if (identifier <= 0 || !name.length) return fail("Malformed app list.");
        if (!app) {
            printf("%d\t%s\n", identifier, name.UTF8String);
        } else if ([app isEqualToString:name] || number(app) == identifier) {
            if (chosen) return fail("Ambiguous app name or ID.");
            chosen = identifier;
        }
    }
    if (app && !chosen) return fail("No matching Sunshine app. Check the app list.");
    return chosen;
}
@end

int bm_pair(const char *host, int port) {
    @autoreleasepool {
        BMHost *client = [[BMHost alloc] initWithHost:host port:port pairing:YES];
        return client ? [client pair] : -1;
    }
}

int bm_list(const char *host, int port) {
    @autoreleasepool {
        BMHost *client = [[BMHost alloc] initWithHost:host port:port pairing:NO];
        return client ? [client appID:nil] : -1;
    }
}

static SERVER_INFORMATION active;

void bm_host_cleanup(void) {
    free((void *)active.address);
    free((void *)active.serverInfoAppVersion);
    free((void *)active.serverInfoGfeVersion);
    free((void *)active.rtspSessionUrl);
    LiInitializeServerInformation(&active);
}

int bm_launch(const char *host, int port, const char *app, bool resume_only, bool host_audio,
              PSTREAM_CONFIGURATION config, PSERVER_INFORMATION server) {
    @autoreleasepool {
        if (!config || !server || active.address) return fail("Invalid or already active stream.");
        BMHost *client = [[BMHost alloc] initWithHost:host port:port pairing:NO];
        if (!client) return -1;
        NSString *selection = app && *app ? @(app) : @"Desktop";
        if (!selection) return fail("Invalid app name.");
        int appID = [client appID:selection];
        if (appID <= 0) return -1;
        NSXMLElement *info = [client get:@"/serverinfo" arguments:@""];
        if (!info) return -1;
        if (number(field(info, @"PairStatus")) != 1) return fail("Sunshine does not recognize this client.");
        NSString *version = field(info, @"appversion");
        NSString *gfe = field(info, @"GfeVersion");
        int codecs = number(field(info, @"ServerCodecModeSupport"));
        if (!version.length || codecs < 0 || !(codecs & SCM_H264)) return fail("H.264 hosting unavailable.");
        NSString *state = field(info, @"state");
        BOOL resume = [state hasSuffix:@"_SERVER_BUSY"];
        if (resume && number(field(info, @"currentgame")) != appID) return fail("Another app is active. Resume it or quit it in Sunshine before switching apps.");
        if (!resume && ![state hasSuffix:@"_SERVER_FREE"]) return fail("Unknown Sunshine session state.");
        if (resume_only && !resume) return fail("No app is running. Use stream to launch it.");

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
            @"&appid=%d&mode=%dx%dx%d&additionalStates=1&sops=0&rikey=%@&rikeyid=%d"
             "&localAudioPlayMode=%d&surroundAudioInfo=%d&remoteControllersBitmap=0&gcmap=0&gcpersist=0%s",
            appID, config->width, config->height, config->fps, key, (int32_t)keyID, host_audio,
            SURROUNDAUDIOINFO_FROM_AUDIO_CONFIGURATION(config->audioConfiguration),
            LiGetLaunchUrlQueryParameters()];
        NSXMLElement *reply = [client get:resume ? @"/resume" : @"/launch" arguments:args];
        if (!reply) return -1;
        NSString *url = field(reply, @"sessionUrl0");
        NSURLComponents *session = url ? [NSURLComponents componentsWithString:url] : nil;
        if (number(field(reply, resume ? @"resume" : @"gamesession")) != 1 ||
            !session.host.length || session.port.integerValue < 1 || session.port.integerValue > 65535 ||
            (![session.scheme isEqual:@"rtspenc"] && ![session.scheme isEqual:@"rtsp"])) {
            return fail("Sunshine did not return a streaming session.");
        }
        active.address = strdup(host);
        active.serverInfoAppVersion = strdup(version.UTF8String);
        active.serverInfoGfeVersion = gfe ? strdup(gfe.UTF8String) : NULL;
        active.serverCodecModeSupport = codecs;
        active.rtspSessionUrl = strdup(url.UTF8String);
        if (!active.address || !active.serverInfoAppVersion || !active.rtspSessionUrl) {
            bm_host_cleanup();
            return fail("Could not retain session information.");
        }
        *server = active;
        return 0;
    }
}
