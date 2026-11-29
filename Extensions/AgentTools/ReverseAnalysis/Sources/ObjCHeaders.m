#import "ObjCMachO.h"
#import "ObjCTypeEncoding.h"

enum { RAObjCMaxHeader = 4 * 1024 * 1024, RAObjCMaxRecords = 100000 };
@interface RAObjCHeaders : NSObject
@property(nonatomic, strong) RAObjCMachO *image;
@property(nonatomic, strong) RAObjCTypeContext *types;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *protocols;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *protocolOrder;
@property(nonatomic, strong) NSMutableSet<NSNumber *> *protocolAddresses;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *classNames;
@property(nonatomic) NSUInteger records;
@property(nonatomic) NSUInteger methods;
@property(nonatomic) NSUInteger properties;
@property(nonatomic) NSUInteger memberBytes;
@property(nonatomic) NSUInteger headerBytes;
@property(nonatomic) BOOL categoryClassProperties;
@end
@implementation RAObjCHeaders
- (void)budget:(NSUInteger)count {
    if (count > RAObjCMaxRecords - _records) RAFail(@"resultTooLarge", @"ObjC 元数据成员总数超过 100000"); _records += count; [_image check];
}
- (NSString *)member:(NSString *)text {
    NSUInteger size = [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (size > RAObjCMaxHeader - _memberBytes) RAFail(@"resultTooLarge", @"ObjC 成员声明超过 4 MiB；不会静默截断");
    _memberBytes += size; return text;
}
- (NSString *)name:(NSString *)text {
    if (!RAObjCIdentifier(text)) RAObjCBad(@"名称不能安全表示为 Objective-C 标识符"); return text;
}
- (uint64_t)ro:(uint64_t)address {
    (void)[_image fileOffset:address length:40];
    uint64_t ro = [_image localPointer:RAObjCAdd(address, 32)] & ~7ULL;
    (void)[_image fileOffset:ro length:72]; return ro;
}
- (NSString *)className:(id)pointer {
    if ([pointer isKindOfClass:NSString.class]) {
        NSString *prefix = @"_OBJC_CLASS_$_";
        if (![pointer hasPrefix:prefix]) RAObjCBad(@"外部类引用没有 ObjC 类符号");
        NSString *name = [self name:[pointer substringFromIndex:prefix.length]]; [_types.classes addObject:name]; return name;
    }
    uint64_t address = [pointer unsignedLongLongValue]; if (!address) return nil;
    NSString *cached = _classNames[@(address)]; if (cached) return cached;
    NSString *name = [self name:[_image pointedString:[self ro:address] + 24]];
    _classNames[@(address)] = name; [_types.classes addObject:name]; return name;
}
- (uint64_t)relative:(uint64_t)field {
    uint64_t file = [_image fileOffset:field length:4]; int32_t delta = (int32_t)[_image u32:file];
    if (delta < 0) { uint64_t distance = (uint64_t)(-(int64_t)delta); if (distance > field) RAObjCBad(@"相对地址下溢"); return field - distance; }
    return RAObjCAdd(field, (uint32_t)delta);
}
- (NSArray<NSString *> *)methodsAt:(uint64_t)address classMethod:(BOOL)classMethod {
    if (!address) return @[];
    uint64_t file = [_image fileOffset:address length:8]; uint32_t flags = [_image u32:file], count = [_image u32:file + 4];
    BOOL small = (flags & 0x80000000u) != 0, direct = (flags & 0x40000000u) != 0;
    uint32_t stride = flags & 0xfffcu;
    if ((flags & 0x3fff0000u) || (!small && direct) || stride < (small ? 12u : 24u) || stride > 256) RAObjCBad(@"不支持该方法列表布局");
    [self budget:count]; (void)[_image fileOffset:address length:8 + (uint64_t)stride * count];
    NSMutableArray *members = [NSMutableArray array];
    for (uint32_t i = 0; i < count; i++) { @autoreleasepool {
        uint64_t item = RAObjCAdd(address, 8 + (uint64_t)i * stride); NSString *selector, *encoding;
        if (small) {
            uint64_t name = [self relative:item];
            selector = direct ? [_image string:name] : [_image pointedString:name];
            encoding = [_image string:[self relative:item + 4]];
        } else { selector = [_image pointedString:item]; encoding = [_image pointedString:item + 8]; }
        [members addObject:[self member:RAObjCMethod(selector, encoding, classMethod, _types)]]; _methods++;
    }}
    return [[NSOrderedSet orderedSetWithArray:[members sortedArrayUsingSelector:@selector(compare:)]] array];
}
- (NSArray<NSString *> *)propertiesAt:(uint64_t)address classProperty:(BOOL)classProperty {
    if (!address) return @[];
    uint64_t file = [_image fileOffset:address length:8]; uint32_t stride = [_image u32:file], count = [_image u32:file + 4];
    if (stride < 16 || stride > 256 || stride % 8) RAObjCBad(@"属性列表步长非法");
    [self budget:count]; (void)[_image fileOffset:address length:8 + (uint64_t)stride * count];
    NSMutableArray *members = [NSMutableArray array];
    for (uint32_t i = 0; i < count; i++) { @autoreleasepool {
        uint64_t item = address + 8 + (uint64_t)i * stride;
        [members addObject:[self member:RAObjCProperty([_image pointedString:item], [_image pointedString:item + 8], classProperty, _types)]]; _properties++;
    }}
    return [[NSOrderedSet orderedSetWithArray:[members sortedArrayUsingSelector:@selector(compare:)]] array];
}
- (NSArray<NSString *> *)protocolList:(uint64_t)address depth:(NSUInteger)depth {
    if (!address) return @[];
    uint64_t file = [_image fileOffset:address length:8], count = [_image u64:file];
    if (count > 4096 || depth >= 64) RAObjCBad(@"协议继承数量或深度超限");
    [self budget:(NSUInteger)count]; (void)[_image fileOffset:address length:8 + count * 8];
    NSMutableArray *names = [NSMutableArray array];
    for (uint64_t i = 0; i < count; i++) {
        NSString *name = [self protocol:[_image pointer:address + 8 + i * 8] depth:depth + 1];
        if (name && ![names containsObject:name]) [names addObject:name];
    }
    return [names sortedArrayUsingSelector:@selector(compare:)];
}
- (NSString *)protocol:(id)pointer depth:(NSUInteger)depth {
    if (depth >= 64) RAObjCBad(@"协议继承深度超过 64");
    if ([pointer isKindOfClass:NSString.class]) {
        NSString *prefix = @"_OBJC_PROTOCOL_$_";
        if (![pointer hasPrefix:prefix]) RAObjCBad(@"外部协议引用没有 ObjC 协议符号");
        NSString *name = [self name:[pointer substringFromIndex:prefix.length]]; [_types.protocols addObject:name];
        RAObjCWarning(_types.warnings, @"外部协议只保留名称；定义需由原依赖提供。"); return name;
    }
    uint64_t address = [pointer unsignedLongLongValue]; if (!address) RAObjCBad(@"协议指针为空");
    uint64_t file = [_image fileOffset:address length:72]; uint32_t size = [_image u32:file + 64];
    if (size < 72 || size > 4096) RAObjCBad(@"协议结构大小非法");
    (void)[_image fileOffset:address length:size]; NSString *name = [self name:[_image pointedString:address + 8]];
    [_types.protocols addObject:name];
    if ([_protocolAddresses containsObject:@(address)]) {
        if (!_protocols[name][@"methods"]) RAObjCBad(@"协议继承形成循环"); return name;
    }
    [_protocolAddresses addObject:@(address)];
    if (_protocols[name]) { RAObjCWarning(_types.warnings, @"同名协议出现多个定义，只导出首个。"); return name; }
    [self budget:1]; _protocols[name] = @{@"name": name};
    NSArray *adoption = [self protocolList:[_image localPointer:address + 16] depth:depth];
    NSMutableDictionary *record = [@{@"name": name, @"protocols": adoption,
        @"methods": [self methodsAt:[_image localPointer:address + 24] classMethod:NO],
        @"classMethods": [self methodsAt:[_image localPointer:address + 32] classMethod:YES],
        @"optionalMethods": [self methodsAt:[_image localPointer:address + 40] classMethod:NO],
        @"optionalClassMethods": [self methodsAt:[_image localPointer:address + 48] classMethod:YES],
        @"properties": [self propertiesAt:[_image localPointer:address + 56] classProperty:NO],
        @"classProperties": size >= 96 ? [self propertiesAt:[_image localPointer:address + 88] classProperty:YES] : @[]} mutableCopy];
    if ([record[@"properties"] count] || [record[@"classProperties"] count]) RAObjCWarning(_types.warnings, @"协议属性的必选／可选标记未被保留，属性集中列在 required 段；使用前需核对。");
    _protocols[name] = record; [_protocolOrder addObject:record]; return name;
}
- (NSDictionary *)classAt:(uint64_t)address {
    [self budget:1]; uint64_t ro = [self ro:address];
    NSString *name = [self className:@(address)], *parent = [self className:[_image pointer:address + 8]];
    uint64_t meta = [_image localPointer:address], metaRO = meta ? [self ro:meta] : 0;
    return @{@"name": name, @"super": parent ?: @"", @"protocols": [self protocolList:[_image localPointer:ro + 40] depth:0],
        @"methods": [self methodsAt:[_image localPointer:ro + 32] classMethod:NO],
        @"classMethods": metaRO ? [self methodsAt:[_image localPointer:metaRO + 32] classMethod:YES] : @[],
        @"properties": [self propertiesAt:[_image localPointer:ro + 64] classProperty:NO],
        @"classProperties": metaRO ? [self propertiesAt:[_image localPointer:metaRO + 64] classProperty:YES] : @[]};
}
- (NSDictionary *)categoryAt:(uint64_t)address {
    [self budget:1]; (void)[_image fileOffset:address length:_categoryClassProperties ? 56 : 48];
    NSString *className = [self className:[_image pointer:address + 8]]; if (!className) RAObjCBad(@"分类没有所属类");
    return @{@"name": [self name:[_image pointedString:address]], @"class": className,
        @"protocols": [self protocolList:[_image localPointer:address + 32] depth:0],
        @"methods": [self methodsAt:[_image localPointer:address + 16] classMethod:NO],
        @"classMethods": [self methodsAt:[_image localPointer:address + 24] classMethod:YES],
        @"properties": [self propertiesAt:[_image localPointer:address + 40] classProperty:NO],
        @"classProperties": _categoryClassProperties ? [self propertiesAt:[_image localPointer:address + 48] classProperty:YES] : @[]};
}
- (NSArray<NSNumber *> *)addresses:(NSSet<NSString *> *)names {
    NSMutableOrderedSet *out = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *section in _image.sections) if ([names containsObject:section[@"name"]]) {
        uint64_t size = [section[@"size"] unsignedLongLongValue], address = [section[@"vm"] unsignedLongLongValue];
        if (size % 8 || size / 8 > RAObjCMaxRecords) RAObjCBad(@"ObjC 指针节大小非法");
        for (uint64_t i = 0; i < size / 8; i++) {
            uint64_t pointer = [_image localPointer:address + i * 8]; if (!pointer) RAObjCBad(@"ObjC 定义节含空指针");
            [out addObject:@(pointer)];
            if (out.count > RAObjCMaxRecords) RAFail(@"resultTooLarge", @"ObjC 定义数量超限");
        }
    }
    return out.array;
}
- (NSString *)adoption:(NSArray<NSString *> *)names { return names.count ? [NSString stringWithFormat:@" <%@>", [names componentsJoinedByString:@", "]] : @""; }
- (void)append:(NSString *)text to:(NSMutableString *)header {
    NSUInteger size = [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (size > RAObjCMaxHeader - _headerBytes) RAFail(@"resultTooLarge", @"ObjC 头文件超过 4 MiB；不会静默截断");
    _headerBytes += size; [header appendString:text]; [_image check];
}
- (void)members:(NSDictionary *)record to:(NSMutableString *)header {
    for (NSString *kind in @[@"properties", @"classProperties", @"methods", @"classMethods"]) for (NSString *member in record[kind]) [self append:[member stringByAppendingString:@"\n"] to:header];
}
- (void)orderedClass:(NSDictionary *)record all:(NSDictionary *)classes seen:(NSMutableSet *)seen active:(NSMutableSet *)active result:(NSMutableArray *)ordered depth:(NSUInteger)depth {
    NSString *name = record[@"name"]; if ([seen containsObject:name]) return;
    if ([active containsObject:name] || depth >= 128) RAObjCBad(@"类继承形成循环或深度超限");
    [active addObject:name]; NSDictionary *parent = classes[record[@"super"]];
    if (parent) [self orderedClass:parent all:classes seen:seen active:active result:ordered depth:depth + 1];
    [active removeObject:name]; [seen addObject:name]; [ordered addObject:record];
}
- (NSDictionary *)dump:(NSString *)digest arch:(NSString *)arch {
    NSMutableDictionary *classes = [NSMutableDictionary dictionary]; NSMutableArray *categories = [NSMutableArray array];
    for (NSDictionary *section in _image.sections) if ([section[@"name"] isEqual:@"__objc_imageinfo"] && [section[@"size"] unsignedLongLongValue] >= 8) {
        uint64_t file = [section[@"offset"] unsignedLongLongValue];
        _categoryClassProperties = ([_image u32:file + 4] & 0x40) != 0;
    }
    for (NSNumber *address in [self addresses:[NSSet setWithArray:@[@"__objc_protolist"]]]) (void)[self protocol:address depth:0];
    for (NSNumber *address in [self addresses:[NSSet setWithArray:@[@"__objc_classlist", @"__objc_nlclslist"]]]) {
        NSDictionary *record = [self classAt:address.unsignedLongLongValue];
        if (classes[record[@"name"]]) RAObjCWarning(_types.warnings, @"同名类出现多个定义，只导出首个。"); else classes[record[@"name"]] = record;
    }
    for (NSNumber *address in [self addresses:[NSSet setWithArray:@[@"__objc_catlist", @"__objc_nlcatlist"]]]) [categories addObject:[self categoryAt:address.unsignedLongLongValue]];
    if (!classes.count && !categories.count && !_protocolOrder.count) RAObjCWarning(_types.warnings, @"未找到 ObjC 类、分类或协议定义；纯 Swift 类型不在本工具范围内。");
    NSMutableString *header = [NSMutableString stringWithFormat:@"/* 离线 ObjC 元数据声明；不是原始源码，也不保证原 ABI。\n * 样本 SHA-256：%@\n * 架构：%@\n * 未恢复 typedef、泛型、nullability、参数原名及实例变量布局。\n */\n#pragma once\n#import <Foundation/Foundation.h>\n\n", digest, arch];
    _headerBytes = [header lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (_types.classes.count) [self append:[NSString stringWithFormat:@"@class %@;\n", [[_types.classes.allObjects sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "]] to:header];
    if (_types.protocols.count) [self append:[NSString stringWithFormat:@"@protocol %@;\n", [[_types.protocols.allObjects sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "]] to:header];
    for (NSDictionary *record in _protocolOrder) {
        [self append:[NSString stringWithFormat:@"\n@protocol %@%@\n@required\n", record[@"name"], [self adoption:record[@"protocols"]]] to:header]; [self members:record to:header];
        if ([record[@"optionalMethods"] count] || [record[@"optionalClassMethods"] count]) {
            [self append:@"@optional\n" to:header];
            for (NSString *kind in @[@"optionalMethods", @"optionalClassMethods"]) for (NSString *member in record[kind]) [self append:[member stringByAppendingString:@"\n"] to:header];
        }
        [self append:@"@end\n" to:header];
    }
    NSMutableArray *ordered = [NSMutableArray array]; NSMutableSet *seen = [NSMutableSet set], *active = [NSMutableSet set];
    for (NSString *name in [classes.allKeys sortedArrayUsingSelector:@selector(compare:)]) [self orderedClass:classes[name] all:classes seen:seen active:active result:ordered depth:0];
    for (NSDictionary *record in ordered) {
        NSString *parent = [record[@"super"] length] ? [@" : " stringByAppendingString:record[@"super"]] : @"";
        [self append:[NSString stringWithFormat:@"\n@interface %@%@%@\n", record[@"name"], parent, [self adoption:record[@"protocols"]]] to:header];
        [self members:record to:header]; [self append:@"@end\n" to:header];
    }
    for (NSDictionary *record in categories) {
        [self append:[NSString stringWithFormat:@"\n@interface %@ (%@)%@\n", record[@"class"], record[@"name"], [self adoption:record[@"protocols"]]] to:header];
        [self members:record to:header]; [self append:@"@end\n" to:header];
    }
    if (_types.warnings.count) {
        [self append:@"\n/* 导出警告：\n" to:header];
        for (NSString *warning in _types.warnings) [self append:[NSString stringWithFormat:@" * %@\n", warning] to:header];
        [self append:@" */\n" to:header];
    }
    return @{@"header": header, @"data": @{@"classes": @(classes.count), @"categories": @(categories.count), @"protocols": @(_protocolOrder.count), @"methods": @(_methods), @"properties": @(_properties), @"warnings": _types.warnings, @"declarations_complete": _types.warnings.count == 0 ? @YES : @NO}};
}
@end

static NSDictionary *RADumpObjCHeaders(NSData *bytes, RACall *call, NSString *digest) {
    RAObjCHeaders *dump = [RAObjCHeaders new]; dump.image = [[RAObjCMachO alloc] initWithData:bytes call:call];
    dump.types = [RAObjCTypeContext new]; dump.protocols = [NSMutableDictionary dictionary]; dump.protocolOrder = [NSMutableArray array];
    dump.protocolAddresses = [NSMutableSet set]; dump.classNames = [NSMutableDictionary dictionary];
    return [dump dump:digest arch:call.arguments[@"arch"]];
}
