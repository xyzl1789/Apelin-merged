#import "ObjCMachO.h"
#include <mach-o/loader.h>

static void RAObjCBad(NSString *message) { RAFail(@"invalidArguments", [@"ObjC 元数据：" stringByAppendingString:message]); }
static uint64_t RAObjCAdd(uint64_t a, uint64_t b) {
    if (b > UINT64_MAX - a) RAObjCBad(@"地址加法溢出"); return a + b;
}
@implementation RAObjCMachO {
    NSData *_bytes;
    RACall *_call;
    NSArray<NSDictionary *> *_segments;
    NSMutableDictionary<NSNumber *, id> *_fixups;
    uint64_t _imageBase;
    NSUInteger _steps;
}
- (void)check { if ((++_steps & 127) == 0) [_call check]; }
- (void)range:(uint64_t)offset length:(uint64_t)length {
    [self check]; if (offset > _bytes.length || length > _bytes.length - offset) RAObjCBad(@"文件范围越界");
}
- (uint16_t)u16:(uint64_t)offset { [self range:offset length:2]; uint16_t n; memcpy(&n, (const char *)_bytes.bytes + offset, 2); return n; }
- (uint32_t)u32:(uint64_t)offset { [self range:offset length:4]; uint32_t n; memcpy(&n, (const char *)_bytes.bytes + offset, 4); return n; }
- (uint64_t)u64:(uint64_t)offset { [self range:offset length:8]; uint64_t n; memcpy(&n, (const char *)_bytes.bytes + offset, 8); return n; }
- (NSString *)cstring:(uint64_t)offset end:(uint64_t)end {
    [self range:offset length:1]; if (end > _bytes.length || end <= offset) RAObjCBad(@"字符串范围非法");
    const char *start = (const char *)_bytes.bytes + offset;
    const char *zero = memchr(start, 0, (size_t)MIN(end - offset, 4097));
    if (!zero) RAObjCBad(@"字符串未终止或超过 4096 字节");
    NSString *text = [[NSString alloc] initWithBytes:start length:(NSUInteger)(zero - start) encoding:NSUTF8StringEncoding];
    if (!text) RAObjCBad(@"字符串不是有效 UTF-8"); return text;
}
- (uint64_t)fileOffset:(uint64_t)address length:(uint64_t)length {
    [self check];
    for (NSDictionary *segment in _segments) {
        uint64_t vm = [segment[@"vm"] unsignedLongLongValue], size = [segment[@"filesize"] unsignedLongLongValue];
        if (address >= vm && address - vm < size && length <= size - (address - vm)) return [segment[@"file"] unsignedLongLongValue] + address - vm;
    }
    RAObjCBad(@"静态地址未映射到文件内容（不支持共享缓存或运行时镜像）"); return 0;
}
- (id)pointer:(uint64_t)address {
    uint64_t offset = [self fileOffset:address length:8]; id value = _fixups[@(offset)];
    if (value == NSNull.null) RAObjCBad(@"带非零加数的元数据外部引用不受支持");
    return value ?: @([self u64:offset]);
}
- (uint64_t)localPointer:(uint64_t)address {
    id pointer = [self pointer:address]; if (![pointer isKindOfClass:NSNumber.class]) RAObjCBad(@"需要本地定义的元数据引用到了外部符号");
    return [pointer unsignedLongLongValue];
}
- (NSString *)string:(uint64_t)address {
    uint64_t offset = [self fileOffset:address length:1];
    for (NSDictionary *segment in _segments) {
        uint64_t file = [segment[@"file"] unsignedLongLongValue], size = [segment[@"filesize"] unsignedLongLongValue];
        if (offset >= file && offset - file < size) return [self cstring:offset end:file + size];
    }
    RAObjCBad(@"字符串地址未映射"); return nil;
}
- (NSString *)pointedString:(uint64_t)address { return [self string:[self localPointer:address]]; }
- (void)fixup:(uint64_t)file value:(id)value {
    if (_fixups.count >= 500000) RAFail(@"resultTooLarge", @"ObjC 重定位数量超过 500000");
    if (_fixups[@(file)]) RAObjCBad(@"重定位位置重复"); _fixups[@(file)] = value;
}
- (uint64_t)uleb:(uint64_t *)cursor end:(uint64_t)end signed:(BOOL)isSigned {
    uint64_t value = 0; unsigned shift = 0; uint8_t byte;
    do {
        if (*cursor >= end || shift >= 64) RAObjCBad(@"LEB128 越界");
        byte = ((const uint8_t *)_bytes.bytes)[(*cursor)++];
        if (shift == 63 && (byte & 0x7e) != (isSigned && (byte & 1) ? 0x7e : 0)) RAObjCBad(@"LEB128 溢出");
        value |= (uint64_t)(byte & 0x7f) << shift; shift += 7;
    } while (byte & 0x80);
    if (isSigned && shift < 64 && (byte & 0x40)) value |= UINT64_MAX << shift;
    return value;
}
- (void)bindStream:(uint64_t)offset size:(uint64_t)size lazy:(BOOL)lazy {
    [self range:offset length:size]; uint64_t cursor = offset, end = offset + size, location = 0;
    NSUInteger segmentIndex = NSNotFound; NSString *symbol = nil; uint64_t addend = 0; unsigned type = 1;
    while (cursor < end) {
        [self check]; uint8_t byte = ((const uint8_t *)_bytes.bytes)[cursor++], op = byte & 0xf0, immediate = byte & 15;
        uint64_t count = 0, skip = 0;
        switch (op) {
            case 0x00: if (!lazy) return; segmentIndex = NSNotFound; location = addend = 0; symbol = nil; type = 1; continue;
            case 0x10: case 0x30: continue;
            case 0x20: (void)[self uleb:&cursor end:end signed:NO]; continue;
            case 0x40: symbol = [self cstring:cursor end:end]; cursor += [symbol lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + 1; continue;
            case 0x50: type = immediate; continue;
            case 0x60: addend = [self uleb:&cursor end:end signed:YES]; continue;
            case 0x70: segmentIndex = immediate; location = [self uleb:&cursor end:end signed:NO]; continue;
            /* 经典绑定流会把向后移动编码为 uint64 补码；dyld 在段内按模加法推进。
             * 真正解引用前仍用 filesz 检查位置，不能把该规则用于普通静态地址。 */
            case 0x80: location += [self uleb:&cursor end:end signed:NO]; continue;
            case 0x90: count = 1; break;
            case 0xa0: count = 1; skip = [self uleb:&cursor end:end signed:NO]; break;
            case 0xb0: count = 1; skip = immediate * 8; break;
            case 0xc0: count = [self uleb:&cursor end:end signed:NO]; skip = [self uleb:&cursor end:end signed:NO]; break;
            default: RAObjCBad(@"不支持该经典绑定操作（含 threaded bind）");
        }
        if (count > 500000 || segmentIndex >= _segments.count || !symbol.length || type != 1) RAObjCBad(@"绑定状态或数量非法");
        NSDictionary *segment = _segments[segmentIndex]; uint64_t fileSize = [segment[@"filesize"] unsignedLongLongValue], file = [segment[@"file"] unsignedLongLongValue];
        for (uint64_t i = 0; i < count; i++) {
            if (location > fileSize || fileSize - location < 8) RAObjCBad(@"绑定位置越过段范围");
            [self fixup:file + location value:addend ? NSNull.null : symbol];
            location += 8; location += skip; [self check];
        }
    }
}
- (void)chain:(uint64_t)file pageEnd:(uint64_t)pageEnd format:(uint16_t)format imports:(NSArray *)imports {
    for (;;) {
        [self check]; if (file > pageEnd || pageEnd - file < 8) RAObjCBad(@"重定位链越过页面或段范围");
        uint64_t raw = [self u64:file], target, next, ordinal = 0, addend = 0; BOOL bind;
        unsigned stride;
        if (format == 2 || format == 6) {
            stride = 4; next = (raw >> 51) & 0xfff; bind = (raw >> 63) != 0;
            target = raw & 0xfffffffffULL;
            if (bind) { ordinal = raw & 0xffffff; addend = (raw >> 24) & 0xff; }
            else { if (format == 6) target = RAObjCAdd(_imageBase, target); target |= ((raw >> 36) & 0xff) << 56; }
        } else {
            stride = 8; next = (raw >> 51) & 0x7ff; bind = ((raw >> 62) & 1) != 0; BOOL authenticated = (raw >> 63) != 0;
            target = authenticated ? (raw & 0xffffffffULL) : (raw & 0x7ffffffffffULL);
            if (bind) {
                ordinal = raw & (format == 12 ? 0xffffff : 0xffff);
                addend = authenticated ? 0 : ((raw >> 32) & 0x7ffff);
            } else {
                if (authenticated || format == 9 || format == 12) target = RAObjCAdd(_imageBase, target);
                if (!authenticated) target |= ((raw >> 43) & 0xff) << 56;
            }
        }
        id value = @(target);
        if (bind) { if (ordinal >= imports.count) RAObjCBad(@"导入序号越界"); value = addend ? NSNull.null : imports[(NSUInteger)ordinal]; }
        [self fixup:file value:value]; if (!next) break; file = RAObjCAdd(file, next * stride);
    }
}
- (void)chained:(uint64_t)offset size:(uint64_t)size {
    [self range:offset length:size]; if (size < 28 || [self u32:offset] || [self u32:offset + 24]) RAObjCBad(@"不支持该链式重定位版本或压缩符号表");
    uint64_t end = offset + size, starts = RAObjCAdd(offset, [self u32:offset + 4]), importsOffset = RAObjCAdd(offset, [self u32:offset + 8]), symbols = RAObjCAdd(offset, [self u32:offset + 12]);
    uint32_t count = [self u32:offset + 16], format = [self u32:offset + 20]; unsigned entry = format == 1 ? 4 : format == 2 ? 8 : format == 3 ? 16 : 0;
    if (!entry || count > 100000 || importsOffset > end || (uint64_t)count * entry > end - importsOffset || symbols > end || starts > end || end - starts < 4) RAObjCBad(@"链式重定位表越界");
    NSMutableArray *imports = [NSMutableArray array];
    for (uint32_t i = 0; i < count; i++) {
        uint64_t item = importsOffset + (uint64_t)i * entry;
        uint64_t name = format == 3 ? [self u64:item] >> 32 : [self u32:item] >> 9;
        uint64_t addend = format == 1 ? 0 : format == 2 ? [self u32:item + 4] : [self u64:item + 8];
        [imports addObject:addend ? NSNull.null : [self cstring:RAObjCAdd(symbols, name) end:end]];
    }
    uint32_t segments = [self u32:starts];
    if (segments > _segments.count || (uint64_t)segments * 4 > end - starts - 4) RAObjCBad(@"链式重定位段表越界");
    for (uint32_t i = 0; i < segments; i++) {
        uint32_t relative = [self u32:starts + 4 + i * 4]; if (!relative) continue;
        uint64_t info = RAObjCAdd(starts, relative);
        if (info > end || end - info < 22) RAObjCBad(@"重定位段头越界");
        uint32_t infoSize = [self u32:info]; uint16_t pageSize = [self u16:info + 4], pointerFormat = [self u16:info + 6], pages = [self u16:info + 20];
        if (infoSize < 22 || infoSize > end - info || (uint64_t)pages * 2 > infoSize - 22 || (pageSize != 4096 && pageSize != 16384)) RAObjCBad(@"重定位页面表非法");
        if (!(pointerFormat == 1 || pointerFormat == 2 || pointerFormat == 6 || pointerFormat == 9 || pointerFormat == 12)) RAObjCBad(@"不支持该链式指针格式");
        NSDictionary *segment = _segments[i]; uint64_t vm = [segment[@"vm"] unsignedLongLongValue], file = [segment[@"file"] unsignedLongLongValue], fileSize = [segment[@"filesize"] unsignedLongLongValue];
        if (vm < _imageBase || [self u64:info + 8] != vm - _imageBase || (uint64_t)pages * pageSize > RAObjCAdd([segment[@"vmsize"] unsignedLongLongValue], pageSize - 1)) RAObjCBad(@"重定位段地址不符");
        for (uint32_t page = 0; page < pages; page++) {
            uint16_t start = [self u16:info + 22 + page * 2]; if (start == 0xffff) continue;
            uint64_t pageOffset = (uint64_t)page * pageSize; if (pageOffset >= fileSize) RAObjCBad(@"重定位页面无文件内容");
            uint64_t pageEnd = file + MIN(fileSize, pageOffset + pageSize);
            if (!(start & 0x8000)) {
                if (start >= pageSize) RAObjCBad(@"重定位链起点越界");
                [self chain:file + pageOffset + start pageEnd:pageEnd format:pointerFormat imports:imports];
            } else {
                uint32_t index = start & 0x7fff;
                for (;;) {
                    if ((uint64_t)22 + index * 2 + 2 > infoSize) RAObjCBad(@"多起点重定位链越界");
                    uint16_t value = [self u16:info + 22 + index * 2]; index++;
                    if ((value & 0x7fff) >= pageSize) RAObjCBad(@"重定位链起点越界");
                    [self chain:file + pageOffset + (value & 0x7fff) pageEnd:pageEnd format:pointerFormat imports:imports];
                    if (value & 0x8000) break;
                }
            }
        }
    }
}
- (instancetype)initWithData:(NSData *)data call:(RACall *)call {
    if (!(self = [super init])) return nil;
    _bytes = data; _call = call; _fixups = [NSMutableDictionary dictionary];
    NSMutableArray *segments = [NSMutableArray array], *sections = [NSMutableArray array], *bindings = [NSMutableArray array];
    uint64_t chainedOffset = 0, chainedSize = 0; BOOL hasChained = NO, foundBase = NO;
    uint32_t commands = [self u32:16]; uint64_t commandEnd = RAObjCAdd(32, [self u32:20]), cursor = 32;
    if ([self u32:0] != MH_MAGIC_64 || [self u32:4] != CPU_TYPE_ARM64 || commandEnd > data.length || commands > 4096) RAObjCBad(@"Mach-O 头非法");
    for (uint32_t i = 0; i < commands; i++) {
        if (cursor > commandEnd || commandEnd - cursor < 8) RAObjCBad(@"命令区不完整");
        uint32_t command = [self u32:cursor], length = [self u32:cursor + 4];
        if (length < 8 || length % 8 || length > commandEnd - cursor) RAObjCBad(@"命令长度非法");
        if (command == LC_SEGMENT_64) {
            if (length < 72 || segments.count >= 128) RAObjCBad(@"段命令非法或数量超限");
            uint64_t vm = [self u64:cursor + 24], vmSize = [self u64:cursor + 32], file = [self u64:cursor + 40], fileSize = [self u64:cursor + 48]; uint32_t count = [self u32:cursor + 64];
            if (fileSize > vmSize || count > 4096 || (uint64_t)72 + count * 80 != length) RAObjCBad(@"段或节数量非法");
            [self range:file length:fileSize]; (void)RAObjCAdd(vm, vmSize);
            for (NSDictionary *previous in segments) {
                uint64_t pvm = [previous[@"vm"] unsignedLongLongValue], psz = [previous[@"vmsize"] unsignedLongLongValue];
                if (vmSize && psz && vm < pvm + psz && pvm < vm + vmSize) RAObjCBad(@"虚拟段范围重叠");
                uint64_t pf = [previous[@"file"] unsignedLongLongValue], pfs = [previous[@"filesize"] unsignedLongLongValue];
                if (fileSize && pfs && file < pf + pfs && pf < file + fileSize) RAObjCBad(@"文件段范围重叠");
            }
            if (!file && fileSize >= commandEnd) { if (foundBase) RAObjCBad(@"镜像基址不唯一"); _imageBase = vm; foundBase = YES; }
            [segments addObject:@{@"vm": @(vm), @"vmsize": @(vmSize), @"file": @(file), @"filesize": @(fileSize)}];
            for (uint32_t j = 0; j < count; j++) {
                uint64_t item = cursor + 72 + j * 80;
                char name[17] = {0}; memcpy(name, (const char *)data.bytes + item, 16);
                NSString *text = [[NSString alloc] initWithBytes:name length:strnlen(name, 16) encoding:NSASCIIStringEncoding];
                if (![text hasPrefix:@"__objc_"]) continue;
                uint64_t address = [self u64:item + 32], size = [self u64:item + 40], offset = [self u32:item + 48];
                if (address < vm || address - vm > fileSize || size > fileSize - (address - vm) || offset != file + address - vm) RAObjCBad(@"ObjC 节映射越界");
                [sections addObject:@{@"name": text, @"vm": @(address), @"size": @(size), @"offset": @(offset)}];
            }
        } else if (command == LC_DYLD_CHAINED_FIXUPS) {
            if (length != 16 || hasChained) RAObjCBad(@"链式重定位命令非法");
            hasChained = YES; chainedOffset = [self u32:cursor + 8]; chainedSize = [self u32:cursor + 12];
        } else if (command == LC_DYLD_INFO || command == LC_DYLD_INFO_ONLY) {
            if (length != 48) RAObjCBad(@"经典重定位命令非法");
            for (unsigned j = 0; j < 3; j++) [bindings addObject:@{@"offset": @([self u32:cursor + 16 + j * 8]), @"size": @([self u32:cursor + 20 + j * 8]), @"lazy": @(j == 2)}];
        } else if (command == LC_ENCRYPTION_INFO || command == LC_ENCRYPTION_INFO_64) {
            if (length < 20 || [self u32:cursor + 16]) RAObjCBad(@"不接受加密镜像");
        }
        cursor += length;
    }
    if (cursor != commandEnd || !foundBase) RAObjCBad(@"命令计数或镜像基址非法");
    _segments = segments; _sections = sections;
    if (hasChained) [self chained:chainedOffset size:chainedSize];
    else for (NSDictionary *stream in bindings) [self bindStream:[stream[@"offset"] unsignedLongLongValue] size:[stream[@"size"] unsignedLongLongValue] lazy:[stream[@"lazy"] boolValue]];
    [_call check]; return self;
}
@end
