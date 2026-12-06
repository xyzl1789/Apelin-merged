// SPDX-License-Identifier: MIT
#import "LPOfficialPetPackStore.h"
#import "LPPetPackInternal.h"
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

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
static BOOL Bound(int parent, NSString *name, struct stat expected) {
    struct stat now;
    return fstatat(parent, name.fileSystemRepresentation, &now, AT_SYMLINK_NOFOLLOW) == 0 && SameIdentity(now, expected);
}
static NSArray<NSString *> *Names(int fd, NSUInteger maximum) {
    int scan = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (scan < 0) return nil;
    DIR *directory = fdopendir(scan);
    if (!directory) { close(scan); return nil; }
    NSMutableArray *names = [NSMutableArray new];
    struct dirent *entry;
    BOOL valid = YES;
    errno = 0;
    while ((entry = readdir(directory))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        NSString *name = [[NSString alloc] initWithUTF8String:entry->d_name];
        if (!name || names.count >= maximum) { valid = NO; break; }
        [names addObject:name]; errno = 0;
    }
    if (errno) valid = NO;
    closedir(directory);
    return valid ? [names sortedArrayUsingSelector:@selector(compare:)] : nil;
}
static NSString *Stamp(struct stat value) {
    return [NSString stringWithFormat:@"%llu:%llu:%u:%u:%u:%llu:%lld:%lld:%ld:%lld:%ld",
        (unsigned long long)value.st_dev, (unsigned long long)value.st_ino,
        (unsigned)value.st_mode, (unsigned)value.st_uid, (unsigned)value.st_gid,
        (unsigned long long)value.st_nlink, (long long)value.st_size,
        (long long)value.st_mtimespec.tv_sec, value.st_mtimespec.tv_nsec,
        (long long)value.st_ctimespec.tv_sec, value.st_ctimespec.tv_nsec];
}

// 每次解析都从调用方当前数据根取得 FD，不将主应用位置保存到磁盘。
// revision 只做有界 stat；读取资产则复用生产完整验证器，避免把坏清单当作覆盖。
static id ReadView(NSString *dataRoot, NSString *identifier, NSString *asset, NSUInteger maximumBytes) {
    if (![dataRoot isKindOfClass:NSString.class] || !dataRoot.isAbsolutePath ||
        [dataRoot rangeOfString:@"\0"].location != NSNotFound || !LPIsOfficialPetIdentifier(identifier) ||
        (asset && (!LPPackSafeComponent(asset) || !maximumBytes || maximumBytes > LPPackImageLimit))) return nil;
    char *resolved = realpath(dataRoot.fileSystemRepresentation, NULL);
    if (!resolved) return nil;
    NSString *canonical = [NSFileManager.defaultManager stringWithFileSystemRepresentation:resolved length:strlen(resolved)];
    free(resolved);
    struct stat original, base, pets, pack, named, after;
    if (lstat(dataRoot.fileSystemRepresentation, &original) || !OwnedDirectory(original)) return nil;
    int baseFD = open(canonical.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (baseFD < 0) return nil;
    int petsFD = -1, packFD = -1;
    BOOL locked = NO;
    id result = nil;
    @try {
        if (fstat(baseFD, &base) || !SameIdentity(base, original) || !OwnedDirectory(base)) return nil;
        petsFD = openat(baseFD, "OfficialPets", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (petsFD < 0 || fstat(petsFD, &pets) || !OwnedDirectory(pets) || !Bound(baseFD, @"OfficialPets", pets) ||
            flock(petsFD, LOCK_SH | LOCK_NB)) return nil;
        locked = YES;
        NSArray *entries = Names(petsFD, 128);
        if (!entries || ![entries containsObject:identifier]) return nil;
        for (NSString *entry in entries) {
            if ([entry.lowercaseString isEqualToString:identifier.lowercaseString] && ![entry isEqualToString:identifier]) return nil;
        }
        packFD = openat(petsFD, identifier.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (packFD < 0 || fstat(packFD, &pack) || !OwnedDirectory(pack) || !Bound(petsFD, identifier, pack)) return nil;
        NSArray *names = Names(packFD, LPPackFileLimit);
        if (!names.count || ![names containsObject:@"manifest.json"]) return nil;
        NSMutableSet *folded = [NSMutableSet new];
        NSMutableDictionary<NSString *, NSValue *> *snapshots = [NSMutableDictionary new];
        NSMutableString *revision = [NSMutableString stringWithFormat:@"%@|%@|%@", Stamp(base), Stamp(pets), Stamp(pack)];
        NSUInteger total = 0;
        for (NSString *name in names) {
            struct stat file;
            NSUInteger limit = [name isEqualToString:@"manifest.json"] ? LPPackManifestLimit : LPPackImageLimit;
            if (!LPPackSafeComponent(name) || [folded containsObject:name.lowercaseString] ||
                fstatat(packFD, name.fileSystemRepresentation, &file, AT_SYMLINK_NOFOLLOW) ||
                !S_ISREG(file.st_mode) || file.st_nlink != 1 || file.st_uid != getuid() || (file.st_mode & 0022) ||
                file.st_size <= 0 || (uint64_t)file.st_size > limit || (uint64_t)file.st_size > LPPackTotalLimit - total) return nil;
            total += (NSUInteger)file.st_size;
            [folded addObject:name.lowercaseString];
            snapshots[name] = [NSValue valueWithBytes:&file objCType:@encode(struct stat)];
            [revision appendFormat:@"|%@:%@", name, Stamp(file)];
        }
        if (asset) {
            LPPreparedPetPack *prepared = LPPackPrepareOfficialDirectoryFD(packFD, NULL, NULL);
            NSData *bytes = prepared.files[asset];
            if (![prepared.identifier isEqualToString:identifier] || !bytes.length || bytes.length > maximumBytes) return nil;
            result = bytes;
        } else { result = revision.copy; }
        if (fstat(packFD, &after) || !SameSnapshot(pack, after) || ![names isEqualToArray:Names(packFD, LPPackFileLimit)]) return nil;
        for (NSString *name in names) {
            struct stat snapshot;
            [snapshots[name] getValue:&snapshot size:sizeof(snapshot)];
            if (fstatat(packFD, name.fileSystemRepresentation, &named, AT_SYMLINK_NOFOLLOW) || !SameSnapshot(snapshot, named)) return nil;
        }
        if (!Bound(petsFD, identifier, pack) || !Bound(baseFD, @"OfficialPets", pets) ||
            fstat(petsFD, &after) || !SameIdentity(pets, after) || !OwnedDirectory(after) ||
            fstat(baseFD, &after) || !SameIdentity(base, after) || !OwnedDirectory(after) ||
            lstat(dataRoot.fileSystemRepresentation, &named) || !SameIdentity(base, named) ||
            lstat(canonical.fileSystemRepresentation, &named) || !SameIdentity(base, named) ||
            ![entries isEqualToArray:Names(petsFD, 128)]) return nil;
        return result;
    } @finally {
        if (packFD >= 0) close(packFD);
        if (locked) flock(petsFD, LOCK_UN);
        if (petsFD >= 0) close(petsFD);
        close(baseFD);
    }
}
NSString *LPOfficialPetOverrideRevision(NSString *dataRoot, NSString *identifier) {
    return ReadView(dataRoot, identifier, nil, 0);
}
NSData *LPReadOfficialPetOverrideAsset(NSString *dataRoot, NSString *identifier, NSString *name, NSUInteger maximumBytes) {
    if (![name isKindOfClass:NSString.class]) return nil;
    return ReadView(dataRoot, identifier, name, maximumBytes);
}
