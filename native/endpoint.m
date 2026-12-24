#import "host.h"
#include <sys/stat.h>
#include <unistd.h>

NSString *BMStateDirectory(void) {
    return NSProcessInfo.processInfo.environment[@"BLOODMOON_STATE_DIR"] ?:
        [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Bloodmoon"];
}

BOOL BMPrivateDirectory(NSString *path) {
    struct stat st;
    return !lstat(path.fileSystemRepresentation, &st) && S_ISDIR(st.st_mode) &&
           st.st_uid == geteuid() && !(st.st_mode & 077);
}

@implementation BMEndpoint
+ (instancetype)endpoint:(NSString *)text parsed:(bloodmoon_Endpoint)parsed {
    if (!parsed.port) return nil;
    BMEndpoint *endpoint = [self new];
    endpoint->_name = [text substringToIndex:parsed.name_len].lowercaseString;
    endpoint->_port = parsed.port;
    endpoint->_address = parsed.port == 47989 ? endpoint.name :
        [NSString stringWithFormat:@"%@:%d", endpoint.name, endpoint.port];
    return endpoint;
}

+ (instancetype)parse:(NSString *)text {
    if (!text.length || text.length > 246) return nil;
    NSData *bytes = [text dataUsingEncoding:NSUTF8StringEncoding];
    return [self endpoint:text parsed:bm_endpoint(bytes.bytes, bytes.length)];
}

+ (instancetype)discovered:(const char *)target port:(uint16_t)port {
    if (!target) return nil;
    bloodmoon_Endpoint parsed = bm_srv_endpoint((const uint8_t *)target, strlen(target), port);
    return parsed.port ? [self endpoint:@(target) parsed:parsed] : nil;
}

- (NSString *)recordPath {
    NSString *file = [NSString stringWithFormat:@"%@-%d.plist", _name, _port];
    return [BMStateDirectory() stringByAppendingPathComponent:file];
}

- (BOOL)paired {
    struct stat st;
    return BMPrivateDirectory(BMStateDirectory()) && !lstat(self.recordPath.fileSystemRepresentation, &st) &&
           S_ISREG(st.st_mode) && st.st_uid == geteuid() && !(st.st_mode & 077) && st.st_size <= 65536;
}

+ (NSArray<BMEndpoint *> *)saved {
    NSString *dir = BMStateDirectory();
    if (!BMPrivateDirectory(dir)) return @[];
    NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL];
    NSMutableArray *saved = [NSMutableArray array];
    for (NSString *file in [files sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        NSData *bytes = [file dataUsingEncoding:NSUTF8StringEncoding];
        BMEndpoint *endpoint = [self endpoint:file parsed:bm_saved_endpoint(bytes.bytes, bytes.length)];
        if (endpoint.paired) [saved addObject:endpoint];
    }
    return saved;
}
@end
