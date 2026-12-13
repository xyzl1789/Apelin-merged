// SPDX-License-Identifier: MIT
// 基于固定上游的桌宠偏好；不包含旧同用户 IPC 或子进程启动器。
#import "LPSettings.h"
#import <math.h>
#import <notify.h>

static NSString *LPPreferencesDomain(void) { return NSBundle.mainBundle.bundleIdentifier; }
static NSString *const LPAvatarKey = @"petHUD.avatarID";
static NSString *const LPAppearanceNotification = @"com.xyzl.apelin/pet-appearance-changed";

LPSettings LPDefaultSettings(void) {
    return (LPSettings){
        .size = 80,
        .x = 0.82,
        .y = 0.68,
        .fps = 9,
        .action = 0,
        .edge = 0,
        .bubbleMode = LPBubbleSmartTap,
        .idleOpacity = 1.0,
        .edgeDocking = 1.0,
        .lockPosition = 0.0,
        .tapAction = LPTapToggleBubble,
        .suppressed = 0.0
    };
}

static double ClampValue(double n, double low, double high, double fallback) {
    return isfinite(n) ? fmin(high, fmax(low, n)) : fallback;
}

LPSettings LPSanitizeSettings(LPSettings s) {
    LPSettings d = LPDefaultSettings();
    return (LPSettings){
        .size = round(ClampValue(s.size, 32, 144, d.size)),
        .x = ClampValue(s.x, 0, 1, d.x),
        .y = ClampValue(s.y, 0, 1, d.y),
        .fps = round(ClampValue(s.fps, 4, 16, d.fps)),
        .action = round(ClampValue(s.action, LPMoodIdle, LPMoodCount - 1, d.action)),
        .edge = round(ClampValue(s.edge, 0, 2, d.edge)),
        .bubbleMode = round(ClampValue(s.bubbleMode, LPBubbleSmartTap, LPBubbleAlwaysWorking, d.bubbleMode)),
        .idleOpacity = round(ClampValue(s.idleOpacity, 0.3, 1.0, d.idleOpacity) * 20.0) / 20.0,
        .edgeDocking = ClampValue(s.edgeDocking, 0, 1, d.edgeDocking) >= 0.5 ? 1.0 : 0.0,
        .lockPosition = ClampValue(s.lockPosition, 0, 1, d.lockPosition) >= 0.5 ? 1.0 : 0.0,
        .tapAction = round(ClampValue(s.tapAction, LPTapToggleBubble, LPTapToggleDock, d.tapAction)),
        .suppressed = ClampValue(s.suppressed, 0, 1, d.suppressed) >= 0.5 ? 1.0 : 0.0
    };
}

LPFieldMask LPChangedFields(LPSettings old, LPSettings updated) {
    LPFieldMask fields = 0;
    if (old.size != updated.size) fields |= LPFieldSize;
    if (old.x != updated.x) fields |= LPFieldHorizontal;
    if (old.y != updated.y) fields |= LPFieldVertical;
    if (old.fps != updated.fps) fields |= LPFieldRate;
    if (old.action != updated.action) fields |= LPFieldAction;
    if (old.edge != updated.edge) fields |= LPFieldEdge;
    if (old.bubbleMode != updated.bubbleMode) fields |= LPFieldBubbleMode;
    if (old.idleOpacity != updated.idleOpacity) fields |= LPFieldIdleOpacity;
    if (old.edgeDocking != updated.edgeDocking) fields |= LPFieldEdgeDocking;
    if (old.lockPosition != updated.lockPosition) fields |= LPFieldLockPosition;
    if (old.tapAction != updated.tapAction) fields |= LPFieldTapAction;
    if (old.suppressed != updated.suppressed) fields |= LPFieldSuppressed;
    return fields;
}

LPSettings LPMergeFields(LPSettings base, LPSettings updated, LPFieldMask fields) {
    if (fields & LPFieldSize) base.size = updated.size;
    if (fields & LPFieldHorizontal) base.x = updated.x;
    if (fields & LPFieldVertical) base.y = updated.y;
    if (fields & LPFieldRate) base.fps = updated.fps;
    if (fields & LPFieldAction) base.action = updated.action;
    if (fields & LPFieldEdge) base.edge = updated.edge;
    if (fields & LPFieldBubbleMode) base.bubbleMode = updated.bubbleMode;
    if (fields & LPFieldIdleOpacity) base.idleOpacity = updated.idleOpacity;
    if (fields & LPFieldEdgeDocking) base.edgeDocking = updated.edgeDocking;
    if (fields & LPFieldLockPosition) base.lockPosition = updated.lockPosition;
    if (fields & LPFieldTapAction) base.tapAction = updated.tapAction;
    if (fields & LPFieldSuppressed) base.suppressed = updated.suppressed;
    return LPSanitizeSettings(base);
}

static double PrefNumber(NSDictionary *dict, NSString *key, double fallback) {
    id val = dict[key];
    return [val isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)val) != CFBooleanGetTypeID()
        ? [val doubleValue] : fallback;
}

LPSettings LPLoadSettings(void) {
    CFStringRef domain = (__bridge CFStringRef)LPPreferencesDomain();
    if (!domain) return LPDefaultSettings();
    if (!CFPreferencesAppSynchronize(domain)) return LPDefaultSettings();
    CFDictionaryRef values = CFPreferencesCopyMultiple(NULL, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    NSDictionary *p = CFBridgingRelease(values);
    LPSettings d = LPDefaultSettings();
    return LPSanitizeSettings((LPSettings){
        .size = PrefNumber(p, @"petHUD.size", d.size),
        .x = PrefNumber(p, @"petHUD.x", d.x),
        .y = PrefNumber(p, @"petHUD.y", d.y),
        .fps = PrefNumber(p, @"petHUD.fps", d.fps),
        .action = PrefNumber(p, @"petHUD.action", d.action),
        .edge = PrefNumber(p, @"petHUD.edge", d.edge),
        .bubbleMode = PrefNumber(p, @"petHUD.bubbleMode", d.bubbleMode),
        .idleOpacity = PrefNumber(p, @"petHUD.idleOpacity", d.idleOpacity),
        .edgeDocking = PrefNumber(p, @"petHUD.edgeDocking", d.edgeDocking),
        .lockPosition = PrefNumber(p, @"petHUD.lockPosition", d.lockPosition),
        .tapAction = PrefNumber(p, @"petHUD.tapAction", d.tapAction),
        .suppressed = 0.0
    });
}

BOOL LPSaveFields(LPSettings s, LPFieldMask fields) {
    s = LPSanitizeSettings(s);
    fields &= LPFieldAll;
    NSMutableDictionary *changes = [NSMutableDictionary dictionaryWithCapacity:7];
    if (fields & LPFieldSize) changes[@"petHUD.size"] = @(s.size);
    if (fields & LPFieldHorizontal) changes[@"petHUD.x"] = @(s.x);
    if (fields & LPFieldVertical) changes[@"petHUD.y"] = @(s.y);
    if (fields & LPFieldRate) changes[@"petHUD.fps"] = @(s.fps);
    if (fields & LPFieldAction) changes[@"petHUD.action"] = @(s.action);
    if (fields & LPFieldEdge) changes[@"petHUD.edge"] = @(s.edge);
    if (fields & LPFieldBubbleMode) changes[@"petHUD.bubbleMode"] = @(s.bubbleMode);
    if (fields & LPFieldIdleOpacity) changes[@"petHUD.idleOpacity"] = @(s.idleOpacity);
    if (fields & LPFieldEdgeDocking) changes[@"petHUD.edgeDocking"] = @(s.edgeDocking);
    if (fields & LPFieldLockPosition) changes[@"petHUD.lockPosition"] = @(s.lockPosition);
    if (fields & LPFieldTapAction) changes[@"petHUD.tapAction"] = @(s.tapAction);
    if (!changes.count) return NO;
    CFStringRef domain = (__bridge CFStringRef)LPPreferencesDomain();
    if (!domain) return NO;
    CFPreferencesSetMultiple((__bridge CFDictionaryRef)changes, NULL, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    BOOL saved = CFPreferencesAppSynchronize(domain);
    if (saved) notify_post(LPAppearanceNotification.UTF8String);
    return saved;
}

BOOL LPSaveSettings(LPSettings settings) {
    return LPSaveFields(LPSanitizeSettings(settings), LPFieldAll);
}

void LPNotifyPetAppearanceChanged(void) {
    notify_post(LPAppearanceNotification.UTF8String);
}

NSString *LPLoadAvatarID(void) {
    CFStringRef domain = (__bridge CFStringRef)LPPreferencesDomain();
    if (!domain) return @"builtin.cat";
    if (!CFPreferencesAppSynchronize(domain)) return @"builtin.cat";
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)LPAvatarKey, domain));
    if ([stored isKindOfClass:NSString.class] && [(NSString *)stored length]) {
        return stored;
    }
    return @"builtin.cat";
}

BOOL LPSaveAvatarID(NSString *avatarID) {
    NSString *value = avatarID.length ? avatarID : @"builtin.cat";
    CFStringRef domain = (__bridge CFStringRef)LPPreferencesDomain();
    if (!domain) return NO;
    CFPreferencesSetAppValue((__bridge CFStringRef)LPAvatarKey, (__bridge CFStringRef)value, domain);
    BOOL saved = CFPreferencesAppSynchronize(domain);
    if (saved) notify_post(LPAppearanceNotification.UTF8String);
    return saved;
}

// 总开关缺失、类型错误或读取失败都视为关闭；不注册一个自动开启的默认值。
BOOL LPLoadEnabled(void) {
    CFStringRef domain = (__bridge CFStringRef)LPPreferencesDomain();
    if (!domain) return NO;
    if (!CFPreferencesAppSynchronize(domain)) return NO;
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("petHUD.enabled"), domain);
    BOOL enabled = value && CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue(value);
    if (value) CFRelease(value);
    return enabled;
}

BOOL LPLoadInteractive(void) {
    CFStringRef domain = (__bridge CFStringRef)LPPreferencesDomain();
    if (!domain) return YES;
    if (!CFPreferencesAppSynchronize(domain)) return YES;
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("petHUD.interactive"), domain);
    BOOL interactive = !value || CFGetTypeID(value) != CFBooleanGetTypeID() || CFBooleanGetValue(value);
    if (value) CFRelease(value);
    return interactive;
}

NSInteger LPLoadLifecycle(void) {
    CFStringRef domain = (__bridge CFStringRef)LPPreferencesDomain();
    if (!domain) return 0;
    if (!CFPreferencesAppSynchronize(domain)) return 0;
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("petHUD.lifecycle"), domain);
    NSInteger mode = 0;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) {
        double number = 0;
        if (CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &number) &&
            isfinite(number) && floor(number) == number && number >= 0 && number <= 3) mode = (NSInteger)number;
    }
    if (value) CFRelease(value);
    return mode;
}

BOOL LPSaveLifecycle(NSInteger lifecycle) {
    if (lifecycle < 0 || lifecycle > 3) return NO;
    CFStringRef domain = (__bridge CFStringRef)LPPreferencesDomain();
    if (!domain) return NO;
    CFPreferencesSetAppValue(CFSTR("petHUD.lifecycle"), (__bridge CFNumberRef)@(lifecycle), domain);
    return CFPreferencesAppSynchronize(domain);
}

static BOOL LPSaveBoolean(CFStringRef key, BOOL value) {
    CFStringRef domain = (__bridge CFStringRef)LPPreferencesDomain();
    if (!domain) return NO;
    CFPreferencesSetAppValue(key, value ? kCFBooleanTrue : kCFBooleanFalse, domain);
    return CFPreferencesAppSynchronize(domain);
}

BOOL LPLoadShowInApp(void) {
    CFStringRef domain = (__bridge CFStringRef)LPPreferencesDomain();
    if (!domain || !CFPreferencesAppSynchronize(domain)) return NO;
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("petHUD.showInApp"), domain);
    BOOL visible = value && CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue(value);
    if (value) CFRelease(value);
    return visible;
}
BOOL LPSaveShowInApp(BOOL showInApp) {
    BOOL saved = LPSaveBoolean(CFSTR("petHUD.showInApp"), showInApp);
    if (saved) LPNotifyPetAppearanceChanged();
    return saved;
}

BOOL LPSaveEnabled(BOOL enabled) { return LPSaveBoolean(CFSTR("petHUD.enabled"), enabled); }
BOOL LPSaveInteractive(BOOL interactive) { return LPSaveBoolean(CFSTR("petHUD.interactive"), interactive); }

void LPOpenDeepLink(NSString *urlString) {
    // 桌宠只能回到本应用；不把角色包或插件提供的 URL 当成任意系统动作。
    NSURLComponents *parts = [NSURLComponents componentsWithString:urlString];
    if (![parts.scheme isEqualToString:@"apelin"] || parts.user || parts.password || parts.port ||
        parts.query.length || parts.fragment.length) return;
    if (![parts.host isEqualToString:@"conversation"] && parts.host.length) return;
    if ([parts.host isEqualToString:@"conversation"]) {
        NSString *session = parts.path.lastPathComponent;
        if (![[NSUUID alloc] initWithUUIDString:session] ||
            ![parts.path isEqualToString:[@"/" stringByAppendingString:session]]) return;
    } else if (parts.path.length && ![parts.path isEqualToString:@"/"]) return;
    NSURL *url = parts.URL;
    if (!url) return;
    // 在独立 HUD 角色中使用系统工作区打开白名单深链，不走主应用的权限接口。
    Class cls = NSClassFromString(@"LSApplicationWorkspace");
    SEL workspaceSelector = NSSelectorFromString(@"defaultWorkspace");
    SEL openSelector = NSSelectorFromString(@"openURL:withOptions:");
    if (![cls respondsToSelector:workspaceSelector]) return;
    id workspace = ((id (*)(id, SEL))[cls methodForSelector:workspaceSelector])(cls, workspaceSelector);
    if ([workspace respondsToSelector:openSelector]) {
        ((BOOL (*)(id, SEL, id, id))[workspace methodForSelector:openSelector])(workspace, openSelector, url, @{});
    }
}
