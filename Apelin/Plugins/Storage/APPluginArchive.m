// SPDX-License-Identifier: MIT
#import "APPluginArchive.h"
#import "../Runtime/APPluginInternal.h"
#import <sys/stat.h>
#import <zlib.h>

static uint16_t U16(const uint8_t *p) { return (uint16_t)(p[0] | (uint16_t)p[1] << 8); }
static uint32_t U32(const uint8_t *p) { return (uint32_t)U16(p) | (uint32_t)U16(p + 2) << 16; }
static void P16(NSMutableData *d, uint16_t v) { uint8_t b[] = {(uint8_t)v, (uint8_t)(v >> 8)}; [d appendBytes:b length:2]; }
static void P32(NSMutableData *d, uint32_t v) { P16(d, (uint16_t)v); P16(d, (uint16_t)(v >> 16)); }
static BOOL Range(NSUInteger p, NSUInteger n, NSUInteger end) { return p <= end && n <= end - p; }
static BOOL Fail(NSError **error) {
    if (error) *error = [NSError errorWithDomain:@"com.xyzl.apelin.plugin-archive" code:1
        userInfo:@{NSLocalizedDescriptionKey: @"插件 ZIP 无效、路径不安全、CRC 错误或超出固定资源预算。"}];
    return NO;
}
static BOOL SafeComponent(NSString *s) {
    if (!s.length || s.length > 64 || [s isEqual:@"."] || [s isEqual:@".."] || [s hasPrefix:@"."] ||
        [s rangeOfString:@"\\"].location != NSNotFound || [s rangeOfString:@"\0"].location != NSNotFound) return NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
              c == '.' || c == '_' || c == '-')) return NO;
    }
    return YES;
}
static BOOL SafePackagePath(NSString *path, BOOL directory) {
    if (!path.length || path.length > 512 || [path hasPrefix:@"/"] ||
        [path rangeOfString:@"\\"].location != NSNotFound || [path rangeOfString:@"\0"].location != NSNotFound) return NO;
    NSString *plain = directory ? [path substringToIndex:path.length - 1] : path;
    NSArray<NSString *> *parts = [plain componentsSeparatedByString:@"/"];
    if (!parts.count || parts.count > 10) return NO;
    for (NSString *part in parts) if (!SafeComponent(part)) return NO;
    NSString *lower = plain.lowercaseString;
    if ([lower isEqual:@"manifest.json"] || [lower isEqual:@"backend.js"])
        return parts.count == 1 && !directory;
    if (parts.count == 1 && directory) return [lower isEqual:@"ui"];
    return parts.count >= 2 && [[parts.firstObject lowercaseString] isEqual:@"ui"] &&
        (directory || [@[@"html", @"htm", @"css", @"js", @"mjs", @"json", @"svg", @"png", @"jpg", @"jpeg", @"gif", @"webp", @"ico", @"woff", @"woff2", @"ttf", @"otf"] containsObject:parts.lastObject.pathExtension.lowercaseString]);
}
static BOOL SafeRawPath(NSString *path, BOOL directory) {
    if (!path.length || path.length > 512 || [path hasPrefix:@"/"] || [path rangeOfString:@"\\"].location != NSNotFound ||
        [path rangeOfString:@"\0"].location != NSNotFound || (directory != [path hasSuffix:@"/"])) return NO;
    NSString *plain = directory ? [path substringToIndex:path.length - 1] : path;
    NSArray<NSString *> *parts = [plain componentsSeparatedByString:@"/"];
    if (!parts.count || parts.count > 11) return NO;
    for (NSString *part in parts) if (!SafeComponent(part)) return NO;
    return YES;
}
static BOOL Extra(const uint8_t *p, NSUInteger length) {
    for (NSUInteger at = 0; at < length;) {
        if (!Range(at, 4, length)) return NO;
        uint16_t kind = U16(p + at), size = U16(p + at + 2); at += 4;
        if (!Range(at, size, length) || size > 64 || (kind != 0x5455 && kind != 0x7875 && kind != 0x000a)) return NO;
        at += size;
    }
    return YES;
}
static NSData *Inflate(const uint8_t *source, uint32_t compressed, uint32_t expanded, uint16_t method) {
    if (method == 0) return compressed == expanded ? [NSData dataWithBytes:source length:expanded] : nil;
    NSMutableData *out = [NSMutableData dataWithLength:(NSUInteger)expanded + 1];
    z_stream stream = {0};
    if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) return nil;
    stream.next_in = (Bytef *)source; stream.avail_in = compressed;
    stream.next_out = out.mutableBytes; stream.avail_out = expanded + 1;
    int status = inflate(&stream, Z_FINISH);
    BOOL good = status == Z_STREAM_END && stream.total_in == compressed && stream.total_out == expanded;
    inflateEnd(&stream);
    if (!good) return nil;
    out.length = expanded;
    return out.copy;
}

@interface APZipEntry : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) BOOL directory;
@property (nonatomic) uint16_t flags, needed, method, time, date;
@property (nonatomic) uint32_t crc, compressed, expanded, offset;
@property (nonatomic, copy) NSData *rawName;
@property (nonatomic, copy) NSData *payload;
@end
@implementation APZipEntry @end

NSDictionary<NSString *, NSData *> *APPluginReadPackageZIP(NSData *archive, NSError **error) {
    if (error) *error = nil;
    NSUInteger length = archive.length;
    NSUInteger maxArchive = APPluginPanelTotalLimit + APPluginManifestLimit + APPluginSourceLimit + 128 * 1024;
    if (length < 22 || length > maxArchive) { Fail(error); return nil; }
    const uint8_t *p = archive.bytes;
    NSUInteger lowest = length > 22 + UINT16_MAX ? length - 22 - UINT16_MAX : 0, eocd = NSNotFound;
    for (NSUInteger at = length - 22;; at--) {
        if (U32(p + at) == 0x06054b50 && U16(p + at + 20) == length - at - 22) { eocd = at; break; }
        if (at == lowest) break;
    }
    if (eocd == NSNotFound || U16(p + eocd + 4) || U16(p + eocd + 6) ||
        U16(p + eocd + 8) != U16(p + eocd + 10)) { Fail(error); return nil; }
    uint16_t count = U16(p + eocd + 10);
    uint32_t cdSize = U32(p + eocd + 12), cdOffset = U32(p + eocd + 16);
    if (count < 2 || count > APPluginPanelFileLimit + 16 || !Range(cdOffset, cdSize, eocd) ||
        (NSUInteger)cdOffset + cdSize != eocd) { Fail(error); return nil; }

    NSMutableArray<APZipEntry *> *entries = [NSMutableArray new];
    NSMutableSet<NSString *> *seen = [NSMutableSet new];
    NSUInteger cursor = cdOffset;
    for (NSUInteger i = 0; i < count; i++) {
        if (!Range(cursor, 46, eocd) || U32(p + cursor) != 0x02014b50) { Fail(error); return nil; }
        const uint8_t *c = p + cursor;
        uint16_t needed = U16(c + 6), flags = U16(c + 8), method = U16(c + 10);
        uint32_t crc = U32(c + 16), compressed = U32(c + 20), expanded = U32(c + 24);
        uint16_t nameLen = U16(c + 28), extraLen = U16(c + 30), commentLen = U16(c + 32);
        uint32_t attrs = U32(c + 38), offset = U32(c + 42);
        NSUInteger nameAt = cursor + 46;
        if (needed > 20 || (flags & ~0x080e) || (method != 0 && method != 8) ||
            (method == 0 && (flags & 6)) || !nameLen || nameLen > 512 ||
            !Range(nameAt, (NSUInteger)nameLen + extraLen + commentLen, eocd) ||
            !Extra(c + 46 + nameLen, extraLen)) { Fail(error); return nil; }
        NSData *rawName = [NSData dataWithBytes:c + 46 length:nameLen];
        NSString *raw = [[NSString alloc] initWithData:rawName encoding:NSUTF8StringEncoding];
        if (!raw || !SafeRawPath(raw, [raw hasSuffix:@"/"])) { Fail(error); return nil; }
        BOOL directory = [raw hasSuffix:@"/"];
        NSString *name = directory ? [raw substringToIndex:raw.length - 1] : raw;
        NSString *folded = raw.lowercaseString;
        if ([seen containsObject:folded]) { Fail(error); return nil; }
        [seen addObject:folded];
        // If Unix type information exists, only regular files/directories are accepted.
        mode_t mode = (mode_t)(attrs >> 16), type = mode & S_IFMT;
        if ((mode & 07000) || (type && type != (directory ? S_IFDIR : S_IFREG)) ||
            ((attrs & 0x10) && !directory)) { Fail(error); return nil; }
        if (directory && (expanded || compressed || crc || method != 0 || (flags & 8))) { Fail(error); return nil; }
        if (!directory) {
            NSUInteger limit = [name isEqual:@"manifest.json"] ? APPluginManifestLimit :
                [name isEqual:@"backend.js"] ? APPluginSourceLimit :
                [name isEqual:@"ui/index.html"] ? APPluginPanelEntryLimit : APPluginPanelAssetLimit;
            if (!expanded || expanded > limit) { Fail(error); return nil; }
        }
        APZipEntry *entry = [APZipEntry new];
        entry.name = name; entry.directory = directory; entry.flags = flags; entry.needed = needed; entry.method = method;
        entry.time = U16(c + 12); entry.date = U16(c + 14); entry.crc = crc;
        entry.compressed = compressed; entry.expanded = expanded; entry.offset = offset; entry.rawName = rawName;
        [entries addObject:entry];
        cursor = nameAt + nameLen + extraLen + commentLen;
    }
    if (cursor != (NSUInteger)cdOffset + cdSize) { Fail(error); return nil; }
    BOOL directManifest = NO, directBackend = NO;
    for (APZipEntry *entry in entries) if (!entry.directory) {
        directManifest |= [entry.name isEqual:@"manifest.json"];
        directBackend |= [entry.name isEqual:@"backend.js"];
    }
    NSString *wrapper = nil;
    if (!(directManifest && directBackend)) {
        for (APZipEntry *entry in entries) if (!entry.directory) {
            NSArray<NSString *> *parts = [entry.name componentsSeparatedByString:@"/"];
            if (parts.count < 2 || (wrapper && ![wrapper isEqual:parts.firstObject])) { Fail(error); return nil; }
            wrapper = parts.firstObject;
        }
        if (!wrapper) { Fail(error); return nil; }
    }
    NSMutableSet<NSString *> *normalizedNames = [NSMutableSet new];
    for (APZipEntry *entry in entries) {
        if (wrapper) {
            if (entry.directory && [entry.name isEqual:wrapper]) { entry.name = @""; continue; }
            NSString *prefix = [wrapper stringByAppendingString:@"/"];
            if (![entry.name hasPrefix:prefix]) { Fail(error); return nil; }
            entry.name = [entry.name substringFromIndex:prefix.length];
        }
        if (!entry.name.length && entry.directory) continue;
        NSString *checkPath = entry.directory ? [entry.name stringByAppendingString:@"/"] : entry.name;
        if (!SafePackagePath(checkPath, entry.directory) || [normalizedNames containsObject:entry.name.lowercaseString]) { Fail(error); return nil; }
        [normalizedNames addObject:entry.name.lowercaseString];
    }

    [entries sortUsingComparator:^NSComparisonResult(APZipEntry *a, APZipEntry *b) {
        return a.offset < b.offset ? NSOrderedAscending : a.offset > b.offset ? NSOrderedDescending : NSOrderedSame;
    }];
    NSUInteger localCursor = 0, totalExpanded = 0, resourceCount = 0;
    NSMutableDictionary<NSString *, NSData *> *files = [NSMutableDictionary new];
    NSMutableSet<NSString *> *directories = [NSMutableSet new];
    for (APZipEntry *entry in entries) {
        NSUInteger local = entry.offset;
        if (local != localCursor || !Range(local, 30, cdOffset) || U32(p + local) != 0x04034b50) { Fail(error); return nil; }
        const uint8_t *h = p + local;
        uint16_t nameLen = U16(h + 26), extraLen = U16(h + 28);
        if (U16(h + 4) != entry.needed || U16(h + 6) != entry.flags || U16(h + 8) != entry.method ||
            U16(h + 10) != entry.time || U16(h + 12) != entry.date || nameLen != entry.rawName.length ||
            !Range(local + 30, (NSUInteger)nameLen + extraLen, cdOffset) || memcmp(h + 30, entry.rawName.bytes, nameLen) ||
            !Extra(h + 30 + nameLen, extraLen)) { Fail(error); return nil; }
        if (!(entry.flags & 8)) {
            if (U32(h + 14) != entry.crc || U32(h + 18) != entry.compressed || U32(h + 22) != entry.expanded) { Fail(error); return nil; }
        } else if ((U32(h + 14) && U32(h + 14) != entry.crc) || (U32(h + 18) && U32(h + 18) != entry.compressed) ||
                   (U32(h + 22) && U32(h + 22) != entry.expanded)) { Fail(error); return nil; }
        NSUInteger dataAt = local + 30 + nameLen + extraLen;
        if (!Range(dataAt, entry.compressed, cdOffset)) { Fail(error); return nil; }
        NSData *data = Inflate(p + dataAt, entry.compressed, entry.expanded, entry.method);
        if (!entry.directory && (!data || (uint32_t)crc32(0, data.bytes, (uInt)data.length) != entry.crc)) { Fail(error); return nil; }
        localCursor = dataAt + entry.compressed;
        if (entry.flags & 8) {
            if (!Range(localCursor, 12, cdOffset)) { Fail(error); return nil; }
            if (U32(p + localCursor) == 0x08074b50) {
                if (!Range(localCursor, 16, cdOffset)) { Fail(error); return nil; }
                localCursor += 4;
            }
            if (U32(p + localCursor) != entry.crc || U32(p + localCursor + 4) != entry.compressed ||
                U32(p + localCursor + 8) != entry.expanded) { Fail(error); return nil; }
            localCursor += 12;
        }
        if (entry.directory) { [directories addObject:entry.name.lowercaseString]; continue; }
        NSString *lower = entry.name.lowercaseString;
        if ([lower isEqual:@"manifest.json"] || [lower isEqual:@"backend.js"]) {
            files[entry.name] = data;
        } else if ([lower hasPrefix:@"ui/"]) {
            resourceCount++;
            totalExpanded += data.length;
            if (resourceCount > APPluginPanelFileLimit || totalExpanded > APPluginPanelTotalLimit) { Fail(error); return nil; }
            files[entry.name] = data;
        } else { Fail(error); return nil; }
    }
    if (localCursor != cdOffset || !files[@"manifest.json"] || !files[@"backend.js"]) { Fail(error); return nil; }
    for (NSString *name in files) {
        NSArray<NSString *> *parts = [name componentsSeparatedByString:@"/"];
        if (parts.count < 2) continue;
        NSMutableString *parent = [NSMutableString new];
        for (NSUInteger i = 0; i + 1 < parts.count; i++) {
            if (i) [parent appendString:@"/"];
            [parent appendString:parts[i]];
            if (files[parent]) { Fail(error); return nil; }
        }
    }
    (void)directories;
    return files.copy;
}

NSData *APPluginWritePackageArchive(NSDictionary<NSString *, NSData *> *files, NSError **error) {
    if (error) *error = nil;
    if (![files isKindOfClass:NSDictionary.class] || files.count < 2 || files.count > APPluginPanelFileLimit + 2 ||
        ![files[@"manifest.json"] isKindOfClass:NSData.class] || ![files[@"backend.js"] isKindOfClass:NSData.class]) { Fail(error); return nil; }
    NSMutableData *local = [NSMutableData new], *central = [NSMutableData new];
    NSMutableSet *seen = [NSMutableSet new]; NSUInteger total = 0, resources = 0;
    for (NSString *name in [files.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSData *data = files[name], *raw = [name dataUsingEncoding:NSUTF8StringEncoding];
        NSUInteger limit = [name isEqual:@"manifest.json"] ? APPluginManifestLimit :
            [name isEqual:@"backend.js"] ? APPluginSourceLimit :
            [name isEqual:@"ui/index.html"] ? APPluginPanelEntryLimit : APPluginPanelAssetLimit;
        BOOL panel = [name.lowercaseString hasPrefix:@"ui/"];
        if (!SafePackagePath(name, NO) || (!panel && ![@[@"manifest.json", @"backend.js"] containsObject:name]) || !raw.length || raw.length > 512 ||
            ![data isKindOfClass:NSData.class] || !data.length || data.length > limit ||
            (panel && (data.length > APPluginPanelTotalLimit - total || ++resources > APPluginPanelFileLimit)) ||
            [seen containsObject:name.lowercaseString] ||
            local.length > UINT32_MAX || data.length > UINT32_MAX) { Fail(error); return nil; }
        if (panel) total += data.length;
        uint32_t offset = (uint32_t)local.length, crc = (uint32_t)crc32(0, data.bytes, (uInt)data.length), size = (uint32_t)data.length;
        P32(local, 0x04034b50); P16(local, 20); P16(local, 0x0800); P16(local, 0);
        P16(local, 0); P16(local, 0x21); P32(local, crc); P32(local, size); P32(local, size);
        P16(local, (uint16_t)raw.length); P16(local, 0); [local appendData:raw]; [local appendData:data];
        P32(central, 0x02014b50); P16(central, (3 << 8) | 20); P16(central, 20); P16(central, 0x0800); P16(central, 0);
        P16(central, 0); P16(central, 0x21); P32(central, crc); P32(central, size); P32(central, size);
        P16(central, (uint16_t)raw.length); P16(central, 0); P16(central, 0); P16(central, 0); P16(central, 0);
        P32(central, (uint32_t)(S_IFREG | 0644) << 16); P32(central, offset); [central appendData:raw];
    }
    id manifestValue = [NSJSONSerialization JSONObjectWithData:files[@"manifest.json"] options:0 error:nil];
    if (![manifestValue isKindOfClass:NSDictionary.class]) { Fail(error); return nil; }
    NSDictionary *manifest = manifestValue;
    id ui = manifest[@"ui"];
    if (ui || resources) {
        NSString *entry = [ui isKindOfClass:NSDictionary.class] ? ui[@"entry"] : nil;
        if (![entry isKindOfClass:NSString.class] || !SafePackagePath(entry, NO) ||
            ![entry hasPrefix:@"ui/"] || ![@[@"html", @"htm"] containsObject:entry.pathExtension.lowercaseString] ||
            !files[entry]) { Fail(error); return nil; }
    }
    uint32_t offset = (uint32_t)local.length;
    [local appendData:central]; P32(local, 0x06054b50); P16(local, 0); P16(local, 0);
    P16(local, (uint16_t)files.count); P16(local, (uint16_t)files.count); P32(local, (uint32_t)central.length); P32(local, offset); P16(local, 0);
    if (local.length > APPluginPanelArchiveLimit) { Fail(error); return nil; }
    return local.copy;
}
