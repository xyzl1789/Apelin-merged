// SPDX-License-Identifier: MIT
#import "LPPetPackStore.h"
#import "LPPetPackInternal.h"
#import "LPOfficialPetPackInternal.h"
#import "LPOfficialPetPackStore.h"
#import <CommonCrypto/CommonDigest.h>
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <stdio.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

enum { LPStoreEntryLimit = 128, LPStorePackLimit = 64 };
static BOOL SafeID(NSString *value) {
    return LPPackSafeComponent(value) && ![value hasPrefix:@"_"] && ![value hasPrefix:@"-"] &&
        ![value.lowercaseString hasPrefix:@"builtin."];
}
static BOOL SameIdentity(struct stat a, struct stat b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode &&
        a.st_uid == b.st_uid && a.st_gid == b.st_gid;
}
static BOOL SameSnapshot(struct stat a, struct stat b) {
    return SameIdentity(a, b) && a.st_size == b.st_size && a.st_nlink == b.st_nlink &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec;
}
static BOOL OwnedDirectory(struct stat value) {
    return S_ISDIR(value.st_mode) && value.st_uid == getuid() && !(value.st_mode & 0022);
}
static BOOL NamedIdentity(int parent, NSString *name, struct stat expected) {
    struct stat current;
    return fstatat(parent, name.fileSystemRepresentation, &current, AT_SYMLINK_NOFOLLOW) == 0 && SameIdentity(current, expected);
}
static NSString *Canonical(NSURL *url) {
    NSString *path = url.isFileURL ? url.path : nil;
    if (!path.isAbsolutePath || [path rangeOfString:@"\0"].location != NSNotFound) return nil;
    char *resolved = realpath(path.fileSystemRepresentation, NULL);
    if (!resolved) return nil;
    NSString *canonical = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:resolved length:strlen(resolved)];
    free(resolved);
    return canonical;
}
static int OpenBase(NSURL *url, NSString **canonical, struct stat *snapshot) {
    NSString *path = Canonical(url);
    struct stat named, opened;
    if (!path || lstat(url.path.fileSystemRepresentation, &named) || !OwnedDirectory(named)) return -1;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return -1;
    if (fstat(fd, &opened) || !SameIdentity(named, opened) || !OwnedDirectory(opened)) { close(fd); return -1; }
    *canonical = path; *snapshot = opened;
    return fd;
}
static BOOL BaseStillNamed(NSURL *original, NSString *canonical, int fd, struct stat expected) {
    struct stat opened, named;
    return fstat(fd, &opened) == 0 && SameIdentity(opened, expected) && OwnedDirectory(opened) &&
        lstat(original.path.fileSystemRepresentation, &named) == 0 && SameIdentity(opened, named) &&
        lstat(canonical.fileSystemRepresentation, &named) == 0 && SameIdentity(opened, named);
}
static NSArray<NSString *> *Names(int fd, NSUInteger limit) {
    int scan = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (scan < 0) return nil;
    DIR *directory = fdopendir(scan);
    if (!directory) { close(scan); return nil; }
    NSMutableArray *result = [NSMutableArray new];
    BOOL valid = YES;
    errno = 0;
    struct dirent *entry;
    while ((entry = readdir(directory))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        NSString *name = [[NSString alloc] initWithUTF8String:entry->d_name];
        if (!name || result.count >= limit) { valid = NO; break; }
        [result addObject:name]; errno = 0;
    }
    if (errno) valid = NO;
    closedir(directory);
    return valid ? [result sortedArrayUsingSelector:@selector(compare:)] : nil;
}
static NSData *Fingerprint(LPPreparedPetPack *pack) {
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    for (NSString *name in [pack.files.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSData *bytes = pack.files[name];
        const char *key = name.UTF8String;
        uint64_t length = bytes.length;
        CC_SHA256_Update(&context, key, (CC_LONG)strlen(key) + 1);
        CC_SHA256_Update(&context, &length, sizeof(length));
        CC_SHA256_Update(&context, bytes.bytes, (CC_LONG)bytes.length);
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

@interface LPPetPackRecord ()
@property (nonatomic, readwrite, copy) NSString *identifier;
@property (nonatomic, readwrite, copy) NSDictionary *manifest;
@property (nonatomic, readwrite) NSUInteger totalBytes;
@property (nonatomic, readwrite) BOOL officialOverride;
@property (nonatomic) struct stat directoryStat;
@property (nonatomic) struct stat rootStat;
@property (nonatomic, copy) NSDictionary<NSString *, NSValue *> *fileStats;
@property (nonatomic, copy) NSData *fingerprint;
- (instancetype)initWithPack:(LPPreparedPetPack *)pack directory:(struct stat)directory root:(struct stat)root files:(NSDictionary *)files;
@end
@implementation LPPetPackRecord
- (instancetype)initWithPack:(LPPreparedPetPack *)pack directory:(struct stat)directory root:(struct stat)root files:(NSDictionary *)files {
    if ((self = [super init])) {
        _identifier = pack.identifier; _manifest = pack.manifest; _totalBytes = pack.totalBytes;
        _officialOverride = pack.officialOverride;
        _directoryStat = directory; _rootStat = root; _fileStats = files.copy; _fingerprint = Fingerprint(pack);
    }
    return self;
}
- (NSString *)displayName {
    NSDictionary *names = _manifest[@"localizedNames"];
    return names[@"zh-Hans"] ?: names[@"zh-CN"] ?: names[@"zh"] ?: _manifest[@"name"];
}
@end
@interface LPPetPackListing ()
- (instancetype)initWithRecords:(NSArray *)records warnings:(NSArray *)warnings;
@end
@implementation LPPetPackListing
- (instancetype)initWithRecords:(NSArray *)records warnings:(NSArray *)warnings {
    if ((self = [super init])) { _records = records.copy; _warnings = warnings.copy; }
    return self;
}
@end

static LPPetPackRecord *ReadRecord(int parent, NSString *name, NSString *identifier, struct stat root,
                                   LPPreparedPetPack **prepared, NSError **error) {
    int fd = openat(parent, name.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) { LPPackReject(error, LPPetPackInvalidStore); return nil; }
    struct stat before, after;
    NSDictionary<NSString *, NSValue *> *snapshots = nil;
    BOOL valid = fstat(fd, &before) == 0 && OwnedDirectory(before) && NamedIdentity(parent, name, before);
    LPPreparedPetPack *pack = valid ? (LPIsOfficialPetIdentifier(identifier) ?
        LPPackPrepareOfficialDirectoryFD(fd, &snapshots, error) : LPPackPrepareDirectoryFD(fd, &snapshots, error)) : nil;
    valid = pack && fstat(fd, &after) == 0 && SameSnapshot(before, after) && NamedIdentity(parent, name, after) &&
        [pack.identifier isEqualToString:identifier];
    if (valid) {
        for (NSValue *value in snapshots.allValues) {
            struct stat file;
            [value getValue:&file size:sizeof(file)];
            if (file.st_uid != getuid() || file.st_mode & 0022) { valid = NO; break; }
        }
    }
    close(fd);
    if (!valid) { if (!error || !*error) LPPackReject(error, LPPetPackChangedTarget); return nil; }
    if (prepared) *prepared = pack;
    return [[LPPetPackRecord alloc] initWithPack:pack directory:after root:root files:snapshots];
}
static BOOL EqualRecord(LPPetPackRecord *a, LPPetPackRecord *b, BOOL renamed) {
    if (!a || !b || a.class != LPPetPackRecord.class || b.class != LPPetPackRecord.class ||
        a.officialOverride != b.officialOverride || ![a.identifier isEqualToString:b.identifier] || !SameIdentity(a.rootStat, b.rootStat) ||
        !(renamed ? SameIdentity(a.directoryStat, b.directoryStat) : SameSnapshot(a.directoryStat, b.directoryStat)) ||
        ![a.fingerprint isEqualToData:b.fingerprint] || a.fileStats.count != b.fileStats.count) return NO;
    for (NSString *name in a.fileStats) {
        NSValue *right = b.fileStats[name];
        if (!right) return NO;
        struct stat leftStat, rightStat;
        [a.fileStats[name] getValue:&leftStat size:sizeof(leftStat)];
        [right getValue:&rightStat size:sizeof(rightStat)];
        if (!SameSnapshot(leftStat, rightStat)) return NO;
    }
    return YES;
}
// 不递归、不跟随链接、不扫掉历史暂存。未知条目、身份变化或清理失败均保留现场。
static BOOL CleanKnownDirectory(int parent, NSString *name, struct stat expected, NSDictionary<NSString *, NSValue *> *files) {
    if (!NamedIdentity(parent, name, expected)) return NO;
    int fd = openat(parent, name.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return NO;
    struct stat opened;
    NSArray *names = Names(fd, LPPackFileLimit);
    BOOL valid = fstat(fd, &opened) == 0 && SameIdentity(opened, expected) && names &&
        [names isEqualToArray:[files.allKeys sortedArrayUsingSelector:@selector(compare:)]];
    for (NSString *file in valid ? names : @[]) {
        struct stat before, now;
        [files[file] getValue:&before size:sizeof(before)];
        if (fstatat(fd, file.fileSystemRepresentation, &now, AT_SYMLINK_NOFOLLOW) ||
            !S_ISREG(now.st_mode) || now.st_nlink != 1 || !SameSnapshot(before, now)) { valid = NO; break; }
    }
    for (NSString *file in valid ? names : @[]) {
        struct stat before, now;
        [files[file] getValue:&before size:sizeof(before)];
        if (fstatat(fd, file.fileSystemRepresentation, &now, AT_SYMLINK_NOFOLLOW) ||
            !SameSnapshot(before, now) || unlinkat(fd, file.fileSystemRepresentation, 0)) { valid = NO; break; }
    }
    close(fd);
    return valid && NamedIdentity(parent, name, expected) && unlinkat(parent, name.fileSystemRepresentation, AT_REMOVEDIR) == 0;
}
static BOOL WriteFile(int parent, NSString *name, NSData *bytes, NSMutableDictionary *written) {
    int fd = openat(parent, name.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return NO;
    NSUInteger used = 0;
    BOOL valid = YES;
    while (used < bytes.length) {
        ssize_t count = write(fd, (const uint8_t *)bytes.bytes + used, bytes.length - used);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { valid = NO; break; }
        used += (NSUInteger)count;
    }
    if (valid) valid = fsync(fd) == 0;
    struct stat value;
    if (fstat(fd, &value) == 0 && S_ISREG(value.st_mode) && value.st_nlink == 1) {
        written[name] = [NSValue valueWithBytes:&value objCType:@encode(struct stat)];
    } else { valid = NO; }
    close(fd);
    return valid;
}

@interface LPTemporaryPetPackExport ()
- (instancetype)initWithPack:(LPPreparedPetPack *)pack temporaryRoot:(NSURL *)root error:(NSError **)error;
@end
@implementation LPTemporaryPetPackExport {
    int _baseFD;
    NSString *_directoryName;
    struct stat _directoryStat;
    NSDictionary *_written;
    BOOL _finished;
}
- (instancetype)initWithPack:(LPPreparedPetPack *)pack temporaryRoot:(NSURL *)root error:(NSError **)error {
    if (!(self = [super init])) return nil;
    _baseFD = -1;
    NSData *zip = LPCopyPetPackZIP(pack, error);
    if (!zip) return nil;
    NSString *canonical = nil;
    struct stat base;
    _baseFD = OpenBase(root, &canonical, &base);
    if (_baseFD < 0) { LPPackReject(error, LPPetPackInvalidStore); return nil; }
    _directoryName = [@"apelin-pet-export-" stringByAppendingString:NSUUID.UUID.UUIDString];
    if (mkdirat(_baseFD, _directoryName.fileSystemRepresentation, 0700)) { LPPackReject(error, LPPetPackStorageFailure); return nil; }
    int fd = openat(_baseFD, _directoryName.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0 || fstat(fd, &_directoryStat)) { if (fd >= 0) close(fd); LPPackReject(error, LPPetPackStorageFailure); return nil; }
    NSString *filename = [pack.identifier stringByAppendingString:@".zip"];
    NSMutableDictionary *written = [NSMutableDictionary new];
    BOOL valid = WriteFile(fd, filename, zip, written) && fsync(fd) == 0 &&
        BaseStillNamed(root, canonical, _baseFD, base) && NamedIdentity(_baseFD, _directoryName, _directoryStat);
    _written = written.copy;
    close(fd);
    if (!valid) { [self finish]; LPPackReject(error, LPPetPackStorageFailure); return nil; }
    _fileURL = [NSURL fileURLWithPath:[[canonical stringByAppendingPathComponent:_directoryName] stringByAppendingPathComponent:filename]];
    return self;
}
- (BOOL)finish {
    @synchronized (self) {
        if (_finished) return YES;
        if (_baseFD < 0 || !_directoryName || !_written) return NO;
        if (!CleanKnownDirectory(_baseFD, _directoryName, _directoryStat, _written)) return NO;
        _finished = YES;
        return YES;
    }
}
- (void)dealloc { [self finish]; if (_baseFD >= 0) close(_baseFD); }
@end

@implementation LPPetPackStore {
    NSURL *_originalRoot;
    NSString *_canonicalRoot, *_namespaceName;
    BOOL _officialOverrides;
    int _baseFD, _petsFD;
    struct stat _baseStat, _petsStat;
}
- (instancetype)initWithDataRootURL:(NSURL *)dataRoot createIfMissing:(BOOL)create error:(NSError **)error {
    return [self initWithDataRootURL:dataRoot createIfMissing:create officialOverrides:NO error:error];
}
- (instancetype)initWithDataRootURL:(NSURL *)dataRoot createIfMissing:(BOOL)create officialOverrides:(BOOL)official error:(NSError **)error {
    if (error) *error = nil;
    if (!(self = [super init])) return nil;
    _baseFD = _petsFD = -1;
    _officialOverrides = official;
    _namespaceName = official ? @"OfficialPets" : @"Pets";
    _originalRoot = dataRoot.copy;
    NSString *canonical = nil;
    _baseFD = OpenBase(dataRoot, &canonical, &_baseStat);
    _canonicalRoot = canonical;
    if (_baseFD < 0) { LPPackReject(error, LPPetPackInvalidStore); return nil; }
    BOOL created = create && mkdirat(_baseFD, _namespaceName.fileSystemRepresentation, 0700) == 0;
    if (create && !created && errno != EEXIST) { LPPackReject(error, LPPetPackInvalidStore); return nil; }
    // 新官方目录发布前同步父目录；失败保留空目录，不删除其他实例可能已经使用的条目。
    if (created && official && fsync(_baseFD)) { LPPackReject(error, LPPetPackStorageFailure); return nil; }
    _petsFD = openat(_baseFD, _namespaceName.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (_petsFD < 0 && !create && errno == ENOENT) {
        if (![self checkRoot:error]) return nil;
        return self;
    }
    if (_petsFD < 0 || fstat(_petsFD, &_petsStat) || !OwnedDirectory(_petsStat) || ![self checkRoot:error]) {
        LPPackReject(error, LPPetPackInvalidStore); return nil;
    }
    return self;
}
- (BOOL)acceptsIdentifier:(NSString *)identifier {
    return _officialOverrides ? LPIsOfficialPetIdentifier(identifier) : SafeID(identifier);
}
- (void)dealloc { if (_petsFD >= 0) close(_petsFD); if (_baseFD >= 0) close(_baseFD); }
- (BOOL)checkRoot:(NSError **)error {
    BOOL valid = BaseStillNamed(_originalRoot, _canonicalRoot, _baseFD, _baseStat);
    if (_petsFD >= 0) {
        struct stat opened;
        valid = valid && fstat(_petsFD, &opened) == 0 && SameIdentity(opened, _petsStat) && OwnedDirectory(opened) &&
            NamedIdentity(_baseFD, _namespaceName, opened);
    } else {
        struct stat named;
        valid = valid && fstatat(_baseFD, _namespaceName.fileSystemRepresentation, &named, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT;
    }
    return valid || LPPackReject(error, LPPetPackChangedTarget);
}
- (BOOL)begin:(NSError **)error {
    if (error) *error = nil;
    if (![self checkRoot:error]) return NO;
    if (_petsFD >= 0 && flock(_petsFD, LOCK_EX | LOCK_NB)) return LPPackReject(error, LPPetPackStoreBusy);
    return YES;
}
- (void)end { if (_petsFD >= 0) flock(_petsFD, LOCK_UN); }
- (LPPetPackRecord *)lookup:(NSString *)identifier error:(NSError **)error {
    if (![self acceptsIdentifier:identifier]) { LPPackReject(error, LPPetPackInvalidManifest); return nil; }
    if (_petsFD < 0) return nil;
    NSArray *names = Names(_petsFD, LPStoreEntryLimit);
    if (!names) { LPPackReject(error, LPPetPackLimitExceeded); return nil; }
    for (NSString *name in names) {
        if ([name.lowercaseString isEqualToString:identifier.lowercaseString] && ![name isEqualToString:identifier]) {
            LPPackReject(error, LPPetPackConflict); return nil;
        }
    }
    if (![names containsObject:identifier]) {
        struct stat named;
        if (fstatat(_petsFD, identifier.fileSystemRepresentation, &named, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT) {
            LPPackReject(error, LPPetPackConflict);
        }
        return nil;
    }
    return ReadRecord(_petsFD, identifier, identifier, _petsStat, NULL, error);
}
- (LPPetPackListing *)readListing:(NSError **)error {
    @synchronized (self) {
        if (![self begin:error]) return nil;
        @try {
            if (_petsFD < 0) return [[LPPetPackListing alloc] initWithRecords:@[] warnings:@[]];
            NSArray *names = Names(_petsFD, LPStoreEntryLimit);
            if (!names) { LPPackReject(error, LPPetPackLimitExceeded); return nil; }
            NSMutableArray *records = [NSMutableArray new], *warnings = [NSMutableArray new];
            NSCountedSet *folded = [NSCountedSet new];
            for (NSString *name in names) [folded addObject:name.lowercaseString];
            for (NSString *name in names) {
                @autoreleasepool {
                    NSError *failure = nil;
                    LPPetPackRecord *record = [self acceptsIdentifier:name] && [folded countForObject:name.lowercaseString] == 1 && records.count < LPStorePackLimit ?
                        ReadRecord(_petsFD, name, name, _petsStat, NULL, &failure) : nil;
                    if (record) [records addObject:record];
                    else [warnings addObject:[NSString stringWithFormat:@"已保留未载入的条目：%@", name]];
                }
            }
            if (![self checkRoot:error]) return nil;
            return [[LPPetPackListing alloc] initWithRecords:records warnings:warnings];
        } @finally { [self end]; }
    }
}
- (LPPetPackRecord *)snapshotForIdentifier:(NSString *)identifier error:(NSError **)error {
    @synchronized (self) {
        if (![self begin:error]) return nil;
        @try {
            LPPetPackRecord *record = [self lookup:identifier error:error];
            return [self checkRoot:error] ? record : nil;
        } @finally { [self end]; }
    }
}
- (BOOL)matches:(LPPetPackRecord *)record error:(NSError **)error {
    if (record.class != LPPetPackRecord.class || record.officialOverride != _officialOverrides ||
        ![self acceptsIdentifier:record.identifier] || !SameIdentity(record.rootStat, _petsStat)) return LPPackReject(error, LPPetPackChangedTarget);
    LPPetPackRecord *current = [self lookup:record.identifier error:error];
    return EqualRecord(record, current, NO) || LPPackReject(error, LPPetPackChangedTarget);
}
- (BOOL)validateRecord:(LPPetPackRecord *)record error:(NSError **)error {
    @synchronized (self) {
        if (![self begin:error]) return NO;
        @try { return [self matches:record error:error] && [self checkRoot:error]; } @finally { [self end]; }
    }
}
- (BOOL)installPreparedPack:(LPPreparedPetPack *)pack replacing:(LPPetPackRecord *)record error:(NSError **)error {
    @synchronized (self) {
        if (![self begin:error]) return NO;
        NSString *stage = nil;
        struct stat staged = {0};
        NSMutableDictionary *written = [NSMutableDictionary new];
        BOOL cleanNew = NO;
        @try {
            if (_petsFD < 0 || pack.class != LPPreparedPetPack.class || pack.officialOverride != _officialOverrides ||
                ![self acceptsIdentifier:pack.identifier]) return LPPackReject(error, LPPetPackInvalidStore);
            if (record && (![record.identifier isEqualToString:pack.identifier] || ![self matches:record error:error])) return LPPackReject(error, LPPetPackChangedTarget);
            if (!record) {
                LPPetPackRecord *existing = [self lookup:pack.identifier error:error];
                if (existing || (error && *error)) return LPPackReject(error, LPPetPackConflict);
                NSArray *names = Names(_petsFD, LPStoreEntryLimit);
                if (!names || names.count >= LPStorePackLimit) return LPPackReject(error, LPPetPackLimitExceeded);
            }
            stage = [@".txn-" stringByAppendingString:NSUUID.UUID.UUIDString];
            if (mkdirat(_petsFD, stage.fileSystemRepresentation, 0700)) return LPPackReject(error, LPPetPackStorageFailure);
            int fd = openat(_petsFD, stage.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
            if (fd < 0 || fstat(fd, &staged)) { if (fd >= 0) close(fd); return LPPackReject(error, LPPetPackStorageFailure); }
            cleanNew = YES;
            BOOL valid = YES;
            for (NSString *name in [pack.files.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                if (!WriteFile(fd, name, pack.files[name], written)) { valid = NO; break; }
            }
            if (valid) valid = fsync(fd) == 0;
            close(fd);
            if (!valid) return LPPackReject(error, LPPetPackStorageFailure);
            LPPreparedPetPack *stagedPack = nil;
            LPPetPackRecord *ready = ReadRecord(_petsFD, stage, pack.identifier, _petsStat, &stagedPack, error);
            if (!ready || ![stagedPack.files isEqualToDictionary:pack.files]) return LPPackReject(error, LPPetPackChangedTarget);
            if (![self checkRoot:error] || !NamedIdentity(_petsFD, stage, staged)) return LPPackReject(error, LPPetPackChangedTarget);
            if (record && ![self matches:record error:error]) return NO;
            if (renameatx_np(_petsFD, stage.fileSystemRepresentation, _petsFD, pack.identifier.fileSystemRepresentation,
                            record ? RENAME_SWAP : RENAME_EXCL)) return LPPackReject(error, record ? LPPetPackChangedTarget : LPPetPackConflict);
            cleanNew = NO;
            if (record) {
                LPPetPackRecord *displaced = ReadRecord(_petsFD, stage, record.identifier, _petsStat, NULL, NULL);
                if (!EqualRecord(record, displaced, YES)) {
                    // 最后一瞬间的目标替换也不能获得删除授权；仅在两个名字仍绑定本次对象时交换回去。
                    struct stat oldNamed;
                    BOOL canUndo = fstatat(_petsFD, stage.fileSystemRepresentation, &oldNamed, AT_SYMLINK_NOFOLLOW) == 0 &&
                        NamedIdentity(_petsFD, pack.identifier, staged) && [self checkRoot:NULL];
                    if (canUndo && NamedIdentity(_petsFD, stage, oldNamed) &&
                        renameatx_np(_petsFD, stage.fileSystemRepresentation, _petsFD, pack.identifier.fileSystemRepresentation, RENAME_SWAP) == 0) {
                        cleanNew = YES;
                        return LPPackReject(error, LPPetPackChangedTarget);
                    }
                    return LPPackReject(error, LPPetPackCommitUncertain);
                }
                if (!CleanKnownDirectory(_petsFD, stage, displaced.directoryStat, displaced.fileStats)) return LPPackReject(error, LPPetPackCommitUncertain);
            }
            if (fsync(_petsFD) || ![self checkRoot:error] || !NamedIdentity(_petsFD, pack.identifier, staged)) return LPPackReject(error, LPPetPackCommitUncertain);
            return YES;
        } @finally {
            if (cleanNew) CleanKnownDirectory(_petsFD, stage, staged, written);
            [self end];
        }
    }
}
- (BOOL)removeRecord:(LPPetPackRecord *)record error:(NSError **)error {
    @synchronized (self) {
        if (![self begin:error]) return NO;
        @try {
            if (![self matches:record error:error] || ![self checkRoot:error]) return NO;
            NSString *stage = [@".txn-" stringByAppendingString:NSUUID.UUID.UUIDString];
            if (renameatx_np(_petsFD, record.identifier.fileSystemRepresentation, _petsFD, stage.fileSystemRepresentation, RENAME_EXCL)) return LPPackReject(error, LPPetPackChangedTarget);
            LPPetPackRecord *removed = ReadRecord(_petsFD, stage, record.identifier, _petsStat, NULL, NULL);
            if (!EqualRecord(record, removed, YES)) {
                struct stat named;
                BOOL canUndo = fstatat(_petsFD, stage.fileSystemRepresentation, &named, AT_SYMLINK_NOFOLLOW) == 0 && [self checkRoot:NULL];
                if (canUndo && NamedIdentity(_petsFD, stage, named) &&
                    renameatx_np(_petsFD, stage.fileSystemRepresentation, _petsFD, record.identifier.fileSystemRepresentation, RENAME_EXCL) == 0) return LPPackReject(error, LPPetPackChangedTarget);
                return LPPackReject(error, LPPetPackCommitUncertain);
            }
            if (!CleanKnownDirectory(_petsFD, stage, removed.directoryStat, removed.fileStats) || fsync(_petsFD) || ![self checkRoot:error]) return LPPackReject(error, LPPetPackCommitUncertain);
            return YES;
        } @finally { [self end]; }
    }
}
- (LPTemporaryPetPackExport *)exportRecord:(LPPetPackRecord *)record temporaryRoot:(NSURL *)temporaryRoot error:(NSError **)error {
    @synchronized (self) {
        if (![self begin:error]) return nil;
        @try {
            if (![self matches:record error:error]) return nil;
            LPPreparedPetPack *pack = nil;
            LPPetPackRecord *current = ReadRecord(_petsFD, record.identifier, record.identifier, _petsStat, &pack, error);
            if (!EqualRecord(record, current, NO) || ![self checkRoot:error]) { LPPackReject(error, LPPetPackChangedTarget); return nil; }
            return [[LPTemporaryPetPackExport alloc] initWithPack:pack temporaryRoot:temporaryRoot error:error];
        } @finally { [self end]; }
    }
}
@end
