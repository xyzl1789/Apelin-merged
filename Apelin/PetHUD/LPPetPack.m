// SPDX-License-Identifier: MIT
#import "LPPetPackInternal.h"
#import "LPOfficialPetPackStore.h"
#import <ImageIO/ImageIO.h>
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <sys/stat.h>
#import <unistd.h>

NSErrorDomain const LPPetPackErrorDomain = @"wiki.qaq.apelin.pet-pack";
BOOL LPPackReject(NSError **error, LPPetPackError code) {
    if (error) {
        NSString *message;
        switch (code) {
            case LPPetPackInvalidSource: message = @"角色包必须是只含普通文件的本地单层目录或 ZIP。"; break;
            case LPPetPackChangedSource: message = @"读取期间角色包已改变，请重新选择原文件。"; break;
            case LPPetPackInvalidManifest: message = @"角色包清单无效、字段不受支持或使用了保留角色标识。"; break;
            case LPPetPackInvalidImage: message = @"角色包图像或动画帧参数无效。"; break;
            case LPPetPackInvalidZIP: message = @"ZIP 结构无效或不受支持，请使用普通的单层角色包 ZIP。"; break;
            case LPPetPackLimitExceeded: message = @"角色包超过文件数、字节数或图像像素上限。"; break;
            case LPPetPackInvalidStore: message = @"角色目录不是当前用户拥有的安全普通目录，未进行操作。"; break;
            case LPPetPackChangedTarget: message = @"确认后角色目录或文件已改变，请重新读取并再次确认。"; break;
            case LPPetPackConflict: message = @"已有同名角色、大小写别名或未知条目，未覆盖它。"; break;
            case LPPetPackStoreBusy: message = @"角色目录正在被另一操作使用，请稍后重新读取。"; break;
            case LPPetPackStorageFailure: message = @"未能写入角色包，原有角色未被替换。请检查可用空间与目录权限。"; break;
            case LPPetPackCommitUncertain: message = @"角色目录可能已经更新，但未能确认持久化或清理；请重新读取。未识别的暂存内容已保留，不会自动删除。"; break;
        }
        *error = [NSError errorWithDomain:LPPetPackErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return NO;
}

BOOL LPPackSafeComponent(NSString *value) {
    if (![value isKindOfClass:NSString.class] || !value.length || value.length > 128 ||
        [value containsString:@".."] || [value hasPrefix:@"."]) return NO;
    // 组件只接受 ASCII，避免大小写、编码和文件系统规范化产生别名。
    for (NSUInteger index = 0; index < value.length; index++) {
        unichar c = [value characterAtIndex:index];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-')) return NO;
    }
    return YES;
}

BOOL LPIsOfficialPetIdentifier(NSString *identifier) {
    // 原生有限映射与 Luros v1.0.8 的四个内置选择一致；不接大小写别名或新自述 ID。
    return [identifier isKindOfClass:NSString.class] &&
        [@[@"builtin.cat", @"builtin.girl", @"builtin.pony", @"builtin.whale"] containsObject:identifier];
}

@implementation LPPreparedPetPack {
    NSDictionary<NSString *, NSData *> *_files;
    NSDictionary<NSString *, id> *_manifest;
    NSUInteger _totalBytes;
    BOOL _officialOverride;
}
- (instancetype)initWithManifest:(NSDictionary *)manifest files:(NSDictionary<NSString *, NSData *> *)files officialOverride:(BOOL)official {
    if ((self = [super init])) {
        // 清单由不启用可变容器的 JSON 解析器产生；文件都已从 FD 或解压缓冲复制。
        _manifest = manifest.copy;
        _files = files.copy;
        _officialOverride = official;
        for (NSData *bytes in files.allValues) _totalBytes += bytes.length;
    }
    return self;
}
- (NSString *)identifier { return _manifest[@"id"]; }
- (NSDictionary *)manifest { return _manifest; }
- (NSDictionary<NSString *, NSData *> *)files { return _files; }
- (NSUInteger)totalBytes { return _totalBytes; }
- (BOOL)officialOverride { return _officialOverride; }
@end

static BOOL SameFile(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino && a->st_mode == b->st_mode &&
        a->st_size == b->st_size && a->st_nlink == b->st_nlink &&
        a->st_mtimespec.tv_sec == b->st_mtimespec.tv_sec && a->st_mtimespec.tv_nsec == b->st_mtimespec.tv_nsec &&
        a->st_ctimespec.tv_sec == b->st_ctimespec.tv_sec && a->st_ctimespec.tv_nsec == b->st_ctimespec.tv_nsec;
}

static NSData *ReadFile(int fd, NSUInteger limit, struct stat *snapshot, NSError **error) {
    struct stat before, after;
    if (fstat(fd, &before) || !S_ISREG(before.st_mode) || before.st_nlink != 1 || before.st_size <= 0) {
        LPPackReject(error, LPPetPackInvalidSource); return nil;
    }
    if ((uint64_t)before.st_size > limit) { LPPackReject(error, LPPetPackLimitExceeded); return nil; }
    NSMutableData *bytes = [NSMutableData dataWithLength:(NSUInteger)before.st_size];
    size_t used = 0;
    while (used < bytes.length) {
        ssize_t count = read(fd, (uint8_t *)bytes.mutableBytes + used, bytes.length - used);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { LPPackReject(error, LPPetPackChangedSource); return nil; }
        used += (size_t)count;
    }
    uint8_t extra; ssize_t count;
    do { count = read(fd, &extra, 1); } while (count < 0 && errno == EINTR);
    if (count != 0 || fstat(fd, &after) || !SameFile(&before, &after)) {
        LPPackReject(error, LPPetPackChangedSource); return nil;
    }
    if (snapshot) *snapshot = before;
    return bytes.copy;
}

static NSArray<NSString *> *DirectoryNames(int fd) {
    // openat(".") 取得独立遍历偏移；dup 会共享目录游标，无法进行首尾两次核对。
    int scan = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (scan < 0) return nil;
    DIR *directory = fdopendir(scan);
    if (!directory) { close(scan); return nil; }
    NSMutableArray *names = [NSMutableArray new];
    NSMutableSet *folded = [NSMutableSet new];
    struct dirent *entry;
    BOOL valid = YES;
    errno = 0;
    while ((entry = readdir(directory))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        NSString *name = [[NSString alloc] initWithUTF8String:entry->d_name];
        if (!LPPackSafeComponent(name) || [folded containsObject:name.lowercaseString] || names.count >= LPPackFileLimit) {
            valid = NO; break;
        }
        [names addObject:name]; [folded addObject:name.lowercaseString];
        errno = 0;
    }
    if (errno) valid = NO;
    closedir(directory);
    return valid ? [names sortedArrayUsingSelector:@selector(compare:)] : nil;
}

static NSDictionary *ReadDirectory(int fd, NSDictionary<NSString *, NSValue *> **fileSnapshots, NSError **error) {
    struct stat before, after;
    if (fstat(fd, &before) || !S_ISDIR(before.st_mode)) {
        LPPackReject(error, LPPetPackInvalidSource); return nil;
    }
    NSArray *names = DirectoryNames(fd);
    if (!names.count || ![names containsObject:@"manifest.json"]) {
        LPPackReject(error, LPPetPackInvalidSource); return nil;
    }
    NSMutableDictionary *files = [NSMutableDictionary new];
    NSMutableDictionary<NSString *, NSValue *> *snapshots = [NSMutableDictionary new];
    NSUInteger total = 0;
    for (NSString *name in names) {
        int asset = openat(fd, name.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        if (asset < 0) { LPPackReject(error, LPPetPackInvalidSource); return nil; }
        struct stat snapshot;
        NSData *bytes = ReadFile(asset, [name isEqualToString:@"manifest.json"] ? LPPackManifestLimit : LPPackImageLimit,
                                 &snapshot, error);
        close(asset);
        if (!bytes) return nil;
        if (bytes.length > LPPackTotalLimit - total) { LPPackReject(error, LPPetPackLimitExceeded); return nil; }
        total += bytes.length;
        files[name] = bytes;
        snapshots[name] = [NSValue valueWithBytes:&snapshot objCType:@encode(struct stat)];
    }
    if (fstat(fd, &after) || !SameFile(&before, &after) || ![names isEqualToArray:DirectoryNames(fd)]) {
        LPPackReject(error, LPPetPackChangedSource); return nil;
    }
    for (NSString *name in names) {
        struct stat snapshot, named;
        [snapshots[name] getValue:&snapshot size:sizeof(snapshot)];
        if (fstatat(fd, name.fileSystemRepresentation, &named, AT_SYMLINK_NOFOLLOW) || !SameFile(&snapshot, &named)) {
            LPPackReject(error, LPPetPackChangedSource); return nil;
        }
    }
    if (fileSnapshots) *fileSnapshots = snapshots.copy;
    return files.copy;
}

// Foundation 会吞掉重复 JSON 键；先用有深度／键数界限的扫描器拒绝这些歧义。
// 语法和 Unicode 转义仍由 Foundation 校验，不自行实现第二套 JSON 解码语义。
typedef struct { const uint8_t *bytes; NSUInteger length, position, keys; } JSONCursor;
static void SkipSpace(JSONCursor *c) {
    while (c->position < c->length && strchr(" \t\r\n", c->bytes[c->position]) && c->bytes[c->position]) c->position++;
}
static NSString *ReadJSONString(JSONCursor *c) {
    if (c->position >= c->length || c->bytes[c->position] != '"') return nil;
    NSUInteger start = c->position++;
    while (c->position < c->length) {
        uint8_t ch = c->bytes[c->position++];
        if (ch == '\\') { if (c->position >= c->length) return nil; c->position++; }
        else if (ch == '"') {
            NSData *token = [NSData dataWithBytes:c->bytes + start length:c->position - start];
            id value = [NSJSONSerialization JSONObjectWithData:token options:NSJSONReadingFragmentsAllowed error:nil];
            return [value isKindOfClass:NSString.class] ? value : nil;
        }
    }
    return nil;
}
static BOOL ScanJSONValue(JSONCursor *c, NSUInteger depth) {
    SkipSpace(c);
    if (depth > 8 || c->position >= c->length) return NO;
    uint8_t ch = c->bytes[c->position];
    if (ch == '"') return ReadJSONString(c) != nil;
    if (ch == '[') return NO; // 角色包格式没有数组字段。
    if (ch != '{') {
        NSUInteger start = c->position;
        while (c->position < c->length && !strchr(",}\t\r\n ", c->bytes[c->position])) c->position++;
        return c->position > start;
    }
    c->position++;
    NSMutableSet *keys = [NSMutableSet new];
    SkipSpace(c);
    if (c->position < c->length && c->bytes[c->position] == '}') { c->position++; return YES; }
    while (c->position < c->length) {
        SkipSpace(c);
        NSString *key = ReadJSONString(c);
        if (!key || ++c->keys > 512 || [keys containsObject:key]) return NO;
        [keys addObject:key]; SkipSpace(c);
        if (c->position >= c->length || c->bytes[c->position++] != ':' || !ScanJSONValue(c, depth + 1)) return NO;
        SkipSpace(c);
        if (c->position >= c->length) return NO;
        ch = c->bytes[c->position++];
        if (ch == '}') return YES;
        if (ch != ',') return NO;
    }
    return NO;
}
static BOOL OnlyKeys(NSDictionary *dict, NSArray<NSString *> *allowed) {
    if (![dict isKindOfClass:NSDictionary.class]) return NO;
    for (id key in dict) if (![allowed containsObject:key]) return NO;
    return YES;
}
static BOOL Text(id value, NSUInteger maximum, BOOL allowEmpty) {
    if (![value isKindOfClass:NSString.class] || [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > maximum) return NO;
    NSString *string = value;
    if (!allowEmpty && ![string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length) return NO;
    return [string rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound;
}
static BOOL OptionalNumber(id value, double low, double high, BOOL integer) {
    if (!value) return YES;
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return NO;
    double number = [value doubleValue];
    return isfinite(number) && number >= low && number <= high && (!integer || round(number) == number);
}
static BOOL LocalizedText(id value, NSUInteger maximum) {
    if (!value) return YES;
    if (![value isKindOfClass:NSDictionary.class] || [value count] > 16) return NO;
    NSMutableSet *tags = [NSMutableSet new];
    for (id key in value) {
        if (!LPPackSafeComponent(key) || [key length] > 35 || !Text(value[key], maximum, NO)) return NO;
        NSString *tag = [[key stringByReplacingOccurrencesOfString:@"_" withString:@"-"] lowercaseString];
        if ([tags containsObject:tag]) return NO;
        [tags addObject:tag];
    }
    return YES;
}
static NSDictionary *Manifest(NSData *bytes, BOOL official) {
    if (!bytes.length || bytes.length > LPPackManifestLimit) return nil;
    JSONCursor cursor = {.bytes = bytes.bytes, .length = bytes.length};
    if (!ScanJSONValue(&cursor, 0)) return nil;
    SkipSpace(&cursor);
    if (cursor.position != cursor.length) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
    if (!OnlyKeys(json, @[@"id", @"name", @"localizedNames", @"version", @"author", @"description",
                         @"localizedDescriptions", @"frameWidth", @"frameHeight", @"fps", @"filter", @"states"])) return nil;
    NSDictionary *m = json;
    if (!LPPackSafeComponent(m[@"id"]) || [m[@"id"] hasPrefix:@"_"] || [m[@"id"] hasPrefix:@"-"] ||
        (official ? !LPIsOfficialPetIdentifier(m[@"id"]) : [[m[@"id"] lowercaseString] hasPrefix:@"builtin."]) || !Text(m[@"name"], 256, NO) ||
        !Text(m[@"version"], 64, NO) || (m[@"author"] && !Text(m[@"author"], 256, YES)) ||
        (m[@"description"] && !Text(m[@"description"], 4096, YES)) ||
        !LocalizedText(m[@"localizedNames"], 256) || !LocalizedText(m[@"localizedDescriptions"], 4096) ||
        !OptionalNumber(m[@"frameWidth"], 8, 512, YES) || !OptionalNumber(m[@"frameHeight"], 8, 512, YES) ||
        !OptionalNumber(m[@"fps"], 4, 16, NO) ||
        (m[@"filter"] && ![@[@"nearest", @"linear"] containsObject:m[@"filter"]])) return nil;
    NSDictionary *states = m[@"states"];
    if (!OnlyKeys(states, @[@"idle", @"thinking", @"typing", @"happy", @"sad", @"sleeping", @"tool_use",
                            @"waiting_tool", @"needs_input", @"retrying", @"peek_left", @"peek_right"]) ||
        !states[@"idle"] || states.count > 16) return nil;
    for (NSDictionary *state in states.allValues) {
        if (!OnlyKeys(state, @[@"sheet", @"frames", @"fps", @"frameWidth", @"frameHeight"]) ||
            !LPPackSafeComponent(state[@"sheet"]) ||
            ![@[@"png", @"jpg", @"jpeg"] containsObject:[state[@"sheet"] pathExtension].lowercaseString] ||
            !OptionalNumber(state[@"frames"], 1, 120, YES) || !OptionalNumber(state[@"fps"], 4, 16, NO) ||
            !OptionalNumber(state[@"frameWidth"], 8, 512, YES) || !OptionalNumber(state[@"frameHeight"], 8, 512, YES)) return nil;
    }
    return m;
}

static NSDictionary *ImageSize(NSData *bytes, NSString *name) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)bytes,
        (__bridge CFDictionaryRef)@{(id)kCGImageSourceShouldCache: @NO});
    if (!source) return nil;
    NSString *type = (__bridge NSString *)CGImageSourceGetType(source);
    BOOL isPNG = [name.pathExtension.lowercaseString isEqualToString:@"png"];
    BOOL supported = [type isEqualToString:isPNG ? @"public.png" : @"public.jpeg"];
    NSDictionary *props = supported ? CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL)) : nil;
    id width = props[(id)kCGImagePropertyPixelWidth], height = props[(id)kCGImagePropertyPixelHeight];
    BOOL bounded = CGImageSourceGetCount(source) == 1 && width && height &&
        OptionalNumber(width, 1, 4096, YES) && OptionalNumber(height, 1, 4096, YES) &&
        [width unsignedLongLongValue] * [height unsignedLongLongValue] <= LPPackPixelLimit;
    CGImageRef image = bounded ? CGImageSourceCreateImageAtIndex(source, 0,
        (__bridge CFDictionaryRef)@{(id)kCGImageSourceShouldCacheImmediately: @YES}) : NULL;
    CFRelease(source);
    if (!image) return nil;
    BOOL consistent = CGImageGetWidth(image) == [width unsignedIntegerValue] && CGImageGetHeight(image) == [height unsignedIntegerValue];
    CGImageRelease(image);
    return consistent ? @{@"width": width, @"height": height} : nil;
}

static LPPreparedPetPack *PrepareFiles(NSDictionary<NSString *, NSData *> *files, BOOL official, NSError **error) {
    NSDictionary *m = Manifest(files[@"manifest.json"], official);
    if (!m) { LPPackReject(error, LPPetPackInvalidManifest); return nil; }
    NSMutableSet *required = [NSMutableSet setWithObject:@"manifest.json"];
    for (NSDictionary *state in [m[@"states"] allValues]) [required addObject:state[@"sheet"]];
    if (![required isEqualToSet:[NSSet setWithArray:files.allKeys]]) {
        LPPackReject(error, LPPetPackInvalidManifest); return nil;
    }
    NSMutableDictionary *sizes = [NSMutableDictionary new];
    NSUInteger pixels = 0, framePixels = 0;
    for (NSString *name in [files.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if ([name isEqualToString:@"manifest.json"]) continue;
        NSDictionary *size;
        @autoreleasepool { size = ImageSize(files[name], name); }
        // NSError 必须在局部池排空后交给调用方；否则自动释放的出参会悬空。
        if (!size) { LPPackReject(error, LPPetPackInvalidImage); return nil; }
        NSUInteger count = [size[@"width"] unsignedIntegerValue] * [size[@"height"] unsignedIntegerValue];
        if (count > LPPackTotalPixelLimit - pixels) { LPPackReject(error, LPPetPackLimitExceeded); return nil; }
        pixels += count; sizes[name] = size;
    }
    for (NSDictionary *state in [m[@"states"] allValues]) {
        NSDictionary *size = sizes[state[@"sheet"]];
        NSUInteger width = [size[@"width"] unsignedIntegerValue], height = [size[@"height"] unsignedIntegerValue];
        NSUInteger fw = [state[@"frameWidth"] ?: m[@"frameWidth"] ?: @(height) unsignedIntegerValue];
        NSUInteger fh = [state[@"frameHeight"] ?: m[@"frameHeight"] ?: @(height) unsignedIntegerValue];
        if (fw < 8 || fw > 512 || fh < 8 || fh > 512 || fw > width || fh > height) {
            LPPackReject(error, LPPetPackInvalidImage); return nil;
        }
        NSUInteger frames = state[@"frames"] ? [state[@"frames"] unsignedIntegerValue] : width / fw;
        if (!frames || frames > 120 || frames > width / fw || frames * fw * fh > LPPackPixelLimit) {
            LPPackReject(error, LPPetPackInvalidImage); return nil;
        }
        NSUInteger count = frames * fw * fh;
        if (count > LPPackTotalPixelLimit - framePixels) { LPPackReject(error, LPPetPackLimitExceeded); return nil; }
        framePixels += count;
    }
    return [[LPPreparedPetPack alloc] initWithManifest:m files:files officialOverride:official];
}

LPPreparedPetPack *LPPackPrepareDirectoryFD(int fd, NSDictionary<NSString *, NSValue *> **snapshots, NSError **error) {
    if (error) *error = nil;
    if (snapshots) *snapshots = nil;
    NSDictionary *files = ReadDirectory(fd, snapshots, error);
    return files ? PrepareFiles(files, NO, error) : nil;
}

LPPreparedPetPack *LPPackPrepareOfficialDirectoryFD(int fd, NSDictionary<NSString *, NSValue *> **snapshots, NSError **error) {
    if (error) *error = nil;
    if (snapshots) *snapshots = nil;
    NSDictionary *files = ReadDirectory(fd, snapshots, error);
    return files ? PrepareFiles(files, YES, error) : nil;
}

static LPPreparedPetPack *PrepareZIPData(NSData *data, BOOL official, NSError **error) {
    if (error) *error = nil;
    if (![data isKindOfClass:NSData.class] || data.length > LPPackZIPLimit) {
        LPPackReject(error, LPPetPackLimitExceeded); return nil;
    }
    // 即使调用者传入 NSMutableData／映射数据，也只解析本次复制的字节。
    NSData *frozen = [NSData dataWithBytes:data.bytes length:data.length];
    NSDictionary *files = LPPackReadZIP(frozen, error);
    return files ? PrepareFiles(files, official, error) : nil;
}

LPPreparedPetPack *LPPreparePetPackZIPData(NSData *data, NSError **error) {
    return PrepareZIPData(data, NO, error);
}
LPPreparedPetPack *LPPrepareOfficialPetPackZIPData(NSData *data, NSError **error) {
    return PrepareZIPData(data, YES, error);
}

LPPreparedPetPack *LPPreparePetPackAtURL(NSURL *url, NSError **error) {
    if (error) *error = nil;
    NSString *path = url.isFileURL ? url.path : nil;
    if (!path.isAbsolutePath || [path rangeOfString:@"\0"].location != NSNotFound) {
        LPPackReject(error, LPPetPackInvalidSource); return nil;
    }
    struct stat original, opened, final;
    if (lstat(path.fileSystemRepresentation, &original) || (!S_ISDIR(original.st_mode) && !S_ISREG(original.st_mode))) {
        LPPackReject(error, LPPetPackInvalidSource); return nil;
    }
    char *resolved = realpath(path.fileSystemRepresentation, NULL);
    if (!resolved) { LPPackReject(error, LPPetPackInvalidSource); return nil; }
    NSString *canonical = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:resolved length:strlen(resolved)];
    free(resolved);
    BOOL directory = S_ISDIR(original.st_mode);
    int fd = open(canonical.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (directory ? O_DIRECTORY : 0));
    if (fd < 0) { LPPackReject(error, LPPetPackInvalidSource); return nil; }
    if (fstat(fd, &opened) || !SameFile(&original, &opened)) {
        close(fd); LPPackReject(error, LPPetPackChangedSource); return nil;
    }
    NSDictionary *files = directory ? ReadDirectory(fd, NULL, error) : nil;
    NSData *zip = directory ? nil : ReadFile(fd, LPPackZIPLimit, NULL, error);
    BOOL stable = fstat(fd, &final) == 0 && SameFile(&opened, &final);
    struct stat named;
    stable = stable && lstat(path.fileSystemRepresentation, &named) == 0 && SameFile(&final, &named) &&
        lstat(canonical.fileSystemRepresentation, &named) == 0 && SameFile(&final, &named);
    close(fd);
    if (!stable) { LPPackReject(error, LPPetPackChangedSource); return nil; }
    if (!directory && zip) files = LPPackReadZIP(zip, error);
    return files ? PrepareFiles(files, NO, error) : nil;
}

NSData *LPCopyPetPackZIP(LPPreparedPetPack *pack, NSError **error) {
    if (error) *error = nil;
    if (pack.class != LPPreparedPetPack.class) { LPPackReject(error, LPPetPackInvalidSource); return nil; }
    return LPPackWriteZIP(pack.files, error);
}
