#import "host.h"
#include <sys/stat.h>
#include <unistd.h>

typedef struct { uint32_t nameLength; int port; } Endpoint;
extern Endpoint bm_endpoint(const uint8_t *address, size_t length);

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
+ (instancetype)parse:(NSString *)text {
    if (!text.length || text.length > 246) return nil;
    NSData *bytes = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!bytes.length) return nil;
    Endpoint parsed = bm_endpoint(bytes.bytes, bytes.length);
    if (!parsed.port) return nil;
    BMEndpoint *endpoint = [self new];
    endpoint->_name = [text substringToIndex:parsed.nameLength].lowercaseString;
    endpoint->_port = parsed.port;
    endpoint->_address = parsed.port == 47989 ? endpoint.name :
        [NSString stringWithFormat:@"%@:%d", endpoint.name, endpoint.port];
    return endpoint;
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
        if (![file.pathExtension isEqual:@"plist"]) continue;
        NSString *stem = file.stringByDeletingPathExtension;
        NSRange separator = [stem rangeOfString:@"-" options:NSBackwardsSearch];
        if (separator.location == NSNotFound) continue;
        BMEndpoint *endpoint = [self parse:[stem stringByReplacingCharactersInRange:separator withString:@":"]];
        if ([endpoint.recordPath.lastPathComponent isEqual:file] && endpoint.paired) [saved addObject:endpoint];
    }
    return saved;
}
@end
