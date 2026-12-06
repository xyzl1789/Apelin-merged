// SPDX-License-Identifier: MIT
#import "APPluginStore.h"
#import "APPluginArchive.h"
#import "../Runtime/APPluginInternal.h"
#import <CommonCrypto/CommonDigest.h>
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <stdio.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

NSErrorDomain const APPluginStoreErrorDomain = @"com.xyzl.apelin.plugin-store";
enum { StoreEntryLimit = 128, StorePluginLimit = 64, AuthorizationLimit = 4096 };
static BOOL Reject(NSError **error, APPluginStoreError code) {
    if (error) {
        NSString *message;
        switch (code) {
            case APPluginStoreInvalid: message = @"插件来源或存储不是受支持的真实目录和普通文件。"; break;
            case APPluginStoreChanged: message = @"插件、授权或目录已改变，请重新读取并确认。"; break;
            case APPluginStoreConflict: message = @"插件名称已存在、存在大小写别名或目标无效，未覆盖。"; break;
            case APPluginStoreBusy: message = @"其他插件管理操作正在进行，请稍后重试。"; break;
            case APPluginStoreLimit: message = @"插件存储或文件超过数量、字节上限。"; break;
            case APPluginStoreWriteFailed: message = @"插件事务写入失败，没有发布本次暂存内容。"; break;
            case APPluginStoreUncertain: message = @"插件可能已更新，但同步、复核或清理未完成；请重新读取，现场已保留。"; break;
        }
        *error = [NSError errorWithDomain:APPluginStoreErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return NO;
}
static BOOL Identity(struct stat a, struct stat b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode && a.st_uid == b.st_uid && a.st_gid == b.st_gid;
}
static BOOL Snapshot(struct stat a, struct stat b) {
    return Identity(a, b) && a.st_size == b.st_size && a.st_nlink == b.st_nlink &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec;
}
static BOOL Directory(struct stat st, BOOL owned) {
    return S_ISDIR(st.st_mode) && (!owned || (st.st_uid == getuid() && !(st.st_mode & 0022)));
}
static BOOL Named(int parent, NSString *name, struct stat expected, BOOL full) {
    struct stat now;
    return fstatat(parent, name.fileSystemRepresentation, &now, AT_SYMLINK_NOFOLLOW) == 0 &&
        (full ? Snapshot(now, expected) : Identity(now, expected));
}
static int OpenRoot(NSURL *url, BOOL owned, NSString **canonical, struct stat *st) {
    NSString *path = url.isFileURL ? url.path : nil;
    if (!path.isAbsolutePath || [path rangeOfString:@"\0"].location != NSNotFound) return -1;
    char *resolved = realpath(path.fileSystemRepresentation, NULL);
    if (!resolved) return -1;
    NSString *real = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:resolved length:strlen(resolved)];
    free(resolved);
    struct stat named, opened;
    if (lstat(path.fileSystemRepresentation, &named) || !Directory(named, owned)) return -1;
    int fd = open(real.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return -1;
    if (fstat(fd, &opened) || !Directory(opened, owned) || !Identity(named, opened)) { close(fd); return -1; }
    *canonical = real; *st = opened;
    return fd;
}
static BOOL RootNamed(NSURL *original, NSString *canonical, int fd, struct stat expected, BOOL owned) {
    struct stat st, named;
    return fstat(fd, &st) == 0 && Identity(st, expected) && Directory(st, owned) &&
        lstat(original.path.fileSystemRepresentation, &named) == 0 && Identity(st, named) &&
        lstat(canonical.fileSystemRepresentation, &named) == 0 && Identity(st, named);
}
static NSArray<NSString *> *Names(int fd, NSUInteger limit) {
    int scan = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (scan < 0) return nil;
    DIR *directory = fdopendir(scan);
    if (!directory) { close(scan); return nil; }
    NSMutableArray *names = [NSMutableArray new];
    BOOL valid = YES; errno = 0;
    struct dirent *entry;
    while ((entry = readdir(directory))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        NSString *name = [[NSString alloc] initWithUTF8String:entry->d_name];
        if (!name || names.count >= limit) { valid = NO; break; }
        [names addObject:name]; errno = 0;
    }
    if (errno) valid = NO;
    closedir(directory);
    return valid ? [names sortedArrayUsingSelector:@selector(compare:)] : nil;
}
static NSData *ReadFile(int parent, NSString *name, NSUInteger limit, BOOL owned, NSMutableDictionary *stats) {
    int fd = openat(parent, name.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return nil;
    struct stat before, after;
    BOOL valid = fstat(fd, &before) == 0 && S_ISREG(before.st_mode) && before.st_nlink == 1 && before.st_size >= 0 &&
        (uint64_t)before.st_size <= limit && (!owned || (before.st_uid == getuid() && !(before.st_mode & 0022))) && Named(parent, name, before, YES);
    NSMutableData *bytes = valid ? [NSMutableData dataWithLength:(NSUInteger)before.st_size] : nil;
    NSUInteger used = 0;
    while (valid && used < bytes.length) {
        ssize_t count = read(fd, (uint8_t *)bytes.mutableBytes + used, bytes.length - used);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { valid = NO; break; }
        used += (NSUInteger)count;
    }
    uint8_t extra;
    ssize_t last = -1;
    if (valid) { do { last = read(fd, &extra, 1); } while (last < 0 && errno == EINTR); }
    valid = valid && last == 0 && fstat(fd, &after) == 0 && Snapshot(before, after) && Named(parent, name, after, YES);
    close(fd);
    if (!valid) return nil;
    stats[name] = [NSValue valueWithBytes:&after objCType:@encode(struct stat)];
    return bytes.copy;
}
static NSString *UTF8(NSData *bytes) {
    NSString *text = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
    return text && [[text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO] isEqualToData:bytes] ? text : nil;
}
static BOOL PanelComponentName(NSString *name) {
    if (!name.length || name.length > 64 || [name hasPrefix:@"."] || [name isEqual:@"."] || [name isEqual:@".."] ||
        [name rangeOfString:@"\\"].location != NSNotFound || [name rangeOfString:@"\0"].location != NSNotFound) return NO;
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-')) return NO;
    }
    return YES;
}
static BOOL PanelAssetName(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString;
    return [@[@"html", @"htm", @"css", @"js", @"mjs", @"json", @"svg", @"png", @"jpg", @"jpeg", @"gif", @"webp", @"ico", @"woff", @"woff2", @"ttf", @"otf"] containsObject:ext];
}
static BOOL ReadUIAssets(int fd, NSString *prefix, NSMutableDictionary *files, NSMutableDictionary *fileStats,
                         NSMutableDictionary *dirStats, NSUInteger *total, NSUInteger *nodes) {
    struct stat before, after;
    NSArray *names = Names(fd, 128);
    if (fstat(fd, &before) || !Directory(before, NO) || !names || *nodes + names.count > 256) return NO;
    *nodes += names.count;
    dirStats[prefix] = [NSValue valueWithBytes:&before objCType:@encode(struct stat)];
    for (NSString *name in names) {
        if (!PanelComponentName(name)) return NO;
        NSString *path = [prefix stringByAppendingFormat:@"/%@", name];
        struct stat st;
        if (fstatat(fd, name.fileSystemRepresentation, &st, AT_SYMLINK_NOFOLLOW)) return NO;
        if (S_ISDIR(st.st_mode)) {
            if ([path componentsSeparatedByString:@"/"].count > 10) return NO;
            int child = openat(fd, name.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
            struct stat opened;
            BOOL valid = child >= 0 && fstat(child, &opened) == 0 && Snapshot(st, opened) && Named(fd, name, opened, YES);
            if (valid) valid = ReadUIAssets(child, path, files, fileStats, dirStats, total, nodes);
            if (child >= 0) close(child);
            if (!valid || !Named(fd, name, opened, YES)) return NO;
            struct stat afterChild; [dirStats[path] getValue:&afterChild size:sizeof(afterChild)];
            if (!Snapshot(st, afterChild)) return NO;
        } else {
            if (!S_ISREG(st.st_mode) || !PanelAssetName(path) || files.count >= APPluginPanelFileLimit + 2) return NO;
            NSMutableDictionary *oneStat = [NSMutableDictionary new];
            NSData *data = ReadFile(fd, name, APPluginPanelAssetLimit, NO, oneStat);
            if (!data || !data.length || data.length > APPluginPanelTotalLimit - *total) return NO;
            struct stat fileStat; [oneStat[name] getValue:&fileStat size:sizeof(fileStat)];
            files[path] = data; fileStats[path] = oneStat[name]; *total += data.length;
        }
    }
    NSArray *afterNames = Names(fd, 128);
    return fstat(fd, &after) == 0 && Snapshot(before, after) && [names isEqualToArray:afterNames];
}
static NSSet<NSString *> *ExpectedChildren(NSString *prefix, NSDictionary *files, NSDictionary *dirs) {
    NSMutableSet *children = [NSMutableSet new];
    for (NSString *path in files) if ([path hasPrefix:[prefix stringByAppendingString:@"/"]]) {
        NSString *tail = [path substringFromIndex:prefix.length + 1];
        [children addObject:[[tail componentsSeparatedByString:@"/"] firstObject]];
    }
    for (NSString *path in dirs) if ([path hasPrefix:[prefix stringByAppendingString:@"/"]]) {
        NSString *tail = [path substringFromIndex:prefix.length + 1];
        [children addObject:[[tail componentsSeparatedByString:@"/"] firstObject]];
    }
    return children;
}
static BOOL VerifyUIAssets(int fd, NSString *prefix, NSDictionary *files, NSDictionary *fileStats, NSDictionary *dirStats) {
    struct stat expected, current;
    NSValue *saved = dirStats[prefix];
    NSArray *names = Names(fd, 128);
    if (!saved || !names || fstat(fd, &current)) return NO;
    [saved getValue:&expected size:sizeof(expected)];
    if (!Snapshot(expected, current) || ![[NSSet setWithArray:names] isEqualToSet:ExpectedChildren(prefix, files, dirStats)]) return NO;
    for (NSString *name in names) {
        NSString *path = [prefix stringByAppendingFormat:@"/%@", name];
        if (dirStats[path]) {
            int child = openat(fd, name.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
            BOOL valid = child >= 0 && VerifyUIAssets(child, path, files, fileStats, dirStats);
            if (child >= 0) close(child);
            if (!valid) return NO;
        } else {
            NSValue *value = fileStats[path];
            if (!value) return NO;
            struct stat st; [value getValue:&st size:sizeof(st)];
            if (!Named(fd, name, st, YES)) return NO;
        }
    }
    return YES;
}
static NSDictionary *ReadFiles(int fd, BOOL stored, NSDictionary **stats, struct stat *directory) {
    struct stat before, after;
    NSArray *names = Names(fd, 4);
    NSArray *baseStored = @[@"authorization.json", @"backend.js", @"manifest.json"];
    NSArray *baseSource = @[@"backend.js", @"manifest.json"];
    BOOL hasPanel = stored ? [names isEqualToArray:@[@"authorization.json", @"backend.js", @"manifest.json", @"panel.zip"]] :
        [names isEqualToArray:@[@"backend.js", @"manifest.json", @"ui"]];
    BOOL validNames = stored ? ([names isEqualToArray:baseStored] || hasPanel) : ([names isEqualToArray:baseSource] || hasPanel);
    if (fstat(fd, &before) || !Directory(before, stored) || !names || !validNames) return nil;
    NSMutableDictionary *files = [NSMutableDictionary new], *snapshots = [NSMutableDictionary new];
    NSArray *expected = stored ? (hasPanel ? @[@"authorization.json", @"backend.js", @"manifest.json", @"panel.zip"] : baseStored) : baseSource;
    for (NSString *name in expected) {
        NSUInteger limit = [name isEqual:@"manifest.json"] ? APPluginManifestLimit : [name isEqual:@"backend.js"] ? APPluginSourceLimit :
            [name isEqual:@"panel.zip"] ? APPluginPanelArchiveLimit : AuthorizationLimit;
        NSData *bytes = ReadFile(fd, name, limit, stored, snapshots);
        if (!bytes) return nil;
        files[name] = bytes;
    }
    if (!stored && hasPanel) {
        int uiFD = openat(fd, "ui", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        struct stat uiStat;
        NSMutableDictionary *dirStats = [NSMutableDictionary new], *assetStats = [NSMutableDictionary new];
        NSUInteger total = 0, nodes = 0;
        BOOL uiValid = uiFD >= 0 && fstat(uiFD, &uiStat) == 0 && Directory(uiStat, NO) && Named(fd, @"ui", uiStat, YES) &&
            ReadUIAssets(uiFD, @"ui", files, assetStats, dirStats, &total, &nodes) &&
            VerifyUIAssets(uiFD, @"ui", files, assetStats, dirStats) && Named(fd, @"ui", uiStat, YES);
        if (uiFD >= 0) close(uiFD);
        if (!uiValid) return nil;
        [snapshots addEntriesFromDictionary:assetStats];
    }
    for (NSString *name in expected) {
        struct stat st; [snapshots[name] getValue:&st size:sizeof(st)];
        if (!Named(fd, name, st, YES)) return nil;
    }
    NSArray *afterNames = Names(fd, 4);
    if (fstat(fd, &after) || !Snapshot(before, after) || ![names isEqualToArray:afterNames]) return nil;
    *stats = snapshots.copy; *directory = after;
    return files.copy;
}
static APPreparedPlugin *Prepared(NSDictionary *files, NSError **error) {
    NSData *manifestBytes = files[@"manifest.json"], *sourceBytes = files[@"backend.js"];
    NSString *manifest = UTF8(manifestBytes), *source = UTF8(sourceBytes);
    if (!manifest || !source) { Reject(error, APPluginStoreInvalid); return nil; }
    NSMutableDictionary<NSString *, NSData *> *panelFiles = [NSMutableDictionary new];
    if (files[@"panel.zip"]) {
        NSDictionary *package = APPluginReadPackageZIP(files[@"panel.zip"], error);
        if (!package || ![package[@"manifest.json"] isEqual:manifestBytes] || ![package[@"backend.js"] isEqual:sourceBytes]) {
            Reject(error, APPluginStoreChanged); return nil;
        }
        for (NSString *name in package) if ([name hasPrefix:@"ui/"]) panelFiles[name] = package[name];
    } else {
        for (NSString *name in files) if ([name hasPrefix:@"ui/"]) panelFiles[name] = files[name];
    }
    return APPreparePluginWithPanelFiles(manifest, source, panelFiles, error);
}
APPreparedPlugin *APPreparePluginAtDirectory(NSURL *directory, NSError **error) {
    if (error) *error = nil;
    NSString *canonical = nil; struct stat root, after;
    int fd = OpenRoot(directory, NO, &canonical, &root);
    if (fd < 0) { Reject(error, APPluginStoreInvalid); return nil; }
    NSDictionary *stats = nil;
    NSDictionary *files = ReadFiles(fd, NO, &stats, &after);
    BOOL valid = files && Snapshot(root, after) && RootNamed(directory, canonical, fd, root, NO);
    close(fd);
    if (!valid) { Reject(error, APPluginStoreInvalid); return nil; }
    return Prepared(files, error);
}
APPreparedPlugin *APPreparePluginAtURL(NSURL *url, NSError **error) {
    if (error) *error = nil;
    if (![url isFileURL] || !url.path.isAbsolutePath || [url.path rangeOfString:@"\0"].location != NSNotFound) {
        Reject(error, APPluginStoreInvalid); return nil;
    }
    struct stat source;
    if (lstat(url.path.fileSystemRepresentation, &source)) { Reject(error, APPluginStoreInvalid); return nil; }
    if (S_ISDIR(source.st_mode)) return APPreparePluginAtDirectory(url, error);
    if (!S_ISREG(source.st_mode) || source.st_nlink != 1) { Reject(error, APPluginStoreInvalid); return nil; }
    NSURL *parentURL = [url URLByDeletingLastPathComponent]; NSString *canonical = nil;
    struct stat root, after; int fd = OpenRoot(parentURL, NO, &canonical, &root);
    if (fd < 0) { Reject(error, APPluginStoreInvalid); return nil; }
    NSMutableDictionary *stats = [NSMutableDictionary new];
    NSData *archive = ReadFile(fd, url.lastPathComponent, APPluginPanelArchiveLimit, NO, stats);
    struct stat readSnapshot = {0};
    if (archive) [stats[url.lastPathComponent] getValue:&readSnapshot size:sizeof(readSnapshot)];
    BOOL valid = archive && Snapshot(source, readSnapshot) && fstat(fd, &after) == 0 && Snapshot(root, after) &&
        RootNamed(parentURL, canonical, fd, root, NO);
    close(fd);
    if (!valid) { Reject(error, APPluginStoreInvalid); return nil; }
    NSDictionary *files = APPluginReadPackageZIP(archive, error);
    return files ? Prepared(files, error) : nil;
}
static NSDictionary *Authorization(APPreparedPlugin *plugin, BOOL enabled) {
    return @{@"schemaVersion": @1, @"pluginID": plugin.identifier, @"enabled": @(enabled),
        @"reviewDigest": enabled ? plugin.reviewDigest : @"", @"capabilities": enabled ? plugin.requestedCapabilities : @[],
        @"revision": NSUUID.UUID.UUIDString};
}
static NSDictionary *ParseAuthorization(NSData *bytes, APPreparedPlugin *plugin) {
    if (bytes.length > AuthorizationLimit) return nil;
    NSString *text = UTF8(bytes);
    NSDictionary *value = text ? APPluginParseJSON(text, NULL) : nil;
    if (!value || !APPluginOnlyKeys(value, @[@"schemaVersion", @"pluginID", @"enabled", @"reviewDigest", @"capabilities", @"revision"]) || value.count != 6) return nil;
    NSNumber *version = value[@"schemaVersion"], *enabled = value[@"enabled"];
    if (![version isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)version) == CFBooleanGetTypeID() || ![version isEqual:@1] ||
        ![enabled isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)enabled) != CFBooleanGetTypeID() ||
        ![value[@"pluginID"] isEqual:plugin.identifier] || ![value[@"revision"] isKindOfClass:NSString.class]) return nil;
    NSUUID *revision = [[NSUUID alloc] initWithUUIDString:value[@"revision"]];
    if (!revision || ![revision.UUIDString isEqual:value[@"revision"]]) return nil;
    BOOL on = enabled.boolValue;
    return [value[@"reviewDigest"] isEqual:(on ? plugin.reviewDigest : @"")] &&
        [value[@"capabilities"] isEqual:(on ? plugin.requestedCapabilities : @[])] ? value : nil;
}
static NSData *Fingerprint(NSDictionary *files) {
    CC_SHA256_CTX context; CC_SHA256_Init(&context);
    const char tag[] = "APPluginStore-v1"; CC_SHA256_Update(&context, tag, sizeof(tag));
    for (NSString *name in [files.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSData *key = [name dataUsingEncoding:NSUTF8StringEncoding], *bytes = files[name];
        for (NSData *part in @[key, bytes]) {
            uint64_t length = CFSwapInt64HostToBig(part.length);
            CC_SHA256_Update(&context, &length, sizeof(length));
            CC_SHA256_Update(&context, part.bytes, (CC_LONG)part.length);
        }
    }
    unsigned char result[CC_SHA256_DIGEST_LENGTH]; CC_SHA256_Final(result, &context);
    return [NSData dataWithBytes:result length:sizeof(result)];
}
@interface APPluginRecord ()
@property (nonatomic) struct stat directoryStat;
@property (nonatomic) struct stat rootStat;
@property (nonatomic, copy) NSDictionary<NSString *, NSValue *> *fileStats;
@property (nonatomic, copy) NSData *fingerprint;
- (instancetype)initWithPlugin:(APPreparedPlugin *)plugin authorization:(NSDictionary *)authorization root:(struct stat)root directory:(struct stat)directory files:(NSDictionary *)files stats:(NSDictionary *)stats;
@end
@implementation APPluginRecord
- (instancetype)initWithPlugin:(APPreparedPlugin *)plugin authorization:(NSDictionary *)authorization root:(struct stat)root directory:(struct stat)directory files:(NSDictionary *)files stats:(NSDictionary *)stats {
    if ((self = [super init])) {
        _identifier = plugin.identifier; _displayName = plugin.displayName; _manifest = [plugin ap_manifest];
        _reviewDigest = plugin.reviewDigest; _requestedCapabilities = plugin.requestedCapabilities;
        _enabled = [authorization[@"enabled"] boolValue]; _authorizationRevision = [authorization[@"revision"] copy];
        _rootStat = root; _directoryStat = directory; _fileStats = stats.copy; _fingerprint = Fingerprint(files);
    }
    return self;
}
@end
@interface APPluginListing ()
- (instancetype)initWithRecords:(NSArray *)records warnings:(NSArray *)warnings;
@end
@implementation APPluginListing
- (instancetype)initWithRecords:(NSArray *)records warnings:(NSArray *)warnings {
    if ((self = [super init])) { _records = records.copy; _warnings = warnings.copy; }
    return self;
}
@end
static APPluginRecord *ReadRecord(int parent, NSString *name, NSString *identifier, struct stat root, APPreparedPlugin **prepared, NSError **error) {
    int fd = openat(parent, name.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) { Reject(error, APPluginStoreInvalid); return nil; }
    NSDictionary *stats = nil; struct stat directory;
    NSDictionary *files = ReadFiles(fd, YES, &stats, &directory);
    BOOL valid = files && Named(parent, name, directory, YES);
    close(fd);
    APPreparedPlugin *plugin = valid ? Prepared(files, error) : nil;
    NSDictionary *authorization = plugin ? ParseAuthorization(files[@"authorization.json"], plugin) : nil;
    if (!authorization || ![plugin.identifier isEqual:identifier]) { Reject(error, APPluginStoreChanged); return nil; }
    if (prepared) *prepared = plugin;
    return [[APPluginRecord alloc] initWithPlugin:plugin authorization:authorization root:root directory:directory files:files stats:stats];
}
static BOOL EqualRecord(APPluginRecord *a, APPluginRecord *b, BOOL renamed) {
    if (a.class != APPluginRecord.class || b.class != APPluginRecord.class || ![a.identifier isEqual:b.identifier] ||
        !Identity(a.rootStat, b.rootStat) || !(renamed ? Identity(a.directoryStat, b.directoryStat) : Snapshot(a.directoryStat, b.directoryStat)) ||
        ![a.fingerprint isEqual:b.fingerprint] || a.fileStats.count != b.fileStats.count) return NO;
    for (NSString *name in a.fileStats) {
        if (!b.fileStats[name]) return NO;
        struct stat before, now;
        [a.fileStats[name] getValue:&before size:sizeof(before)]; [b.fileStats[name] getValue:&now size:sizeof(now)];
        if (!Snapshot(before, now)) return NO;
    }
    return YES;
}
// 清理只针对本次固定的已知普通文件和空目录；不递归、不删除未知条目、不扫描旧事务。
static BOOL Clean(int parent, NSString *name, struct stat expected, NSDictionary *stats) {
    if (!Named(parent, name, expected, NO)) return NO;
    int fd = openat(parent, name.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return NO;
    struct stat opened;
    NSArray *names = Names(fd, 4);
    BOOL valid = fstat(fd, &opened) == 0 && Identity(opened, expected) && names &&
        [names isEqual:[stats.allKeys sortedArrayUsingSelector:@selector(compare:)]];
    for (NSString *file in valid ? names : @[]) {
        struct stat st; [stats[file] getValue:&st size:sizeof(st)];
        if (!S_ISREG(st.st_mode) || st.st_nlink != 1 || !Named(fd, file, st, YES)) { valid = NO; break; }
    }
    for (NSString *file in valid ? names : @[]) {
        struct stat st; [stats[file] getValue:&st size:sizeof(st)];
        if (!Named(fd, file, st, YES) || unlinkat(fd, file.fileSystemRepresentation, 0)) { valid = NO; break; }
    }
    close(fd);
    return valid && Named(parent, name, expected, NO) && unlinkat(parent, name.fileSystemRepresentation, AT_REMOVEDIR) == 0;
}
static BOOL WriteFile(int parent, NSString *name, NSData *bytes, NSMutableDictionary *stats) {
    int fd = openat(parent, name.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return NO;
    BOOL valid = YES; NSUInteger used = 0;
    while (used < bytes.length) {
        ssize_t count = write(fd, (const uint8_t *)bytes.bytes + used, bytes.length - used);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { valid = NO; break; }
        used += (NSUInteger)count;
    }
    if (valid) valid = fsync(fd) == 0;
    struct stat st;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_nlink == 1) stats[name] = [NSValue valueWithBytes:&st objCType:@encode(struct stat)];
    else valid = NO;
    close(fd);
    return valid;
}

@implementation APPluginStore {
    NSURL *_originalRoot;
    NSString *_canonicalRoot;
    int _baseFD, _pluginsFD;
    struct stat _baseStat, _pluginsStat;
}
- (instancetype)initWithDataRootURL:(NSURL *)root createIfMissing:(BOOL)create error:(NSError **)error {
    if (error) *error = nil;
    if (!(self = [super init])) return nil;
    _baseFD = _pluginsFD = -1; _originalRoot = root.copy;
    NSString *canonical = nil;
    _baseFD = OpenRoot(root, YES, &canonical, &_baseStat); _canonicalRoot = canonical;
    if (_baseFD < 0) { Reject(error, APPluginStoreInvalid); return nil; }
    if (create) {
        int created = mkdirat(_baseFD, "Plugins", 0700);
        if (created && errno != EEXIST) { Reject(error, APPluginStoreInvalid); return nil; }
        if (!created && fsync(_baseFD)) { Reject(error, APPluginStoreUncertain); return nil; }
    }
    _pluginsFD = openat(_baseFD, "Plugins", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (_pluginsFD < 0 && !create && errno == ENOENT) {
        if (![self ap_checkRoot:error]) return nil;
        return self;
    }
    if (_pluginsFD < 0 || fstat(_pluginsFD, &_pluginsStat) || !Directory(_pluginsStat, YES) || ![self ap_checkRoot:error]) {
        Reject(error, APPluginStoreInvalid); return nil;
    }
    return self;
}
- (void)dealloc { if (_pluginsFD >= 0) close(_pluginsFD); if (_baseFD >= 0) close(_baseFD); }
- (BOOL)ap_checkRoot:(NSError **)error {
    BOOL valid = RootNamed(_originalRoot, _canonicalRoot, _baseFD, _baseStat, YES);
    if (_pluginsFD >= 0) {
        struct stat st;
        valid = valid && fstat(_pluginsFD, &st) == 0 && Identity(st, _pluginsStat) && Directory(st, YES) && Named(_baseFD, @"Plugins", st, NO);
    } else {
        struct stat st;
        valid = valid && fstatat(_baseFD, "Plugins", &st, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT;
    }
    return valid || Reject(error, APPluginStoreChanged);
}
- (BOOL)ap_begin:(NSError **)error {
    if (error) *error = nil;
    if (![self ap_checkRoot:error]) return NO;
    if (_pluginsFD >= 0 && flock(_pluginsFD, LOCK_EX | LOCK_NB)) return Reject(error, APPluginStoreBusy);
    if (![self ap_checkRoot:error]) { [self ap_end]; return NO; }
    return YES;
}
- (void)ap_end { if (_pluginsFD >= 0) flock(_pluginsFD, LOCK_UN); }
- (APPluginRecord *)ap_lookup:(NSString *)identifier prepared:(APPreparedPlugin **)prepared error:(NSError **)error {
    if (!APPluginIdentifier(identifier)) { Reject(error, APPluginStoreInvalid); return nil; }
    if (_pluginsFD < 0) return nil;
    NSArray *names = Names(_pluginsFD, StoreEntryLimit);
    if (!names) { Reject(error, APPluginStoreLimit); return nil; }
    for (NSString *name in names) {
        if ([name.lowercaseString isEqual:identifier.lowercaseString] && ![name isEqual:identifier]) { Reject(error, APPluginStoreConflict); return nil; }
    }
    if (![names containsObject:identifier]) {
        struct stat st;
        if (fstatat(_pluginsFD, identifier.fileSystemRepresentation, &st, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT) Reject(error, APPluginStoreConflict);
        return nil;
    }
    return ReadRecord(_pluginsFD, identifier, identifier, _pluginsStat, prepared, error);
}
- (APPluginRecord *)ap_match:(APPluginRecord *)record prepared:(APPreparedPlugin **)prepared error:(NSError **)error {
    if (record.class != APPluginRecord.class || !Identity(record.rootStat, _pluginsStat)) { Reject(error, APPluginStoreChanged); return nil; }
    APPluginRecord *now = [self ap_lookup:record.identifier prepared:prepared error:error];
    if (!EqualRecord(record, now, NO)) { Reject(error, APPluginStoreChanged); return nil; }
    return now;
}
- (APPluginListing *)readListing:(NSError **)error {
    @synchronized (self) {
        if (![self ap_begin:error]) return nil;
        @try {
            if (_pluginsFD < 0) return [[APPluginListing alloc] initWithRecords:@[] warnings:@[]];
            NSArray *names = Names(_pluginsFD, StoreEntryLimit);
            if (!names) { Reject(error, APPluginStoreLimit); return nil; }
            NSCountedSet *folded = [NSCountedSet new];
            for (NSString *name in names) [folded addObject:name.lowercaseString];
            NSMutableArray *records = [NSMutableArray new], *warnings = [NSMutableArray new];
            for (NSString *name in names) {
                @autoreleasepool {
                    APPluginRecord *record = APPluginIdentifier(name) && [folded countForObject:name.lowercaseString] == 1 && records.count < StorePluginLimit ?
                        ReadRecord(_pluginsFD, name, name, _pluginsStat, NULL, NULL) : nil;
                    if (record) [records addObject:record];
                    else [warnings addObject:[NSString stringWithFormat:@"已保留未载入的插件条目：%@", name]];
                }
            }
            if (![self ap_checkRoot:error]) return nil;
            return [[APPluginListing alloc] initWithRecords:records warnings:warnings];
        } @finally { [self ap_end]; }
    }
}
- (APPluginRecord *)snapshotForIdentifier:(NSString *)identifier error:(NSError **)error {
    @synchronized (self) {
        if (![self ap_begin:error]) return nil;
        @try {
            APPluginRecord *record = [self ap_lookup:identifier prepared:NULL error:error];
            return [self ap_checkRoot:error] ? record : nil;
        } @finally { [self ap_end]; }
    }
}
- (BOOL)validateRecord:(APPluginRecord *)record error:(NSError **)error {
    @synchronized (self) {
        if (![self ap_begin:error]) return NO;
        @try { return [self ap_match:record prepared:NULL error:error] && [self ap_checkRoot:error]; }
        @finally { [self ap_end]; }
    }
}
- (APPreparedPlugin *)preparedPluginForRecord:(APPluginRecord *)record error:(NSError **)error {
    @synchronized (self) {
        if (![self ap_begin:error]) return nil;
        @try {
            APPreparedPlugin *plugin = nil;
            APPluginRecord *current = [self ap_match:record prepared:&plugin error:error];
            return current && [self ap_checkRoot:error] ? plugin : nil;
        } @finally { [self ap_end]; }
    }
}
- (APPreparedPlugin *)authorizedPluginForRecord:(APPluginRecord *)record error:(NSError **)error {
    @synchronized (self) {
        if (![self ap_begin:error]) return nil;
        @try {
            APPreparedPlugin *plugin = nil;
            APPluginRecord *current = [self ap_match:record prepared:&plugin error:error];
            if (!current || ![self ap_checkRoot:error]) return nil;
            if (!current.isEnabled) { APPluginReject(error, APPluginAuthorizationRequired); return nil; }
            return plugin;
        } @finally { [self ap_end]; }
    }
}
- (NSDictionary<NSString *, NSData *> *)panelFilesForRecord:(APPluginRecord *)record error:(NSError **)error {
    APPreparedPlugin *plugin = [self authorizedPluginForRecord:record error:error];
    return plugin ? plugin.ap_panelFiles.copy : nil;
}
- (BOOL)ap_publish:(APPreparedPlugin *)plugin enabled:(BOOL)enabled replacing:(APPluginRecord *)record error:(NSError **)error {
    NSString *stage = nil; struct stat staged = {0};
    NSMutableDictionary *written = [NSMutableDictionary new]; BOOL cleanNew = NO;
    @try {
        if (_pluginsFD < 0 || plugin.class != APPreparedPlugin.class) return Reject(error, APPluginStoreInvalid);
        if (record && (![record.identifier isEqual:plugin.identifier] || ![self ap_match:record prepared:NULL error:error])) return Reject(error, APPluginStoreChanged);
        if (!record) {
            NSError *failure = nil;
            APPluginRecord *existing = [self ap_lookup:plugin.identifier prepared:NULL error:&failure];
            if (existing || failure) return Reject(error, APPluginStoreConflict);
            NSArray *names = Names(_pluginsFD, StoreEntryLimit);
            if (!names || names.count >= StorePluginLimit) return Reject(error, APPluginStoreLimit);
        }
        NSDictionary *authorization = Authorization(plugin, enabled);
        NSData *auth = [NSJSONSerialization dataWithJSONObject:authorization options:NSJSONWritingSortedKeys error:NULL];
        NSMutableDictionary *files = [@{@"manifest.json": [[plugin ap_manifestJSON] dataUsingEncoding:NSUTF8StringEncoding],
            @"backend.js": [[plugin ap_entrySource] dataUsingEncoding:NSUTF8StringEncoding], @"authorization.json": auth} mutableCopy];
        if ([plugin ap_panelArchive]) files[@"panel.zip"] = [plugin ap_panelArchive];
        stage = [@".txn-" stringByAppendingString:NSUUID.UUID.UUIDString];
        if (mkdirat(_pluginsFD, stage.fileSystemRepresentation, 0700)) return Reject(error, APPluginStoreWriteFailed);
        int fd = openat(_pluginsFD, stage.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0 || fstat(fd, &staged)) { if (fd >= 0) close(fd); return Reject(error, APPluginStoreWriteFailed); }
        cleanNew = YES; BOOL valid = YES;
        for (NSString *name in [files.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            if (!WriteFile(fd, name, files[name], written)) { valid = NO; break; }
        }
        if (valid) valid = fsync(fd) == 0;
        close(fd);
        if (!valid) return Reject(error, APPluginStoreWriteFailed);
        APPreparedPlugin *readyPlugin = nil;
        APPluginRecord *ready = ReadRecord(_pluginsFD, stage, plugin.identifier, _pluginsStat, &readyPlugin, error);
        if (!ready || ![ready.fingerprint isEqual:Fingerprint(files)] || ![readyPlugin.reviewDigest isEqual:plugin.reviewDigest] ||
            ![self ap_checkRoot:error] || !Named(_pluginsFD, stage, staged, NO)) return Reject(error, APPluginStoreChanged);
        if (record && ![self ap_match:record prepared:NULL error:error]) return NO;
        // 新增也再次检查别名；并发同 UID 修改不是本层能提供的安全隔离。
        if (!record) {
            NSError *failure = nil;
            APPluginRecord *existing = [self ap_lookup:plugin.identifier prepared:NULL error:&failure];
            if (existing || failure) return Reject(error, APPluginStoreConflict);
        }
        if (renameatx_np(_pluginsFD, stage.fileSystemRepresentation, _pluginsFD, plugin.identifier.fileSystemRepresentation, record ? RENAME_SWAP : RENAME_EXCL))
            return Reject(error, record ? APPluginStoreChanged : APPluginStoreConflict);
        cleanNew = NO;
        if (record) {
            APPluginRecord *displaced = ReadRecord(_pluginsFD, stage, record.identifier, _pluginsStat, NULL, NULL);
            if (!EqualRecord(record, displaced, YES)) {
                struct stat unknown;
                BOOL undo = fstatat(_pluginsFD, stage.fileSystemRepresentation, &unknown, AT_SYMLINK_NOFOLLOW) == 0 &&
                    Named(_pluginsFD, plugin.identifier, staged, NO) && [self ap_checkRoot:NULL];
                if (undo && Named(_pluginsFD, stage, unknown, NO) &&
                    renameatx_np(_pluginsFD, stage.fileSystemRepresentation, _pluginsFD, plugin.identifier.fileSystemRepresentation, RENAME_SWAP) == 0) {
                    cleanNew = YES; return Reject(error, APPluginStoreChanged);
                }
                return Reject(error, APPluginStoreUncertain);
            }
            if (!Clean(_pluginsFD, stage, displaced.directoryStat, displaced.fileStats)) return Reject(error, APPluginStoreUncertain);
        }
        if (fsync(_pluginsFD) || ![self ap_checkRoot:error]) return Reject(error, APPluginStoreUncertain);
        APPluginRecord *published = [self ap_lookup:plugin.identifier prepared:NULL error:NULL];
        if (!EqualRecord(ready, published, YES)) return Reject(error, APPluginStoreUncertain);
        return YES;
    } @finally { if (cleanNew) Clean(_pluginsFD, stage, staged, written); }
}
- (BOOL)installPreparedPlugin:(APPreparedPlugin *)plugin replacing:(APPluginRecord *)record error:(NSError **)error {
    @synchronized (self) {
        if (![self ap_begin:error]) return NO;
        @try { return [self ap_publish:plugin enabled:NO replacing:record error:error]; }
        @finally { [self ap_end]; }
    }
}
- (BOOL)authorizeRecord:(APPluginRecord *)record reviewedDigest:(NSString *)digest capabilities:(NSArray<NSString *> *)capabilities error:(NSError **)error {
    @synchronized (self) {
        if (![self ap_begin:error]) return NO;
        @try {
            APPreparedPlugin *plugin = nil;
            if (![self ap_match:record prepared:&plugin error:error]) return NO;
            if (![digest isKindOfClass:NSString.class] || ![digest isEqual:plugin.reviewDigest] || ![capabilities isKindOfClass:NSArray.class] ||
                ![capabilities isEqual:plugin.requestedCapabilities]) return APPluginReject(error, APPluginAuthorizationRequired);
            return [self ap_publish:plugin enabled:YES replacing:record error:error];
        } @finally { [self ap_end]; }
    }
}
- (BOOL)disableRecord:(APPluginRecord *)record error:(NSError **)error {
    @synchronized (self) {
        if (![self ap_begin:error]) return NO;
        @try {
            APPreparedPlugin *plugin = nil;
            if (![self ap_match:record prepared:&plugin error:error]) return NO;
            return [self ap_publish:plugin enabled:NO replacing:record error:error];
        } @finally { [self ap_end]; }
    }
}
- (BOOL)removeRecord:(APPluginRecord *)record error:(NSError **)error {
    @synchronized (self) {
        if (![self ap_begin:error]) return NO;
        @try {
            if (![self ap_match:record prepared:NULL error:error] || ![self ap_checkRoot:error]) return NO;
            NSString *stage = [@".txn-" stringByAppendingString:NSUUID.UUID.UUIDString];
            if (renameatx_np(_pluginsFD, record.identifier.fileSystemRepresentation, _pluginsFD, stage.fileSystemRepresentation, RENAME_EXCL)) return Reject(error, APPluginStoreChanged);
            APPluginRecord *removed = ReadRecord(_pluginsFD, stage, record.identifier, _pluginsStat, NULL, NULL);
            if (!EqualRecord(record, removed, YES)) {
                struct stat unknown;
                BOOL undo = fstatat(_pluginsFD, stage.fileSystemRepresentation, &unknown, AT_SYMLINK_NOFOLLOW) == 0 && [self ap_checkRoot:NULL];
                if (undo && Named(_pluginsFD, stage, unknown, NO) &&
                    renameatx_np(_pluginsFD, stage.fileSystemRepresentation, _pluginsFD, record.identifier.fileSystemRepresentation, RENAME_EXCL) == 0) return Reject(error, APPluginStoreChanged);
                return Reject(error, APPluginStoreUncertain);
            }
            if (!Clean(_pluginsFD, stage, removed.directoryStat, removed.fileStats) || fsync(_pluginsFD) || ![self ap_checkRoot:error]) return Reject(error, APPluginStoreUncertain);
            struct stat st;
            if (fstatat(_pluginsFD, record.identifier.fileSystemRepresentation, &st, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT) return Reject(error, APPluginStoreUncertain);
            return YES;
        } @finally { [self ap_end]; }
    }
}
@end
