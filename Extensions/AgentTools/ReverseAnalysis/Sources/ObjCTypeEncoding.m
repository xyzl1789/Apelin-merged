#import "ObjCTypeEncoding.h"

BOOL RAObjCIdentifier(NSString *text) {
    if (!text.length || text.length > 512) return NO;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || (i && c >= '0' && c <= '9'))) return NO;
    }
    return YES;
}
void RAObjCWarning(NSMutableArray<NSString *> *warnings, NSString *text) {
    if ([warnings containsObject:text] || warnings.count >= 64) return;
    [warnings addObject:warnings.count == 63 ? @"其余警告已合并；导出不是原始源码。" : text];
}
@implementation RAObjCTypeContext
- (instancetype)init {
    if ((self = [super init])) { _warnings = [NSMutableArray array]; _classes = [NSMutableSet set]; _protocols = [NSMutableSet set]; }
    return self;
}
@end

@interface RAObjCTypeNode : NSObject
@property(nonatomic, copy) NSString *base;
@property(nonatomic, strong) RAObjCTypeNode *child;
@property(nonatomic) char kind;
@property(nonatomic) NSUInteger count;
- (NSString *)declaration:(NSString *)name;
@end
@implementation RAObjCTypeNode
- (NSString *)declaration:(NSString *)name {
    if (_kind == '^') {
        NSString *pointer = [@"*" stringByAppendingString:name];
        if (_child.kind == '[') pointer = [NSString stringWithFormat:@"(%@)", pointer];
        return [_child declaration:pointer];
    }
    if (_kind == '[') return [_child declaration:[NSString stringWithFormat:@"%@[%lu]", name, (unsigned long)_count]];
    if (_kind == 'b') return [NSString stringWithFormat:@"unsigned long long %@ : %lu", name, (unsigned long)_count];
    return name.length ? [NSString stringWithFormat:@"%@ %@", _base, name] : _base;
}
@end

@interface RAObjCEncodingReader : NSObject
@property(nonatomic, copy) NSString *text;
@property(nonatomic) NSUInteger cursor;
@property(nonatomic) NSUInteger nodes;
@property(nonatomic, strong) RAObjCTypeContext *context;
- (RAObjCTypeNode *)type:(NSUInteger)depth;
- (void)offset;
@end
@implementation RAObjCEncodingReader
- (unichar)peek { return _cursor < _text.length ? [_text characterAtIndex:_cursor] : 0; }
- (void)bad { @throw [NSException exceptionWithName:@"RAObjCEncoding" reason:@"类型编码不完整或超出限额" userInfo:nil]; }
- (NSString *)quoted {
    if ([self peek] != '"') [self bad];
    NSUInteger start = ++_cursor;
    while ([self peek] && [self peek] != '"') _cursor++;
    if (![self peek]) [self bad];
    NSString *value = [_text substringWithRange:NSMakeRange(start, _cursor - start)]; _cursor++;
    return value;
}
- (NSUInteger)number {
    NSUInteger number = 0, start = _cursor;
    while ([self peek] >= '0' && [self peek] <= '9') {
        NSUInteger digit = [self peek] - '0';
        if (number > (1048576 - digit) / 10) [self bad];
        number = number * 10 + digit; _cursor++;
    }
    if (_cursor == start) [self bad];
    return number;
}
- (void)offset {
    if ([self peek] == '+' || [self peek] == '-') _cursor++;
    while ([self peek] >= '0' && [self peek] <= '9') _cursor++;
}
- (RAObjCTypeNode *)type:(NSUInteger)depth {
    if (depth >= 32 || ++_nodes > 512 || ![self peek]) [self bad];
    BOOL constant = NO;
    while ([self peek] && strchr("rnNoORV", [self peek])) { if ([self peek] == 'r') constant = YES; _cursor++; }
    unichar code = [self peek]; if (!code) [self bad]; _cursor++;
    RAObjCTypeNode *node = [RAObjCTypeNode new];
    NSDictionary *primitives = @{@"c": @"char", @"i": @"int", @"s": @"short", @"l": @"long", @"q": @"long long", @"C": @"unsigned char", @"I": @"unsigned int", @"S": @"unsigned short", @"L": @"unsigned long", @"Q": @"unsigned long long", @"f": @"float", @"d": @"double", @"D": @"long double", @"B": @"BOOL", @"v": @"void", @"*": @"char *", @"#": @"Class", @":": @"SEL"};
    node.base = primitives[[NSString stringWithCharacters:&code length:1]];
    if (node.base) { if (constant) node.base = [@"const " stringByAppendingString:node.base]; return node; }
    if (code == '@') {
        node.base = @"id";
        if ([self peek] == '?') { _cursor++; RAObjCWarning(_context.warnings, @"Block 编码未携带调用签名，已用 id 占位。"); }
        else if ([self peek] == '"') {
            NSString *object = [self quoted]; NSRange angle = [object rangeOfString:@"<"];
            NSString *className = angle.location == NSNotFound ? object : [object substringToIndex:angle.location];
            NSMutableArray *protocols = [NSMutableArray array]; NSUInteger cursor = className.length;
            while (cursor < object.length) {
                if ([object characterAtIndex:cursor] != '<') [self bad];
                NSRange end = [object rangeOfString:@">" options:0 range:NSMakeRange(cursor + 1, object.length - cursor - 1)];
                if (end.location == NSNotFound) [self bad];
                NSString *protocol = [object substringWithRange:NSMakeRange(cursor + 1, end.location - cursor - 1)];
                if (!RAObjCIdentifier(protocol)) [self bad];
                [protocols addObject:protocol]; [_context.protocols addObject:protocol]; cursor = end.location + 1;
            }
            if (className.length) { if (!RAObjCIdentifier(className)) [self bad]; [_context.classes addObject:className]; }
            NSString *adoption = protocols.count ? [NSString stringWithFormat:@"<%@>", [protocols componentsJoinedByString:@", "]] : @"";
            node.base = className.length ? [NSString stringWithFormat:@"%@%@ *", className, adoption] : [@"id" stringByAppendingString:adoption];
        }
        return node;
    }
    if (code == '^') {
        node.kind = '^'; node.child = [self type:depth + 1];
        if (constant) {
            RAObjCTypeNode *pointee = node.child;
            while (pointee.child) pointee = pointee.child;
            if (pointee.base && ![pointee.base hasPrefix:@"const "]) pointee.base = [@"const " stringByAppendingString:pointee.base];
        }
        return node;
    }
    if (code == '[') {
        node.kind = '['; node.count = [self number]; if (!node.count) [self bad]; node.child = [self type:depth + 1];
        if ([self peek] != ']') [self bad]; _cursor++; return node;
    }
    if (code == 'b') { node.kind = 'b'; node.count = [self number]; if (node.count > 64) [self bad]; return node; }
    if (code == '{' || code == '(') {
        unichar end = code == '{' ? '}' : ')'; NSUInteger start = _cursor;
        while ([self peek] && [self peek] != '=' && [self peek] != end) _cursor++;
        NSString *tag = [_text substringWithRange:NSMakeRange(start, _cursor - start)];
        NSString *kind = code == '{' ? @"struct" : @"union";
        if ([self peek] == end) {
            _cursor++;
            if (!RAObjCIdentifier(tag)) [self bad];
            node.base = [NSString stringWithFormat:@"%@ %@", kind, tag];
            RAObjCWarning(_context.warnings, @"不透明结构体／联合体只有名称，定义需由调用方补充。"); return node;
        }
        if ([self peek] != '=') [self bad]; _cursor++;
        NSMutableArray *fields = [NSMutableArray array];
        while ([self peek] && [self peek] != end) {
            if (fields.count >= 128) [self bad];
            NSString *name = [self peek] == '"' ? [self quoted] : nil;
            if (!RAObjCIdentifier(name)) name = [NSString stringWithFormat:@"field%lu", (unsigned long)fields.count];
            RAObjCTypeNode *field = [self type:depth + 1];
            [fields addObject:[[field declaration:name] stringByAppendingString:@";"]];
        }
        if ([self peek] != end || !fields.count) [self bad]; _cursor++;
        node.base = [NSString stringWithFormat:@"%@ { %@ }", kind, [fields componentsJoinedByString:@" "]];
        RAObjCWarning(_context.warnings, @"聚合类型按编码展开为匿名声明；原 typedef 与缺失字段名不能恢复。"); return node;
    }
    [self bad]; return nil;
}
@end

static RAObjCEncodingReader *RAEncoding(NSString *text, RAObjCTypeContext *context) {
    if (!text.length || text.length > 4096) @throw [NSException exceptionWithName:@"RAObjCEncoding" reason:@"类型编码长度非法" userInfo:nil];
    RAObjCEncodingReader *reader = [RAObjCEncodingReader new]; reader.text = text; reader.context = context; return reader;
}
NSString *RAObjCType(NSString *encoding, NSString *name, RAObjCTypeContext *context) {
    @try {
        RAObjCEncodingReader *reader = RAEncoding(encoding, context); RAObjCTypeNode *node = [reader type:0];
        if (reader.cursor != encoding.length) [reader bad];
        return [node declaration:name ?: @""];
    } @catch (NSException *error) {
        if (![error.name isEqual:@"RAObjCEncoding"]) @throw;
        RAObjCWarning(context.warnings, @"无法完整解释的类型已用 void * 占位，不保证原 ABI。");
        return name.length ? [@"void * " stringByAppendingString:name] : @"void *";
    }
}
static BOOL RASelector(NSString *selector, NSUInteger *arity) {
    NSArray *parts = [selector componentsSeparatedByString:@":"];
    if (parts.count > 129 || !selector.length) return NO;
    *arity = parts.count - 1;
    if (*arity && ![parts.lastObject isEqual:@""]) return NO;
    for (NSUInteger i = 0; i < parts.count - (*arity ? 1 : 0); i++) if (!RAObjCIdentifier(parts[i])) return NO;
    return YES;
}
NSString *RAObjCMethod(NSString *selector, NSString *encoding, BOOL classMethod, RAObjCTypeContext *context) {
    @try {
        NSUInteger arity = 0; if (!RASelector(selector, &arity)) @throw [NSException exceptionWithName:@"RAObjCEncoding" reason:@"非法选择子" userInfo:nil];
        RAObjCEncodingReader *reader = RAEncoding(encoding, context); NSMutableArray<RAObjCTypeNode *> *types = [NSMutableArray array];
        while (reader.cursor < encoding.length) { if (types.count >= 131) [reader bad]; [types addObject:[reader type:0]]; [reader offset]; }
        if (types.count != arity + 3 || ![@[@"id", @"Class"] containsObject:types[1].base ?: @""] || ![types[2].base isEqual:@"SEL"]) [reader bad];
        NSMutableString *line = [NSMutableString stringWithFormat:@"%c (%@)", classMethod ? '+' : '-', [types[0] declaration:@""]];
        if (!arity) [line appendString:selector];
        else {
            NSArray *parts = [selector componentsSeparatedByString:@":"];
            for (NSUInteger i = 0; i < arity; i++) [line appendFormat:@"%@%@:(%@)arg%lu", i ? @" " : @"", parts[i], [types[i + 3] declaration:@""], (unsigned long)i];
        }
        [line appendString:@";"]; return line;
    } @catch (NSException *error) {
        if (![error.name isEqual:@"RAObjCEncoding"]) @throw;
        RAObjCWarning(context.warnings, @"选择子与类型编码不匹配的成员已省略，不伪造方法签名。");
        return @"/* 已省略无法安全恢复签名的方法。 */";
    }
}
NSString *RAObjCProperty(NSString *name, NSString *attributes, BOOL classProperty, RAObjCTypeContext *context) {
    if (!RAObjCIdentifier(name) || !attributes.length || attributes.length > 4096 || ![attributes hasPrefix:@"T"]) {
        RAObjCWarning(context.warnings, @"非法属性名或属性编码已省略。"); return @"/* 已省略无法安全恢复的属性。 */";
    }
    NSArray *parts = [attributes componentsSeparatedByString:@","]; NSString *encoding = [parts[0] substringFromIndex:1];
    NSMutableArray *flags = [NSMutableArray array]; if (classProperty) [flags addObject:@"class"];
    for (NSUInteger i = 1; i < parts.count; i++) {
        NSString *flag = parts[i]; NSDictionary *known = @{@"R": @"readonly", @"C": @"copy", @"&": @"strong", @"N": @"nonatomic", @"W": @"weak"};
        if (known[flag]) { if (![flags containsObject:known[flag]]) [flags addObject:known[flag]]; }
        else if ([flag hasPrefix:@"G"] || [flag hasPrefix:@"S"]) {
            NSString *selector = [flag substringFromIndex:1]; NSUInteger arity;
            if (!RASelector(selector, &arity) || arity != ([flag hasPrefix:@"S"] ? 1u : 0u)) {
                RAObjCWarning(context.warnings, @"非法属性访问器已省略。"); return @"/* 已省略无法安全恢复的属性。 */";
            }
            [flags addObject:[NSString stringWithFormat:@"%@=%@", [flag hasPrefix:@"S"] ? @"setter" : @"getter", selector]];
        } else if (![flag hasPrefix:@"V"] && ![flag isEqual:@"D"]) RAObjCWarning(context.warnings, @"部分属性修饰未恢复，请核对原类型编码。");
    }
    NSString *modifiers = flags.count ? [NSString stringWithFormat:@" (%@)", [flags componentsJoinedByString:@", "]] : @"";
    return [NSString stringWithFormat:@"@property%@ %@;", modifiers, RAObjCType(encoding, name, context)];
}
