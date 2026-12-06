// SPDX-License-Identifier: MIT
#import "LPAssets.h"
#import "LPOfficialPetPackStore.h"
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>

NSArray<NSString *> *LPPetHUDAvailableAvatarIDs(NSString *dataRoot) {
    NSMutableArray<NSString *> *result = [@[@"builtin.cat", @"builtin.girl", @"builtin.pony", @"builtin.whale"] mutableCopy];
    if (![dataRoot isKindOfClass:NSString.class] || !dataRoot.isAbsolutePath) return result.copy;
    LPPetPackStore *store = [[LPPetPackStore alloc] initWithDataRootURL:[NSURL fileURLWithPath:dataRoot] createIfMissing:NO error:nil];
    LPPetPackListing *listing = [store readListing:nil];
    NSArray *records = [listing.records sortedArrayUsingComparator:^NSComparisonResult(LPPetPackRecord *a, LPPetPackRecord *b) {
        return [a.identifier compare:b.identifier];
    }];
    for (LPPetPackRecord *record in records) {
        if ([record.identifier.lowercaseString hasPrefix:@"builtin."] || [result containsObject:record.identifier]) continue;
        if ([store validateRecord:record error:nil]) [result addObject:record.identifier];
    }
    return result.copy;
}

BOOL LPIsSafeAssetComponent(NSString *value) {
    if (![value isKindOfClass:NSString.class] || !value.length || value.length > 128 ||
        [value isEqualToString:@"."] || [value isEqualToString:@".."] ||
        [value containsString:@"/"] || [value containsString:@"\\"]) return NO;
    return [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound;
}

static NSString *LPCanonicalAssetPath(NSString *path) {
    if (![path isKindOfClass:NSString.class] || !path.isAbsolutePath ||
        [path rangeOfString:@"\0"].location != NSNotFound) return nil;
    char *resolved = realpath(path.fileSystemRepresentation, NULL);
    if (!resolved) return nil;
    NSString *result = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:resolved length:strlen(resolved)];
    free(resolved);
    return result;
}

static BOOL LPSameAsset(const struct stat *left, const struct stat *right) {
    return left->st_dev == right->st_dev && left->st_ino == right->st_ino &&
        left->st_size == right->st_size && left->st_mode == right->st_mode &&
        left->st_mtimespec.tv_sec == right->st_mtimespec.tv_sec &&
        left->st_mtimespec.tv_nsec == right->st_mtimespec.tv_nsec &&
        left->st_ctimespec.tv_sec == right->st_ctimespec.tv_sec &&
        left->st_ctimespec.tv_nsec == right->st_ctimespec.tv_nsec;
}

NSString *LPOfficialAvatarRevision(NSString *petsRoot, NSString *avatarID) {
    if (![petsRoot.lastPathComponent isEqualToString:@"Pets"] || !LPIsOfficialPetIdentifier(avatarID)) return nil;
    return LPOfficialPetOverrideRevision(petsRoot.stringByDeletingLastPathComponent, avatarID);
}

NSData *LPReadOfficialAvatarAsset(NSString *petsRoot, NSString *avatarID, NSString *name, NSUInteger maximumBytes) {
    if (![petsRoot.lastPathComponent isEqualToString:@"Pets"] || !LPIsOfficialPetIdentifier(avatarID)) return nil;
    return LPReadOfficialPetOverrideAsset(petsRoot.stringByDeletingLastPathComponent, avatarID, name, maximumBytes);
}

NSString *LPExternalAvatarRevision(NSString *petsRoot, NSString *avatarID) {
    // 内置覆盖只能走 OfficialPets；普通 Pets 即使存在 builtin.* 也不读取。
    if (LPIsOfficialPetIdentifier(avatarID)) return LPOfficialAvatarRevision(petsRoot, avatarID);
    if (!LPIsSafeAssetComponent(avatarID) || [avatarID.lowercaseString hasPrefix:@"builtin."]) return nil;
    NSString *root = LPCanonicalAssetPath(petsRoot);
    struct stat originalRoot, originalPack, openedRoot, openedPack, named;
    if (!root || lstat(petsRoot.fileSystemRepresentation, &originalRoot) || !S_ISDIR(originalRoot.st_mode)) return nil;
    NSString *pack = [root stringByAppendingPathComponent:avatarID];
    if (![LPCanonicalAssetPath(pack) isEqualToString:pack] || lstat(pack.fileSystemRepresentation, &originalPack) || !S_ISDIR(originalPack.st_mode)) return nil;
    int rootFD = open(root.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (rootFD < 0) return nil;
    int packFD = openat(rootFD, avatarID.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    BOOL valid = packFD >= 0 && fstat(rootFD, &openedRoot) == 0 && LPSameAsset(&originalRoot, &openedRoot) &&
        fstat(packFD, &openedPack) == 0 && LPSameAsset(&originalPack, &openedPack) &&
        fstatat(rootFD, avatarID.fileSystemRepresentation, &named, AT_SYMLINK_NOFOLLOW) == 0 && LPSameAsset(&openedPack, &named) &&
        lstat(petsRoot.fileSystemRepresentation, &named) == 0 && LPSameAsset(&openedRoot, &named);
    if (packFD >= 0) close(packFD);
    close(rootFD);
    if (!valid) return nil;
    return [NSString stringWithFormat:@"%llu:%llu:%llu:%llu:%lld:%ld:%lld:%ld",
        (unsigned long long)openedRoot.st_dev, (unsigned long long)openedRoot.st_ino,
        (unsigned long long)openedPack.st_dev, (unsigned long long)openedPack.st_ino,
        (long long)openedPack.st_mtimespec.tv_sec, openedPack.st_mtimespec.tv_nsec,
        (long long)openedPack.st_ctimespec.tv_sec, openedPack.st_ctimespec.tv_nsec];
}

NSData *LPReadPackAsset(NSString *petsRoot, NSString *avatarID, NSString *name, NSUInteger maximumBytes) {
    if (!LPIsSafeAssetComponent(avatarID) || [avatarID.lowercaseString hasPrefix:@"builtin."] || !LPIsSafeAssetComponent(name) ||
        !maximumBytes || maximumBytes > 8 * 1024 * 1024) return nil;
    NSString *root = LPCanonicalAssetPath(petsRoot);
    if (!root) return nil;
    struct stat originalRoot, originalPack;
    if (lstat(petsRoot.fileSystemRepresentation, &originalRoot) || !S_ISDIR(originalRoot.st_mode)) return nil;
    NSString *pack = [root stringByAppendingPathComponent:avatarID];
    NSString *canonicalPack = LPCanonicalAssetPath(pack);
    if (!canonicalPack || ![canonicalPack isEqualToString:pack] ||
        lstat(pack.fileSystemRepresentation, &originalPack) || !S_ISDIR(originalPack.st_mode)) return nil;
    NSString *file = [pack stringByAppendingPathComponent:name];
    NSString *canonicalFile = LPCanonicalAssetPath(file);
    if (!canonicalFile || ![canonicalFile isEqualToString:file]) return nil;

    int rootFD = open(root.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (rootFD < 0) return nil;
    struct stat openedRoot;
    if (fstat(rootFD, &openedRoot) || originalRoot.st_dev != openedRoot.st_dev || originalRoot.st_ino != openedRoot.st_ino) {
        close(rootFD); return nil;
    }
    int packFD = openat(rootFD, avatarID.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    close(rootFD);
    if (packFD < 0) return nil;
    struct stat openedPack;
    if (fstat(packFD, &openedPack) || originalPack.st_dev != openedPack.st_dev || originalPack.st_ino != openedPack.st_ino) {
        close(packFD); return nil;
    }
    // O_NONBLOCK 防止特殊文件在验证前阻塞；只接受普通文件。
    int fd = openat(packFD, name.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    close(packFD);
    if (fd < 0) return nil;
    struct stat before, after;
    if (fstat(fd, &before) || !S_ISREG(before.st_mode) || before.st_size <= 0 ||
        (uint64_t)before.st_size > maximumBytes) { close(fd); return nil; }
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)before.st_size];
    size_t used = 0;
    while (used < data.length) {
        ssize_t count = read(fd, (uint8_t *)data.mutableBytes + used, data.length - used);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { close(fd); return nil; }
        used += (size_t)count;
    }
    uint8_t extra;
    BOOL stable = read(fd, &extra, 1) == 0 && fstat(fd, &after) == 0 && LPSameAsset(&before, &after);
    close(fd);
    return stable ? data.copy : nil;
}
