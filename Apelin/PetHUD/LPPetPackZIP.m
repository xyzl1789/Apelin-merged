// SPDX-License-Identifier: MIT
#import "LPPetPackInternal.h"
#import <sys/stat.h>
#import <zlib.h>

// 只支持普通 ZIP32 的 store/raw-deflate。中央目录和本地头逐项一致，压缩数据、
// 描述符与目录必须连续覆盖整个文件；不扫描／执行 ZIP 内任何文件，不调用磁盘解压器。
static uint16_t U16(const uint8_t *p) { return (uint16_t)(p[0] | (uint16_t)p[1] << 8); }
static uint32_t U32(const uint8_t *p) { return (uint32_t)U16(p) | (uint32_t)U16(p + 2) << 16; }
static void Put16(NSMutableData *data, uint16_t value) {
    uint8_t bytes[] = {(uint8_t)value, (uint8_t)(value >> 8)}; [data appendBytes:bytes length:2];
}
static void Put32(NSMutableData *data, uint32_t value) { Put16(data, (uint16_t)value); Put16(data, (uint16_t)(value >> 16)); }
static BOOL Range(NSUInteger position, NSUInteger length, NSUInteger end) { return position <= end && length <= end - position; }

static BOOL ExtraFields(const uint8_t *p, NSUInteger length) {
    // 只接受无路径语义的时间戳和 uid/gid 元数据；所有权限均不带入导出。
    // ZIP64、Unicode 改名、旧 Unix 链接、加密和未知扩展一律拒绝。
    for (NSUInteger offset = 0; offset < length;) {
        if (!Range(offset, 4, length)) return NO;
        uint16_t type = U16(p + offset), size = U16(p + offset + 2); offset += 4;
        if (!Range(offset, size, length) || size > 64 || (type != 0x5455 && type != 0x7875 && type != 0x000a)) return NO;
        offset += size;
    }
    return YES;
}

static NSString *EntryName(NSData *raw, BOOL *directory, NSString **folder) {
    NSString *name = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
    if (!name.length) return nil;
    BOOL isDirectory = [name hasSuffix:@"/"];
    NSString *plain = isDirectory ? [name substringToIndex:name.length - 1] : name;
    NSArray<NSString *> *parts = [plain componentsSeparatedByString:@"/"];
    if (parts.count < 1 || parts.count > 2 || (isDirectory && parts.count != 1)) return nil;
    for (NSString *part in parts) if (!LPPackSafeComponent(part)) return nil;
    if (folder) *folder = (parts.count == 2 || isDirectory) ? parts[0] : @"";
    if (directory) *directory = isDirectory;
    return isDirectory ? plain : parts.lastObject;
}

static NSData *Inflate(const uint8_t *input, uint32_t compressed, uint32_t length, uint16_t method) {
    if (method == 0) return compressed == length ? [NSData dataWithBytes:input length:length] : nil;
    // 多留一字节只用于证明实际展开没有越过声明长度；不依赖压缩流自报的尺寸。
    NSMutableData *output = [NSMutableData dataWithLength:(NSUInteger)length + 1];
    z_stream stream = {0};
    if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) return nil;
    stream.next_in = (Bytef *)input; stream.avail_in = compressed;
    stream.next_out = output.mutableBytes; stream.avail_out = length + 1;
    int status = inflate(&stream, Z_FINISH);
    BOOL valid = status == Z_STREAM_END && stream.total_in == compressed && stream.total_out == length;
    inflateEnd(&stream);
    if (!valid) return nil;
    output.length = length;
    return output.copy;
}

NSDictionary<NSString *, NSData *> *LPPackReadZIP(NSData *bytes, NSError **error) {
    NSUInteger length = bytes.length;
    if (length < 22 || length > LPPackZIPLimit) { LPPackReject(error, LPPetPackInvalidZIP); return nil; }
    const uint8_t *p = bytes.bytes;
    NSUInteger end = NSNotFound, lowest = length > 22 + UINT16_MAX ? length - 22 - UINT16_MAX : 0;
    for (NSUInteger at = length - 22;; at--) {
        if (U32(p + at) == 0x06054b50 && U16(p + at + 20) == length - at - 22) { end = at; break; }
        if (at == lowest) break;
    }
    if (end == NSNotFound) { LPPackReject(error, LPPetPackInvalidZIP); return nil; }
    uint16_t entries = U16(p + end + 10);
    uint32_t directorySize = U32(p + end + 12), directoryOffset = U32(p + end + 16);
    if (U16(p + end + 4) || U16(p + end + 6) || U16(p + end + 8) != entries ||
        !entries || entries > LPPackFileLimit + 1 || !Range(directoryOffset, directorySize, end) ||
        (NSUInteger)directoryOffset + directorySize != end) {
        LPPackReject(error, LPPetPackInvalidZIP); return nil;
    }
    NSMutableDictionary *files = [NSMutableDictionary new];
    NSMutableSet *names = [NSMutableSet new];
    NSString *commonFolder = nil;
    BOOL sawDirectory = NO;
    NSUInteger cursor = directoryOffset, localCursor = 0, total = 0;
    for (NSUInteger index = 0; index < entries; index++) {
        if (!Range(cursor, 46, end) || U32(p + cursor) != 0x02014b50) goto invalid;
        const uint8_t *central = p + cursor;
        uint16_t flags = U16(central + 8), method = U16(central + 10);
        uint32_t crc = U32(central + 16), compressed = U32(central + 20), expanded = U32(central + 24);
        uint16_t nameLength = U16(central + 28), extraLength = U16(central + 30), commentLength = U16(central + 32);
        uint32_t local = U32(central + 42), attributes = U32(central + 38);
        if (U16(central + 6) > 20 || (flags & ~0x080e) || (method != 0 && method != 8) ||
            (method == 0 && (flags & 6)) || U16(central + 34) || !nameLength || nameLength > 258 ||
            !Range(cursor + 46, (NSUInteger)nameLength + extraLength + commentLength, end) || local != localCursor ||
            !ExtraFields(central + 46 + nameLength, extraLength)) goto invalid;
        NSData *rawName = [NSData dataWithBytes:central + 46 length:nameLength];
        BOOL isDirectory = NO; NSString *folder = nil;
        NSString *name = EntryName(rawName, &isDirectory, &folder);
        if (!name || (commonFolder && ![commonFolder isEqualToString:folder])) goto invalid;
        commonFolder = folder;
        NSString *folded = [[NSString alloc] initWithData:rawName encoding:NSUTF8StringEncoding].lowercaseString;
        if ([names containsObject:folded]) goto invalid;
        [names addObject:folded];
        mode_t mode = (mode_t)(attributes >> 16);
        if ((mode & 07000) || ((mode & S_IFMT) && (mode & S_IFMT) != (isDirectory ? S_IFDIR : S_IFREG)) ||
            ((attributes & 0x10) && !isDirectory)) goto invalid;
        if (isDirectory) {
            if (sawDirectory || expanded || compressed || crc || method != 0 || (flags & 8)) goto invalid;
            sawDirectory = YES;
        } else {
            if (!expanded || expanded > ([name isEqualToString:@"manifest.json"] ? LPPackManifestLimit : LPPackImageLimit) ||
                expanded > LPPackTotalLimit - total || files.count >= LPPackFileLimit) goto invalid;
            total += expanded;
        }
        if (!Range(local, 30, directoryOffset) || U32(p + local) != 0x04034b50) goto invalid;
        const uint8_t *header = p + local;
        uint16_t localName = U16(header + 26), localExtra = U16(header + 28);
        if (U16(header + 4) != U16(central + 6) || U16(header + 6) != flags || U16(header + 8) != method ||
            U16(header + 10) != U16(central + 12) || U16(header + 12) != U16(central + 14) || localName != nameLength ||
            !Range(local + 30, (NSUInteger)localName + localExtra, directoryOffset) ||
            memcmp(header + 30, rawName.bytes, nameLength) || !ExtraFields(header + 30 + localName, localExtra)) goto invalid;
        if (!(flags & 8)) {
            if (U32(header + 14) != crc || U32(header + 18) != compressed || U32(header + 22) != expanded) goto invalid;
        } else if ((U32(header + 14) && U32(header + 14) != crc) ||
                   (U32(header + 18) && U32(header + 18) != compressed) ||
                   (U32(header + 22) && U32(header + 22) != expanded)) goto invalid;
        NSUInteger dataStart = local + 30 + localName + localExtra;
        if (!Range(dataStart, compressed, directoryOffset)) goto invalid;
        localCursor = dataStart + compressed;
        if (flags & 8) {
            if (!Range(localCursor, 12, directoryOffset)) goto invalid;
            if (U32(p + localCursor) == 0x08074b50) {
                if (!Range(localCursor, 16, directoryOffset)) goto invalid;
                localCursor += 4;
            }
            if (U32(p + localCursor) != crc || U32(p + localCursor + 4) != compressed || U32(p + localCursor + 8) != expanded) goto invalid;
            localCursor += 12;
        }
        if (!isDirectory) {
            NSData *data = Inflate(p + dataStart, compressed, expanded, method);
            if (!data || (uint32_t)crc32(0, data.bytes, (uInt)data.length) != crc) goto invalid;
            files[name] = data;
        }
        cursor += 46 + (NSUInteger)nameLength + extraLength + commentLength;
    }
    if (cursor != end || localCursor != directoryOffset || !files.count) goto invalid;
    return files.copy;
invalid:
    LPPackReject(error, LPPetPackInvalidZIP); return nil;
}

NSData *LPPackWriteZIP(NSDictionary<NSString *, NSData *> *files, NSError **error) {
    NSMutableData *output = [NSMutableData new], *central = [NSMutableData new];
    NSUInteger total = 0;
    if (!files.count || files.count > LPPackFileLimit) goto invalid;
    for (NSString *name in [files.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSData *data = files[name], *rawName = [name dataUsingEncoding:NSUTF8StringEncoding];
        if (!LPPackSafeComponent(name) || !data.length || data.length > LPPackImageLimit || data.length > LPPackTotalLimit - total) goto invalid;
        total += data.length;
        uint32_t offset = (uint32_t)output.length, crc = (uint32_t)crc32(0, data.bytes, (uInt)data.length), size = (uint32_t)data.length;
        // 输出只使用 store、固定时间和 0644 普通文件，便于回读并丢弃原 ZIP 权限／注释。
        Put32(output, 0x04034b50); Put16(output, 20); Put16(output, 0x0800); Put16(output, 0);
        Put16(output, 0); Put16(output, 0x21); Put32(output, crc); Put32(output, size); Put32(output, size);
        Put16(output, (uint16_t)rawName.length); Put16(output, 0); [output appendData:rawName]; [output appendData:data];
        Put32(central, 0x02014b50); Put16(central, (3 << 8) | 20); Put16(central, 20); Put16(central, 0x0800); Put16(central, 0);
        Put16(central, 0); Put16(central, 0x21); Put32(central, crc); Put32(central, size); Put32(central, size);
        Put16(central, (uint16_t)rawName.length); Put16(central, 0); Put16(central, 0); Put16(central, 0); Put16(central, 0);
        Put32(central, (uint32_t)(S_IFREG | 0644) << 16); Put32(central, offset); [central appendData:rawName];
    }
    {
        uint32_t offset = (uint32_t)output.length;
        [output appendData:central]; Put32(output, 0x06054b50); Put16(output, 0); Put16(output, 0);
        Put16(output, (uint16_t)files.count); Put16(output, (uint16_t)files.count);
        Put32(output, (uint32_t)central.length); Put32(output, offset); Put16(output, 0);
        if (output.length > LPPackZIPLimit) goto invalid;
        return output.copy;
    }
invalid:
    LPPackReject(error, LPPetPackLimitExceeded); return nil;
}
