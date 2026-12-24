#import "state.h"
#import <Security/Security.h>
#include <openssl/pem.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *const service = @"io.github.gabyriv.Bloodmoon.pairing";

static BOOL fail(NSString **error, NSString *message) {
    if (error) *error = message;
    return NO;
}

// Serialize changes made by the CLI and the app. Keep a handle to the
// private directory while working so all file operations use that directory.
static int lockState(NSString **error) {
    int dir = open(BMStateDirectory().fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    struct stat st;
    if (dir < 0 || fstat(dir, &st) || st.st_uid != geteuid() || (st.st_mode & 077) || flock(dir, LOCK_EX)) {
        if (dir >= 0) close(dir);
        fail(error, @"Couldn’t open the private Bloodmoon folder.");
        return -1;
    }
    return dir;
}

static NSDictionary *decode(NSData *data) {
    if (!data.length || data.length > 65536) return nil;
    id obj = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL];
    return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
}

static NSData *encode(NSDictionary *record) {
    return [NSPropertyListSerialization dataWithPropertyList:record
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
}

static NSDictionary *readFile(int dir, NSString *file, NSString **error) {
    int fd = openat(dir, file.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    struct stat st;
    NSDictionary *record = nil;
    if (fd >= 0 && !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
        !(st.st_mode & 077) && st.st_nlink == 1 && st.st_size > 0 && st.st_size <= 65536) {
        NSMutableData *bytes = [NSMutableData dataWithLength:st.st_size];
        if (read(fd, bytes.mutableBytes, bytes.length) == st.st_size) record = decode(bytes);
    }
    if (fd >= 0) close(fd);
    if (!record) fail(error, @"Missing, insecure or invalid pairing file. Check this computer’s saved record.");
    return record;
}

static BOOL publish(int dir, NSString *file, NSDictionary *record, BOOL replace) {
    NSData *data = encode(record);
    if (!data.length || data.length > 65536) return NO;
    const char *name = file.fileSystemRepresentation;
    NSString *temp = NSUUID.UUID.UUIDString;
    const char *tmp = temp.fileSystemRepresentation;
    int fd = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return NO;
    BOOL complete = write(fd, data.bytes, data.length) == (ssize_t)data.length && !fsync(fd);
    if (close(fd) || !complete || renameatx_np(dir, tmp, dir, name, replace ? 0 : RENAME_EXCL)) {
        unlinkat(dir, tmp, 0);
        return NO;
    }
    return YES;
}

// Bind a random locator to the canonical host and port. Copying another
// host's file cannot select its Keychain item. Never update an existing item.
static NSDictionary *query(BMEndpoint *host, NSString *locator) {
    NSString *account = [NSString stringWithFormat:@"%@/%@", host.address, locator];
    return @{(id)kSecClass: (id)kSecClassGenericPassword,
             (id)kSecAttrService: service, (id)kSecAttrAccount: account};
}

static NSData *secret(NSDictionary *item, NSString **error) {
    NSMutableDictionary *search = item.mutableCopy;
    search[(id)kSecReturnData] = @YES;
    search[(id)kSecMatchLimit] = (id)kSecMatchLimitOne;
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)search, &result);
    if (status != errSecSuccess) {
        fail(error, status == errSecItemNotFound ?
            @"This pairing is missing from Keychain. Verify the host, then forget it and pair again." :
            @"Couldn’t read this pairing. Unlock Keychain and allow Bloodmoon access.");
        return nil;
    }
    return CFBridgingRelease(result);
}

static BOOL validIdentity(NSDictionary *identity, NSString **error) {
    if (!identity) return fail(error, @"Invalid pairing record.");
    for (NSString *key in @[@"id", @"cert", @"key", @"pin", @"httpsPort"]) {
        id value = identity[key];
        if (![value isKindOfClass:NSString.class] || ![value length] ||
            ![value UTF8String] || strlen([value UTF8String]) != [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) {
            return fail(error, @"Invalid pairing record.");
        }
    }
    NSData *client = [identity[@"id"] dataUsingEncoding:NSUTF8StringEncoding];
    NSData *port = [identity[@"httpsPort"] dataUsingEncoding:NSUTF8StringEncoding];
    NSData *pin = [[NSData alloc] initWithBase64EncodedString:identity[@"pin"] options:0];
    if (!bm_valid_identity(client.bytes, client.length, bm_number(port.bytes, port.length), pin.length)) {
        return fail(error, @"Invalid host pin, port or client ID.");
    }
    // Don't retire an old record if its certificate and private key don't match.
    BIO *pem = BIO_new_mem_buf([identity[@"cert"] UTF8String], -1);
    X509 *cert = pem ? PEM_read_bio_X509(pem, NULL, NULL, NULL) : NULL;
    BIO_free(pem);
    pem = BIO_new_mem_buf([identity[@"key"] UTF8String], -1);
    EVP_PKEY *key = pem ? PEM_read_bio_PrivateKey(pem, NULL, NULL, "") : NULL;
    BIO_free(pem);
    BOOL valid = cert && key && X509_check_private_key(cert, key) == 1;
    EVP_PKEY_free(key);
    X509_free(cert);
    return valid || fail(error, @"Invalid client certificate or private key.");
}

static NSString *locatorFor(NSDictionary *record) {
    NSString *ref = record[@"credential"];
    if (![record[@"version"] isEqual:@2] || ![ref isKindOfClass:NSString.class]) return nil;
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:ref];
    return [uuid.UUIDString isEqual:ref] ? ref : nil;
}

static BOOL store(int dir, BMEndpoint *host, NSDictionary *identity, BOOL migrating,
                  NSDictionary **index, NSString **error) {
    if (!validIdentity(identity, error)) return NO;
    NSData *data = encode(identity);
    if (!data || data.length > 65536) return fail(error, @"Couldn’t encode the pairing.");
    NSString *locator = NSUUID.UUID.UUIDString;
    NSDictionary *item = query(host, locator);
    NSMutableDictionary *attributes = item.mutableCopy;
    attributes[(id)kSecAttrLabel] = [@"Bloodmoon – " stringByAppendingString:host.address];
    attributes[(id)kSecValueData] = data;
    if (SecItemAdd((__bridge CFDictionaryRef)attributes, NULL) != errSecSuccess) {
        return fail(error, @"Couldn’t save this pairing. Unlock Keychain and try again.");
    }
    // A failed read-back or file write leaves the original file untouched.
    NSDictionary *record = @{@"version": @2, @"credential": locator};
    if ([secret(item, error) isEqual:data] && publish(dir, host.recordPath.lastPathComponent, record, migrating)) {
        if (index) *index = record;
        return YES;
    }
    SecItemDelete((__bridge CFDictionaryRef)item);
    return fail(error, @"Couldn’t verify and save this pairing. No existing record was replaced.");
}

BOOL BMSavePairing(BMEndpoint *host, NSDictionary *identity, NSString **error) {
    int dir = lockState(error);
    if (dir < 0) return NO;
    BOOL ok = store(dir, host, identity, NO, NULL, error);
    close(dir);
    return ok;
}

NSDictionary *BMLoadPairing(BMEndpoint *host, NSDictionary **index, NSString **error) {
    int dir = lockState(error);
    if (dir < 0) return nil;
    NSDictionary *record = readFile(dir, host.recordPath.lastPathComponent, error);
    NSDictionary *identity = nil;
    if (record && !record[@"credential"] && !record[@"version"]) {
        if (store(dir, host, record, YES, index, error)) identity = record;
    } else if (record) {
        NSString *locator = locatorFor(record);
        if (locator) {
            if (index) *index = record;
            NSData *data = secret(query(host, locator), error);
            if (data) {
                NSDictionary *saved = decode(data);
                if (validIdentity(saved, error)) identity = saved;
            }
        } else fail(error, @"Invalid pairing record.");
    }
    close(dir);
    return identity;
}

// Never revive a forgotten pairing or attach delayed UI changes to a
// newly paired identity. Only this host’s nonsecret choices go on disk.
BOOL BMStoreSettings(BMEndpoint *host, NSString *credential, NSDictionary *settings) {
    int dir = lockState(NULL);
    if (dir < 0) return NO;
    NSString *file = host.recordPath.lastPathComponent;
    NSDictionary *old = readFile(dir, file, NULL);
    BOOL ok = [locatorFor(old) isEqual:credential] &&
        publish(dir, file, @{@"version": @2, @"credential": credential, @"settings": settings}, YES);
    close(dir);
    return ok;
}

BOOL BMForgetHost(BMEndpoint *host, NSString **error) {
    int dir = lockState(error);
    if (dir < 0) return NO;
    NSString *file = host.recordPath.lastPathComponent;
    NSDictionary *record = readFile(dir, file, error);
    BOOL ok = record != nil;
    if (record[@"credential"] || record[@"version"]) {
        NSString *locator = locatorFor(record);
        if (!locator) ok = fail(error, @"Invalid pairing record.");
        else {
            OSStatus result = SecItemDelete((__bridge CFDictionaryRef)query(host, locator));
            if (result != errSecSuccess && result != errSecItemNotFound) {
                ok = fail(error, @"Couldn’t remove the pairing from Keychain. Check access and try again.");
            }
        }
    }
    if (ok && unlinkat(dir, file.fileSystemRepresentation, 0)) {
        ok = fail(error, @"Couldn’t remove the local record. Try Forget Host again.");
    }
    close(dir);
    return ok;
}
