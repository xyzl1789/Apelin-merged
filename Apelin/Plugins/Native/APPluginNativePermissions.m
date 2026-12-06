// SPDX-License-Identifier: MIT
#import "APPluginNativePermissions.h"
#import <CoreFoundation/CoreFoundation.h>

NSNotificationName const APPluginNativePermissionsDidChangeNotification = @"com.xyzl.apelin.plugins.native-permissions-changed";
NSErrorDomain const APPluginNativePermissionErrorDomain = @"com.xyzl.apelin.plugins.native-permission";
static NSString *const MasterKey = @"plugins.native.master.v1";
static NSString *const GrantsKey = @"plugins.native.grants.v1";
static NSUInteger const GrantLimit = 256;

static BOOL PermissionFailure(NSError **error, NSInteger code, NSString *text) {
    if (error) *error = [NSError errorWithDomain:APPluginNativePermissionErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey:text}];
    return NO;
}
static BOOL NativeIdentifier(NSString *value) {
    if (![value isKindOfClass:NSString.class] || !value.length || value.length > 128 ||
        [value hasPrefix:@"."] || [value hasSuffix:@"."] || [value containsString:@".."] || [value containsString:@"__"]) return NO;
    for (NSUInteger index = 0; index < value.length; index++) {
        unichar c = [value characterAtIndex:index];
        if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '-')) return NO;
    }
    return YES;
}
static BOOL NativeDigest(NSString *value) {
    if (![value isKindOfClass:NSString.class] || value.length != 64) return NO;
    return [value rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location == NSNotFound;
}
static BOOL NativeRevision(NSString *value) {
    return [value isKindOfClass:NSString.class] && value.length == 36 && [[NSUUID alloc] initWithUUIDString:value] != nil;
}
static BOOL NativeBoolean(id value, BOOL expected) {
    return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID() && [value boolValue] == expected;
}
static BOOL DeclaresNative(APPluginRecord *record) {
    return record.class == APPluginRecord.class && record.isEnabled && NativeIdentifier(record.identifier) &&
        NativeDigest(record.reviewDigest) && NativeRevision(record.authorizationRevision) &&
        [record.requestedCapabilities containsObject:@"native"];
}

@implementation APPluginNativePermissions {
    NSUserDefaults *_defaults;
    NSRecursiveLock *_lock;
    NSMutableSet<NSString *> *_uncertainIDs;
    BOOL _masterUncertain;
}
- (instancetype)initWithDefaults:(NSUserDefaults *)defaults {
    if (![defaults isKindOfClass:NSUserDefaults.class]) return nil;
    if ((self = [super init])) { _defaults = defaults; _lock = [NSRecursiveLock new]; _uncertainIDs = [NSMutableSet new]; }
    return self;
}
- (BOOL)isMasterEnabled {
    [_lock lock];
    BOOL enabled = !_masterUncertain && NativeBoolean([_defaults objectForKey:MasterKey], YES);
    [_lock unlock];
    return enabled;
}
- (BOOL)hasGrantForRecord:(APPluginRecord *)record {
    if (!DeclaresNative(record)) return NO;
    [_lock lock];
    @try {
        if (_masterUncertain || [_uncertainIDs containsObject:record.identifier] || !NativeBoolean([_defaults objectForKey:MasterKey], YES)) return NO;
        id raw = [_defaults objectForKey:GrantsKey];
        if (![raw isKindOfClass:NSDictionary.class]) return NO;
        id grant = raw[record.identifier];
        if (![grant isKindOfClass:NSDictionary.class] || [grant count] != 3) return NO;
        return NativeBoolean(grant[@"granted"], YES) && [grant[@"digest"] isEqual:record.reviewDigest] &&
            [grant[@"revision"] isEqual:record.authorizationRevision];
    } @finally { [_lock unlock]; }
}
- (BOOL)setMasterEnabled:(BOOL)enabled error:(NSError **)error {
    if (error) *error = nil;
    [_lock lock];
    BOOL success = NO;
    @try {
        // 明确的人工作用只改总开关；不清空其他授权、偏好或损坏条目。
        [_defaults setObject:enabled ? (__bridge id)kCFBooleanTrue : (__bridge id)kCFBooleanFalse forKey:MasterKey];
        success = [_defaults synchronize] && NativeBoolean([_defaults objectForKey:MasterKey], enabled);
    } @catch (__unused NSException *exception) {
        success = NO;
    } @finally { _masterUncertain = !success; [_lock unlock]; }
    // 即使写入未确认，也通知主线程撤下旧资源，不能把一次失败视为继续授权。
    [NSNotificationCenter.defaultCenter postNotificationName:APPluginNativePermissionsDidChangeNotification object:self];
    return success || PermissionFailure(error, 2, @"原生能力总开关写入未确认，旧实例不会据此恢复。");
}
- (BOOL)setGranted:(BOOL)granted forRecord:(APPluginRecord *)record error:(NSError **)error {
    if (error) *error = nil;
    if (record.class != APPluginRecord.class || !NativeIdentifier(record.identifier)) {
        return PermissionFailure(error, 1, @"插件原生授权目标无效。");
    }
    if (!granted) return [self removeGrantForIdentifier:record.identifier error:error];
    if (!DeclaresNative(record)) return PermissionFailure(error, 1, @"请先审核并启用声明原生能力的当前插件版本，再单独确认原生授权。");
    [_lock lock];
    BOOL success = NO;
    @try {
        id raw = [_defaults objectForKey:GrantsKey];
        if (raw && ![raw isKindOfClass:NSDictionary.class]) {
            return PermissionFailure(error, 3, @"原生授权记录无法读取，已保留原数据且未扩大权限。");
        }
        NSMutableDictionary *next = raw ? [raw mutableCopy] : [NSMutableDictionary new];
        if (!next[record.identifier] && next.count >= GrantLimit) return PermissionFailure(error, 4, @"原生授权记录已达上限，请先撤销不再使用的插件。");
        NSDictionary *grant = @{@"granted":(__bridge id)kCFBooleanTrue, @"digest":record.reviewDigest, @"revision":record.authorizationRevision};
        next[record.identifier] = grant;
        // 未识别的其他插件条目原样保留，绝不按当前目录重建整个授权列表。
        [_defaults setObject:next.copy forKey:GrantsKey];
        success = [_defaults synchronize] && [[_defaults objectForKey:GrantsKey] isEqual:next];
    } @catch (__unused NSException *exception) {
        success = NO;
    } @finally {
        if (success) [_uncertainIDs removeObject:record.identifier]; else [_uncertainIDs addObject:record.identifier];
        [_lock unlock];
    }
    [NSNotificationCenter.defaultCenter postNotificationName:APPluginNativePermissionsDidChangeNotification object:self];
    return success || PermissionFailure(error, 2, @"原生授权保存未确认，插件不会自动启动或恢复。");
}
- (BOOL)removeGrantForIdentifier:(NSString *)identifier error:(NSError **)error {
    if (error) *error = nil;
    if (!NativeIdentifier(identifier)) return PermissionFailure(error, 1, @"要撤销的插件标识无效。");
    [_lock lock];
    BOOL success = NO;
    @try {
        id raw = [_defaults objectForKey:GrantsKey];
        if (raw && ![raw isKindOfClass:NSDictionary.class]) return PermissionFailure(error, 3, @"原生授权记录无法读取，未覆盖原数据；当前实例仍应先撤销。");
        if (!raw || !raw[identifier]) { success = YES; return YES; }
        NSMutableDictionary *next = [raw mutableCopy];
        [next removeObjectForKey:identifier];
        [_defaults setObject:next.copy forKey:GrantsKey];
        success = [_defaults synchronize] && [[_defaults objectForKey:GrantsKey] isEqual:next];
    } @catch (__unused NSException *exception) {
        success = NO;
    } @finally {
        if (success) [_uncertainIDs removeObject:identifier]; else [_uncertainIDs addObject:identifier];
        [_lock unlock];
    }
    [NSNotificationCenter.defaultCenter postNotificationName:APPluginNativePermissionsDidChangeNotification object:self];
    return success || PermissionFailure(error, 2, @"撤销授权写入未确认，请勿重新启动旧实例。");
}
@end
