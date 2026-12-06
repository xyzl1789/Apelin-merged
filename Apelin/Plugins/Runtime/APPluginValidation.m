// SPDX-License-Identifier: MIT
#import "APPluginInternal.h"
#import "../Storage/APPluginArchive.h"
#import <CommonCrypto/CommonDigest.h>
#import <math.h>

NSErrorDomain const APPluginErrorDomain = @"com.xyzl.apelin.plugin-core";
BOOL APPluginNativeOperation(NSString *operation) {
    return [@[@"requestGrant", @"query", @"tree", @"layerTree", @"create", @"set", @"add", @"remove", @"constrain", @"animate",
              @"subscribe", @"unsubscribe", @"invoke", @"hook", @"unhook", @"release", @"restore", @"events"] containsObject:operation];
}
BOOL APPluginReject(NSError **error, APPluginError code) {
    if (error) {
        NSString *message;
        switch (code) {
            case APPluginInvalidManifest: message = @"插件清单无效、能力不受支持或贡献声明与权限不一致。"; break;
            case APPluginInvalidSource: message = @"插件入口必须是有效且无 NUL 的固定 UTF-8 脚本。"; break;
            case APPluginLimitExceeded: message = @"插件超过脚本、清单、JSON、工具或钩子的数量上限。"; break;
            case APPluginAuthorizationRequired: message = @"未显式启用并授权本次脚本摘要及能力，插件没有执行。"; break;
            case APPluginUnavailable: message = @"本系统缺少可用的 JavaScript 执行预算接口，已拒绝执行插件。"; break;
            case APPluginNotRunning: message = @"插件未启动、已经启动过或已经停止。"; break;
            case APPluginRevoked: message = @"插件授权已撤销，本实例不能继续执行。"; break;
            case APPluginRegistrationRejected: message = @"插件注册了未授权、重名、过量或格式不受支持的工具或钩子。"; break;
            case APPluginScriptFailed: message = @"插件脚本发生异常或使用了本批不支持的异步结果；实例已停止。"; break;
            case APPluginTimedOut: message = @"插件执行超过 CPU 预算，实例已停止。"; break;
            case APPluginInvalidJSON: message = @"插件参数或结果不是受支持的有界 JSON，或试图改变审批及工具参数。"; break;
            case APPluginUnknownHandler: message = @"插件没有注册该工具或钩子。"; break;
        }
        *error = [NSError errorWithDomain:APPluginErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return NO;
}

// Foundation 默认吞掉重复键；有界扫描先拒绝重复／转义别名，再由 Foundation 解析完整语义。
typedef struct { const uint8_t *bytes; NSUInteger length, position, nodes; } APCursor;
static void Space(APCursor *c) {
    while (c->position < c->length && c->bytes[c->position] && strchr(" \r\n\t", c->bytes[c->position])) c->position++;
}
static NSString *StringToken(APCursor *c) {
    if (c->position >= c->length || c->bytes[c->position++] != '"') return nil;
    NSUInteger start = c->position - 1;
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
static BOOL Value(APCursor *c, NSUInteger depth) {
    Space(c);
    if (depth > APPluginDepthLimit || ++c->nodes > APPluginNodeLimit || c->position >= c->length) return NO;
    uint8_t ch = c->bytes[c->position];
    if (ch == '"') return StringToken(c) != nil;
    if (ch != '{' && ch != '[') {
        NSUInteger start = c->position;
        while (c->position < c->length && !strchr(",]} \r\n\t", c->bytes[c->position])) c->position++;
        return c->position > start;
    }
    BOOL object = ch == '{'; uint8_t end = object ? '}' : ']'; c->position++;
    NSMutableSet *keys = [NSMutableSet new];
    Space(c);
    if (c->position < c->length && c->bytes[c->position] == end) { c->position++; return YES; }
    while (c->position < c->length) {
        if (object) {
            Space(c); NSString *key = StringToken(c); Space(c);
            if (!key || [keys containsObject:key] || c->position >= c->length || c->bytes[c->position++] != ':') return NO;
            [keys addObject:key];
        }
        if (!Value(c, depth + 1)) return NO;
        Space(c);
        if (c->position >= c->length) return NO;
        ch = c->bytes[c->position++];
        if (ch == end) return YES;
        if (ch != ',') return NO;
    }
    return NO;
}
static BOOL FiniteJSON(id value) {
    if ([value isKindOfClass:NSNumber.class]) return isfinite([value doubleValue]);
    if ([value isKindOfClass:NSDictionary.class]) {
        for (id key in value) if (!FiniteJSON(value[key])) return NO;
    } else if ([value isKindOfClass:NSArray.class]) {
        for (id item in value) if (!FiniteJSON(item)) return NO;
    }
    return YES;
}
id APPluginParseJSON(NSString *json, NSError **error) {
    if (error) *error = nil;
    if (![json isKindOfClass:NSString.class]) { APPluginReject(error, APPluginInvalidJSON); return nil; }
    if (json.length > APPluginJSONLimit) { APPluginReject(error, APPluginLimitExceeded); return nil; }
    NSData *bytes = [json dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (!bytes || bytes.length > APPluginJSONLimit) { APPluginReject(error, APPluginLimitExceeded); return nil; }
    APCursor cursor = {.bytes = bytes.bytes, .length = bytes.length};
    BOOL valid = Value(&cursor, 0); Space(&cursor);
    if (!valid || cursor.position != cursor.length) { APPluginReject(error, APPluginInvalidJSON); return nil; }
    id result = [NSJSONSerialization JSONObjectWithData:bytes options:NSJSONReadingFragmentsAllowed error:nil];
    if (!result || !FiniteJSON(result)) { APPluginReject(error, APPluginInvalidJSON); return nil; }
    return result;
}
BOOL APPluginText(id value, NSUInteger limit, BOOL empty) {
    if (![value isKindOfClass:NSString.class] || [value length] > limit || [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > limit) return NO;
    return (empty || [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length) &&
        [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound;
}
BOOL APPluginIdentifier(NSString *value) {
    if (!APPluginText(value, 96, NO) || [value hasPrefix:@"."] || [value hasPrefix:@"-"] ||
        [value hasPrefix:@"_"] || [value hasSuffix:@"."] || [value containsString:@".."] || [value hasPrefix:@"builtin."]) return NO;
    for (NSUInteger i = 0; i < value.length; i++) {
        unichar c = [value characterAtIndex:i];
        if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_')) return NO;
    }
    return YES;
}
BOOL APPluginOnlyKeys(NSDictionary *value, NSArray<NSString *> *keys) {
    if (![value isKindOfClass:NSDictionary.class]) return NO;
    for (id key in value) if (![keys containsObject:key]) return NO;
    return YES;
}
static BOOL Number(id value) { return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() && isfinite([value doubleValue]); }
static BOOL Bool(id value) { return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID(); }
static BOOL PropertyName(NSString *name) {
    return APPluginText(name, 96, NO) && ![@[@"__proto__", @"prototype", @"constructor"] containsObject:name];
}
BOOL APPluginSchema(NSDictionary *schema, NSUInteger depth) {
    if (depth > 8 || !APPluginOnlyKeys(schema, @[@"type", @"description", @"properties", @"required", @"additionalProperties", @"items", @"enum"])) return NO;
    NSString *type = schema[@"type"];
    if (![@[@"object", @"array", @"string", @"boolean", @"integer", @"number", @"null"] containsObject:type] ||
        (schema[@"description"] && !APPluginText(schema[@"description"], 2048, YES))) return NO;
    if (schema[@"enum"]) {
        NSArray *values = schema[@"enum"];
        if (![values isKindOfClass:NSArray.class] || !values.count || values.count > 32) return NO;
        NSMutableDictionary *plain = schema.mutableCopy;
        [plain removeObjectForKey:@"enum"];
        // 先验证去掉 enum 的同一模式，再逐值校验类型；NSNumber 的 true == 1 不能混过枚举。
        if (!APPluginSchema(plain, depth)) return NO;
        for (id value in values) if (!APPluginMatchesSchema(value, plain, 0)) return NO;
        return YES; // 去掉枚举后的整个模式已经验证，不能再重复递归指数放大成本。
    }
    if ([type isEqualToString:@"object"]) {
        NSDictionary *properties = schema[@"properties"] ?: @{};
        NSArray *required = schema[@"required"] ?: @[];
        if (![properties isKindOfClass:NSDictionary.class] || properties.count > 64 || ![required isKindOfClass:NSArray.class] ||
            required.count > properties.count || [NSSet setWithArray:required].count != required.count ||
            (schema[@"additionalProperties"] && !Bool(schema[@"additionalProperties"])) || schema[@"items"]) return NO;
        for (NSString *key in properties) if (!PropertyName(key) || !APPluginSchema(properties[key], depth + 1)) return NO;
        for (id key in required) if (![key isKindOfClass:NSString.class] || !properties[key]) return NO;
    } else if (schema[@"properties"] || schema[@"required"] || schema[@"additionalProperties"]) return NO;
    if ([type isEqualToString:@"array"]) {
        if (!schema[@"items"] || !APPluginSchema(schema[@"items"], depth + 1)) return NO;
    } else if (schema[@"items"]) return NO;
    return YES;
}
BOOL APPluginMatchesSchema(id value, NSDictionary *schema, NSUInteger depth) {
    if (depth > APPluginDepthLimit) return NO;
    NSString *type = schema[@"type"];
    BOOL valid;
    if ([type isEqualToString:@"object"]) {
        if (![value isKindOfClass:NSDictionary.class]) return NO;
        NSDictionary *properties = schema[@"properties"] ?: @{};
        for (NSString *key in schema[@"required"] ?: @[]) if (!value[key]) return NO;
        for (NSString *key in value) {
            if (!PropertyName(key) || (!properties[key] && ![schema[@"additionalProperties"] boolValue])) return NO;
            if (properties[key] && !APPluginMatchesSchema(value[key], properties[key], depth + 1)) return NO;
        }
        valid = YES;
    } else if ([type isEqualToString:@"array"]) {
        if (![value isKindOfClass:NSArray.class]) return NO;
        for (id element in value) if (!APPluginMatchesSchema(element, schema[@"items"], depth + 1)) return NO;
        valid = YES;
    } else if ([type isEqualToString:@"string"]) valid = [value isKindOfClass:NSString.class];
    else if ([type isEqualToString:@"boolean"]) valid = Bool(value);
    else if ([type isEqualToString:@"number"]) valid = Number(value);
    else if ([type isEqualToString:@"integer"]) valid = Number(value) && round([value doubleValue]) == [value doubleValue];
    else valid = [type isEqualToString:@"null"] && value == NSNull.null;
    return valid && (!schema[@"enum"] || [schema[@"enum"] containsObject:value]);
}
static BOOL Localized(id value) {
    if (!value) return YES;
    if (![value isKindOfClass:NSDictionary.class] || [value count] > 16) return NO;
    for (NSString *key in value) if (!APPluginText(key, 40, NO) || !APPluginText(value[key], 4096, NO)) return NO;
    return YES;
}
static void DigestPart(CC_SHA256_CTX *context, NSData *bytes) {
    uint64_t length = CFSwapInt64HostToBig(bytes.length);
    CC_SHA256_Update(context, &length, sizeof(length));
    if (bytes.length) CC_SHA256_Update(context, bytes.bytes, (CC_LONG)bytes.length);
}
static NSString *Digest(NSData *manifest, NSData *source, NSDictionary<NSString *, NSData *> *panelFiles) {
    CC_SHA256_CTX context; CC_SHA256_Init(&context);
    const char *tag = panelFiles.count ? "APPluginReview-v2" : "APPluginReview-v1";
    CC_SHA256_Update(&context, tag, (CC_LONG)(strlen(tag) + 1));
    DigestPart(&context, manifest); DigestPart(&context, source);
    for (NSString *path in [panelFiles.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        DigestPart(&context, [path dataUsingEncoding:NSUTF8StringEncoding]);
        DigestPart(&context, panelFiles[path]);
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256_Final(digest, &context);
    NSMutableString *result = [NSMutableString new];
    for (NSUInteger i = 0; i < sizeof(digest); i++) [result appendFormat:@"%02x", digest[i]];
    return result.copy;
}
@implementation APPreparedPlugin {
    NSDictionary *_manifest;
    NSString *_source, *_toolPrefix, *_manifestJSON;
    NSDictionary<NSString *, NSData *> *_panelFiles;
    NSData *_panelArchive;
    NSString *_panelEntry;
}
- (instancetype)initWithManifest:(NSDictionary *)manifest source:(NSString *)source manifestJSON:(NSString *)text
                  manifestBytes:(NSData *)bytes capabilities:(NSArray *)capabilities
                     panelFiles:(NSDictionary<NSString *, NSData *> *)panelFiles panelArchive:(NSData *)panelArchive {
    if ((self = [super init])) {
        _manifest = manifest.copy; _source = source.copy; _identifier = [manifest[@"id"] copy];
        _manifestJSON = text.copy;
        _displayName = [manifest[@"localizedNames"][@"zh-Hans"] ?: manifest[@"localizedNames"][@"zh-CN"] ?: manifest[@"name"] copy];
        _panelFiles = panelFiles.copy ?: @{}; _panelArchive = panelArchive.copy;
        _panelEntry = [manifest[@"ui"] isKindOfClass:NSDictionary.class] ? [manifest[@"ui"][@"entry"] copy] : nil;
        _reviewDigest = Digest(bytes, [source dataUsingEncoding:NSUTF8StringEncoding], _panelFiles);
        _requestedCapabilities = capabilities.copy;
        NSData *nameBytes = [_identifier dataUsingEncoding:NSUTF8StringEncoding];
        unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(nameBytes.bytes, (CC_LONG)nameBytes.length, digest);
        NSMutableString *prefix = [NSMutableString stringWithString:@"xyzl_plugin_"];
        for (NSUInteger i = 0; i < 8; i++) [prefix appendFormat:@"%02x", digest[i]];
        [prefix appendString:@"_"]; _toolPrefix = prefix.copy;
    }
    return self;
}
- (NSString *)ap_entrySource { return _source; }
- (NSString *)ap_manifestJSON { return _manifestJSON; }
- (NSDictionary *)ap_manifest { return _manifest; }
- (NSString *)ap_toolPrefix { return _toolPrefix; }
- (NSString *)ap_panelEntry { return _panelEntry; }
- (NSDictionary<NSString *,NSData *> *)ap_panelFiles { return _panelFiles; }
- (NSData *)ap_panelArchive { return _panelArchive; }
@end

static BOOL PanelComponent(NSString *part) {
    if (!part.length || part.length > 64 || [part hasPrefix:@"."] || [part isEqual:@"."] || [part isEqual:@".."] ||
        [part rangeOfString:@"\\"].location != NSNotFound || [part rangeOfString:@"\0"].location != NSNotFound) return NO;
    for (NSUInteger i = 0; i < part.length; i++) {
        unichar c = [part characterAtIndex:i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-')) return NO;
    }
    return YES;
}
static BOOL PanelPath(NSString *path) {
    if (!APPluginText(path, 512, NO) || ![path hasPrefix:@"ui/"] || [path containsString:@"%"] ||
        [path containsString:@"#"] || [path containsString:@"?"] || [path containsString:@"\\"]) return NO;
    NSArray<NSString *> *parts = [path componentsSeparatedByString:@"/"];
    if (parts.count < 2 || parts.count > 10 || ![parts.firstObject isEqual:@"ui"]) return NO;
    for (NSString *part in parts) if (!PanelComponent(part)) return NO;
    NSString *ext = parts.lastObject.pathExtension.lowercaseString;
    return [@[@"html", @"htm", @"css", @"js", @"mjs", @"json", @"svg", @"png", @"jpg", @"jpeg", @"gif", @"webp", @"ico", @"woff", @"woff2", @"ttf", @"otf"] containsObject:ext];
}
static BOOL ValidatePanel(NSDictionary *manifest, NSDictionary<NSString *, NSData *> *panelFiles) {
    id rawUI = manifest[@"ui"];
    if (!rawUI) return panelFiles.count == 0;
    if (![rawUI isKindOfClass:NSDictionary.class] || !APPluginOnlyKeys(rawUI, @[@"entry", @"placement", @"title", @"localizedTitles"])) return NO;
    NSDictionary *ui = rawUI;
    NSString *entry = ui[@"entry"];
    if (!PanelPath(entry) || ![@[@"html", @"htm"] containsObject:entry.pathExtension.lowercaseString] ||
        ![panelFiles isKindOfClass:NSDictionary.class] || !panelFiles.count || panelFiles.count > APPluginPanelFileLimit ||
        !APPluginText(ui[@"title"] ?: @"", 256, YES) || !Localized(ui[@"localizedTitles"])) return NO;
    NSArray *placement = ui[@"placement"] ?: @[@"plugins"];
    if (![placement isKindOfClass:NSArray.class] || !placement.count || placement.count > 4 || [NSSet setWithArray:placement].count != placement.count) return NO;
    for (id place in placement) if (![place isKindOfClass:NSString.class] || ![@[@"plugins", @"sidebar"] containsObject:place]) return NO;
    NSMutableSet *folded = [NSMutableSet new]; NSUInteger total = 0;
    for (id rawPath in panelFiles) {
        if (![rawPath isKindOfClass:NSString.class] || !PanelPath(rawPath)) return NO;
        NSString *path = rawPath, *key = [path lowercaseString];
        if ([folded containsObject:key]) return NO;
        [folded addObject:key];
        NSData *data = panelFiles[path];
        if (![data isKindOfClass:NSData.class] || !data.length) return NO;
        NSUInteger limit = [path isEqual:entry] ? APPluginPanelEntryLimit : APPluginPanelAssetLimit;
        if (data.length > limit || data.length > APPluginPanelTotalLimit - total) return NO;
        total += data.length;
        NSString *ext = path.pathExtension.lowercaseString;
        if ([path isEqual:entry] || [@[@"html", @"htm", @"css", @"js", @"mjs", @"json", @"svg"] containsObject:ext]) {
            NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if (!text || [text rangeOfString:@"\0"].location != NSNotFound) return NO;
        }
    }
    return panelFiles[entry] != nil;
}

static BOOL SettingValue(NSDictionary *setting, id value) {
    NSString *type = setting[@"type"];
    if ([type isEqual:@"boolean"]) return Bool(value);
    if ([type isEqual:@"number"]) return Number(value);
    if (![value isKindOfClass:NSString.class] || [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 4096) return NO;
    if ([type isEqual:@"string"]) return YES;
    if (![type isEqual:@"select"]) return NO;
    for (NSDictionary *option in setting[@"options"]) if ([option[@"value"] isEqual:value]) return YES;
    return NO;
}
BOOL APPluginConfiguration(NSDictionary *manifest, NSDictionary *configuration) {
    if (![configuration isKindOfClass:NSDictionary.class] || configuration.count > 64) return NO;
    NSMutableDictionary *settings = [NSMutableDictionary new];
    for (NSDictionary *setting in manifest[@"settings"] ?: @[]) settings[setting[@"key"]] = setting;
    for (NSString *key in configuration) if (!settings[key] || !SettingValue(settings[key], configuration[key])) return NO;
    return YES;
}
static BOOL Settings(id raw) {
    if (!raw) return YES;
    if (![raw isKindOfClass:NSArray.class] || [raw count] > 64) return NO;
    NSMutableSet *keys = [NSMutableSet new];
    for (NSDictionary *s in raw) {
        if (!APPluginOnlyKeys(s, @[@"key", @"type", @"title", @"localizedTitles", @"description", @"localizedDescriptions", @"default", @"options"]) ||
            !PropertyName(s[@"key"]) || [keys containsObject:s[@"key"]] || !APPluginText(s[@"title"], 256, NO) ||
            !Localized(s[@"localizedTitles"]) || !Localized(s[@"localizedDescriptions"]) ||
            (s[@"description"] && !APPluginText(s[@"description"], 4096, YES)) ||
            ![@[@"string", @"number", @"boolean", @"select"] containsObject:s[@"type"]]) return NO;
        [keys addObject:s[@"key"]];
        NSArray *options = s[@"options"] ?: @[];
        if (![options isKindOfClass:NSArray.class] || options.count > 64 || ([s[@"type"] isEqual:@"select"] && !options.count)) return NO;
        NSMutableSet *values = [NSMutableSet new];
        for (NSDictionary *option in options) {
            if (!APPluginOnlyKeys(option, @[@"value", @"label", @"localizedLabels"]) || !APPluginText(option[@"value"], 4096, YES) ||
                !APPluginText(option[@"label"], 256, NO) || !Localized(option[@"localizedLabels"]) || [values containsObject:option[@"value"]]) return NO;
            [values addObject:option[@"value"]];
        }
        if (s[@"default"] && !SettingValue(s, s[@"default"])) return NO;
    }
    return YES;
}
APPreparedPlugin *APPreparePluginWithPanelFiles(NSString *manifestJSON, NSString *entrySource,
                                                NSDictionary<NSString *, NSData *> *panelFiles, NSError **error) {
    if (error) *error = nil;
    if (![manifestJSON isKindOfClass:NSString.class] || ![entrySource isKindOfClass:NSString.class] ||
        !entrySource.length || [entrySource rangeOfString:@"\0"].location != NSNotFound) { APPluginReject(error, APPluginInvalidSource); return nil; }
    if (manifestJSON.length > APPluginManifestLimit || entrySource.length > APPluginSourceLimit) { APPluginReject(error, APPluginLimitExceeded); return nil; }
    NSString *manifestText = manifestJSON.copy, *source = entrySource.copy;
    NSData *bytes = [manifestText dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    NSData *sourceBytes = [source dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (!sourceBytes || !bytes) { APPluginReject(error, APPluginInvalidSource); return nil; }
    if (sourceBytes.length > APPluginSourceLimit || bytes.length > APPluginManifestLimit) { APPluginReject(error, APPluginLimitExceeded); return nil; }
    NSDictionary *m = APPluginParseJSON(manifestText, error);
    if (!APPluginOnlyKeys(m, @[@"schemaVersion", @"id", @"name", @"localizedNames", @"version", @"author", @"description", @"localizedDescriptions", @"icon", @"main", @"ui", @"settings", @"capabilities", @"contributes", @"permissions"]) ||
        !Number(m[@"schemaVersion"]) || [m[@"schemaVersion"] doubleValue] != 1 || !APPluginIdentifier(m[@"id"]) ||
        !APPluginText(m[@"name"], 256, NO) || !APPluginText(m[@"version"], 64, NO) ||
        (m[@"author"] && !APPluginText(m[@"author"], 256, YES)) || (m[@"description"] && !APPluginText(m[@"description"], 4096, YES)) ||
        !Localized(m[@"localizedNames"]) || !Localized(m[@"localizedDescriptions"]) || !Settings(m[@"settings"]) ||
        (m[@"icon"] && !APPluginText(m[@"icon"], 512, YES)) ||
        (m[@"main"] && ![m[@"main"] isEqual:@"backend.js"])) { APPluginReject(error, APPluginInvalidManifest); return nil; }
    NSDictionary *contributes = m[@"contributes"] ?: @{};
    if (!APPluginOnlyKeys(contributes, @[@"tools", @"hooks", @"ui", @"quota", @"petActions", @"backgroundService"]) ||
        (contributes[@"tools"] && !Bool(contributes[@"tools"])) ||
        (contributes[@"petActions"] && !Bool(contributes[@"petActions"])) ||
        (contributes[@"backgroundService"] && !Bool(contributes[@"backgroundService"])) ||
        (contributes[@"ui"] && !Bool(contributes[@"ui"])) ||
        (contributes[@"quota"] && !Bool(contributes[@"quota"]))) { APPluginReject(error, APPluginInvalidManifest); return nil; }
    NSArray *hooks = contributes[@"hooks"] ?: @[], *permissions = m[@"permissions"] ?: @[], *capabilities = m[@"capabilities"] ?: @[];
    if (![hooks isKindOfClass:NSArray.class] || hooks.count > 4 || ![permissions isKindOfClass:NSArray.class] || permissions.count > 12 ||
        ![capabilities isKindOfClass:NSArray.class] || capabilities.count > 2 || [NSSet setWithArray:capabilities].count != capabilities.count ||
        [NSSet setWithArray:hooks].count != hooks.count || [NSSet setWithArray:permissions].count != permissions.count) { APPluginReject(error, APPluginInvalidManifest); return nil; }
    NSMutableArray *required = [NSMutableArray new];
    // 新增能力进入固定字节审核摘要及完整请求集合，旧 permissions 绝不隐式升级。
    for (NSString *capability in capabilities) {
        if (![@[@"native", @"background"] containsObject:capability]) { APPluginReject(error, APPluginInvalidManifest); return nil; }
        [required addObject:[capability isEqual:@"background"] ? @"background.service" : @"native"];
    }
    if ([contributes[@"backgroundService"] boolValue] && ![required containsObject:@"background.service"]) [required addObject:@"background.service"];
    if ([contributes[@"tools"] boolValue]) [required addObject:@"tools.register"];
    if ([contributes[@"petActions"] boolValue]) [required addObject:@"pet.actions"];
    if ([contributes[@"ui"] boolValue] || !m[@"permissions"]) [required addObject:@"ui.register"];
    if ([contributes[@"quota"] boolValue] || !m[@"permissions"]) [required addObject:@"quota.refresh"];
    for (id event in hooks) {
        if (![@[@"PreToolUse", @"PostToolUse", @"BeforePrompt", @"AfterTurn"] containsObject:event]) { APPluginReject(error, APPluginInvalidManifest); return nil; }
        [required addObject:[@"hooks." stringByAppendingString:event]];
    }
    if ((m[@"permissions"] && ![[NSSet setWithArray:required] isEqualToSet:[NSSet setWithArray:permissions]]) ||
        !ValidatePanel(m, panelFiles ?: @{}) || (m[@"permissions"] && m[@"ui"] && ![contributes[@"ui"] boolValue])) { APPluginReject(error, APPluginInvalidManifest); return nil; }
    NSMutableDictionary<NSString *, NSData *> *package = [@{@"manifest.json": bytes, @"backend.js": sourceBytes} mutableCopy];
    [package addEntriesFromDictionary:panelFiles ?: @{}];
    NSData *panelArchive = nil;
    if (m[@"ui"]) {
        panelArchive = APPluginWritePackageArchive(package, error);
        if (!panelArchive) { if (!error || !*error) APPluginReject(error, APPluginInvalidManifest); return nil; }
    }
    return [[APPreparedPlugin alloc] initWithManifest:m source:source manifestJSON:manifestText manifestBytes:bytes
        capabilities:[required sortedArrayUsingSelector:@selector(compare:)] panelFiles:panelFiles ?: @{} panelArchive:panelArchive];
}
APPreparedPlugin *APPreparePlugin(NSString *manifestJSON, NSString *entrySource, NSError **error) {
    return APPreparePluginWithPanelFiles(manifestJSON, entrySource, @{}, error);
}

// 全局只接明确新增区域；不能选择、隐藏、改名或覆盖应用原控件。
BOOL APPluginUISpec(NSDictionary *v, NSString *surface) {
    NSDictionary *fields = @{
        @"composer": @[@"kind", @"text", @"progress", @"color", @"symbol"],
        @"banner": @[@"detail", @"color", @"actionTitle"],
        @"menu": @[@"slot", @"operation", @"symbol"],
        @"command": @[],
        @"settings": @[@"operation", @"section", @"detail", @"toggleValue", @"symbol"],
        @"sidebar": @[@"subtitle", @"symbol"],
        @"navbar": @[@"screen", @"position", @"kind", @"text", @"progress", @"symbol", @"color"],
        @"overlay": @[@"screen", @"kind", @"text", @"progress", @"symbol", @"color", @"anchor", @"offsetX", @"offsetY", @"width", @"height", @"draggable"]
    };
    NSArray *extra = fields[surface];
    if (!extra) return NO;
    NSArray *keys = [@[@"id", @"title", @"order"] arrayByAddingObjectsFromArray:extra];
    if (!APPluginOnlyKeys(v, keys) || !PropertyName(v[@"id"]) || !APPluginText(v[@"id"], 64, NO) ||
        !APPluginText(v[@"title"], 256, NO)) return NO;
    if ([surface isEqual:@"command"]) {
        NSString *name = v[@"id"];
        for (NSUInteger i = 0; i < name.length; i++) {
            unichar c = [name characterAtIndex:i];
            BOOL letter = c >= 'a' && c <= 'z';
            if (!letter && (!i || !((c >= '0' && c <= '9') || c == '-' || c == '_'))) return NO;
        }
    }
    for (NSString *key in @[@"kind", @"text", @"detail", @"subtitle", @"actionTitle", @"symbol", @"color", @"slot", @"operation", @"section", @"screen", @"position", @"anchor"]) {
        if (v[key] && !APPluginText(v[key], [@[@"text", @"detail", @"subtitle"] containsObject:key] ? 2048 : 256, YES)) return NO;
    }
    for (NSString *key in @[@"order", @"progress", @"offsetX", @"offsetY", @"width", @"height"]) if (v[key] && !Number(v[key])) return NO;
    for (NSString *key in @[@"toggleValue", @"draggable"]) if (v[key] && !Bool(v[key])) return NO;
    if (v[@"order"] && (floor([v[@"order"] doubleValue]) != [v[@"order"] doubleValue] || fabs([v[@"order"] doubleValue]) > 1000)) return NO;
    if (v[@"progress"] && ([v[@"progress"] doubleValue] < 0 || [v[@"progress"] doubleValue] > 1)) return NO;
    if (v[@"screen"] && ![@[@"*", @"ChatController", @"SettingsViewController"] containsObject:v[@"screen"]]) return NO;
    if (v[@"position"] && ![@[@"left", @"right"] containsObject:v[@"position"]]) return NO;
    if (v[@"color"] && ![@[@"accent", @"blue", @"green", @"orange", @"red", @"purple", @"teal", @"pink", @"gray"] containsObject:v[@"color"]]) return NO;
    if ([surface isEqual:@"composer"] && v[@"kind"] && ![@[@"ring", @"badge", @"icon"] containsObject:v[@"kind"]]) return NO;
    if ([surface isEqual:@"navbar"] && v[@"kind"] && ![@[@"ring", @"badge", @"icon", @"text"] containsObject:v[@"kind"]]) return NO;
    if ([surface isEqual:@"overlay"] && v[@"kind"] && ![@[@"ring", @"pill", @"button"] containsObject:v[@"kind"]]) return NO;
    if (v[@"operation"] && ![v[@"operation"] isEqual:@"add"]) return NO;
    if ([surface isEqual:@"menu"] && (![v[@"slot"] isKindOfClass:NSString.class] || ![@[@"chat.more", @"settings.more"] containsObject:v[@"slot"]])) return NO;
    if (v[@"section"] && ![@[@"chat", @"agent", @"environment", @"other", @"about"] containsObject:v[@"section"]]) return NO;
    if (v[@"anchor"] && ![@[@"topLeft", @"topRight", @"topCenter", @"bottomLeft", @"bottomRight", @"bottomCenter"] containsObject:v[@"anchor"]]) return NO;
    for (NSString *key in @[@"offsetX", @"offsetY"]) if (v[key] && fabs([v[key] doubleValue]) > 320) return NO;
    if (v[@"width"] && ([v[@"width"] doubleValue] < 44 || [v[@"width"] doubleValue] > 220)) return NO;
    if (v[@"height"] && ([v[@"height"] doubleValue] < 44 || [v[@"height"] doubleValue] > 120)) return NO;
    return YES;
}
BOOL APPluginUIInput(NSDictionary *v, NSString *surface) {
    if ([surface isEqual:@"command"]) {
        return APPluginOnlyKeys(v, @[@"args"]) && v.count == 1 && APPluginText(v[@"args"], 4096, YES);
    }
    if ([surface isEqual:@"settingsToggle"]) {
        return APPluginOnlyKeys(v, @[@"value"]) && v.count == 1 && Bool(v[@"value"]);
    }
    return APPluginOnlyKeys(v, @[]);
}
BOOL APPluginUIResponse(NSDictionary *v) {
    if (!APPluginOnlyKeys(v, @[@"title", @"message", @"openPanel"])) return NO;
    for (NSString *key in @[@"title", @"message"]) if (v[key] && !APPluginText(v[key], [key isEqual:@"title"] ? 256 : 4096, YES)) return NO;
    return !v[@"openPanel"] || Bool(v[@"openPanel"]);
}
BOOL APPluginUISnapshotObject(NSDictionary *v, NSString *identifier, NSString *digest) {
    if (!APPluginOnlyKeys(v, @[@"pluginID", @"reviewDigest", @"revision", @"slots"]) || v.count != 4 ||
        ![v[@"pluginID"] isEqual:identifier] || ![v[@"reviewDigest"] isEqual:digest] ||
        !Number(v[@"revision"]) || [v[@"revision"] doubleValue] < 0 || [v[@"revision"] doubleValue] > 1000000000 ||
        floor([v[@"revision"] doubleValue]) != [v[@"revision"] doubleValue] ||
        ![v[@"slots"] isKindOfClass:NSArray.class] || [v[@"slots"] count] > 32) return NO;
    NSMutableSet *seen = [NSMutableSet new];
    for (NSDictionary *item in v[@"slots"]) {
        if (![item isKindOfClass:NSDictionary.class] || !Bool(item[@"hasTap"]) || !Bool(item[@"hasToggle"]) || ![item[@"surface"] isKindOfClass:NSString.class]) return NO;
        NSMutableDictionary *plain = item.mutableCopy;
        [plain removeObjectsForKeys:@[@"surface", @"hasTap", @"hasToggle"]];
        BOOL hasToggle = [item[@"hasToggle"] boolValue];
        if (!APPluginUISpec(plain, item[@"surface"]) || (hasToggle && (![item[@"surface"] isEqual:@"settings"] || !Bool(item[@"toggleValue"]))) ||
            (item[@"toggleValue"] && (![item[@"surface"] isEqual:@"settings"] || !Bool(item[@"toggleValue"])))) return NO;
        if ([item[@"surface"] isEqual:@"command"] && (![item[@"hasTap"] boolValue] || hasToggle)) return NO;
        NSArray *key = @[item[@"surface"], item[@"id"]];
        if ([seen containsObject:key]) return NO;
        [seen addObject:key];
    }
    return YES;
}
BOOL APPluginValidateUISnapshot(NSString *json, NSString *identifier, NSString *reviewDigest) {
    return APPluginUISnapshotObject(APPluginParseJSON(json, nil), identifier, reviewDigest);
}
