// 编译生产 LPSettings.m，仅把 CFPreferences/notify 和 bundle 标识替换为进程内依赖。
#import "settings_dependencies.h"
#import "LPSettings.h"
#import <math.h>
#import <stdio.h>

static unsigned checks;
static NSMutableDictionary *values;
static BOOL synchronizeOK = YES;
static BOOL hasDomain = YES;
static unsigned notifications;
static void Require(BOOL value, const char *message) {
    checks++;
    if (!value) { fprintf(stderr, "桌宠设置回归失败：%s\n", message); exit(1); }
}
@implementation LPPetTestBundle
+ (instancetype)mainBundle { static id instance; if (!instance) instance = [self new]; return instance; }
- (NSString *)bundleIdentifier { return hasDomain ? @"com.xyzl.pet-settings-regression" : nil; }
@end
static void CheckDomain(CFStringRef domain) {
    Require([(__bridge NSString *)domain isEqualToString:@"com.xyzl.pet-settings-regression"], "只访问指定测试域");
}
Boolean LPPetTestSynchronize(CFStringRef domain) { CheckDomain(domain); return synchronizeOK; }
CFPropertyListRef LPPetTestCopyValue(CFStringRef key, CFStringRef domain) {
    CheckDomain(domain);
    id value = values[(__bridge NSString *)key];
    return value ? CFBridgingRetain(value) : NULL;
}
CFDictionaryRef LPPetTestCopyMultiple(CFArrayRef keys, CFStringRef domain, CFStringRef user, CFStringRef host) {
    CheckDomain(domain);
    Require(!keys && CFEqual(user, kCFPreferencesCurrentUser) && CFEqual(host, kCFPreferencesAnyHost), "固定偏好范围");
    return (__bridge_retained CFDictionaryRef)values.copy;
}
void LPPetTestSetValue(CFStringRef key, CFPropertyListRef value, CFStringRef domain) {
    CheckDomain(domain);
    Require(value != NULL, "设置接口不删除任意键");
    values[(__bridge NSString *)key] = (__bridge id)value;
}
void LPPetTestSetMultiple(CFDictionaryRef changes, CFArrayRef removed, CFStringRef domain, CFStringRef user, CFStringRef host) {
    CheckDomain(domain);
    Require(!removed && CFEqual(user, kCFPreferencesCurrentUser) && CFEqual(host, kCFPreferencesAnyHost), "字段更新不删除其他设置");
    [values addEntriesFromDictionary:(__bridge NSDictionary *)changes];
}
uint32_t LPPetTestNotify(const char *name) {
    Require(strcmp(name, "com.xyzl.apelin/pet-appearance-changed") == 0, "只能发送桌宠外观通知");
    notifications++;
    return 0;
}
static void Reset(void) {
    values = [@{@"unrelated.background": @YES, @"unrelated.notifications": @NO} mutableCopy];
    synchronizeOK = YES; hasDomain = YES; notifications = 0;
}
static void MasterAndLifecycle(void) {
    Reset();
    Require(!LPLoadEnabled(), "缺失总开关默认关闭");
    for (id wrong in @[@1, @(-1), @"true", @[], @{}, NSNull.null]) {
        values[@"petHUD.enabled"] = wrong;
        Require(!LPLoadEnabled(), "非布尔值不能开启");
    }
    Require(LPSaveEnabled(YES) && LPLoadEnabled(), "显式布尔开启并回读");
    synchronizeOK = NO;
    Require(!LPLoadEnabled(), "总开关同步失败关闭");
    Require(!LPSaveEnabled(YES), "写入失败必须回报失败");
    Require(!LPSaveInteractive(NO) && !LPSaveLifecycle(2), "交互和模式写入失败可识别");
    Require(!LPSaveAvatarID(@"builtin.whale") && notifications == 0, "失败不得通知外观成功");
    Require(!LPSaveFields(LPDefaultSettings(), LPFieldSize) && notifications == 0, "字段写入失败不得通知");
    synchronizeOK = YES;
    Require(LPSaveEnabled(NO) && !LPLoadEnabled(), "显式关闭可回读");
    Require(LPSaveInteractive(NO) && !LPLoadInteractive(), "关闭交互可回读");
    for (NSInteger mode = 0; mode <= 3; mode++) {
        Require(LPSaveLifecycle(mode) && LPLoadLifecycle() == mode, "四种生命周期往返一致");
        Require(!LPLoadEnabled(), "修改模式不能开启总开关");
    }
    Require(!LPSaveLifecycle(-1) && !LPSaveLifecycle(4) && LPLoadLifecycle() == 3, "非法模式不写入");
    for (id wrong in @[@YES, @(-1), @4, @1.5, @(NAN), @(INFINITY), @"2"]) {
        values[@"petHUD.lifecycle"] = wrong;
        Require(LPLoadLifecycle() == 0, "畸形模式安全回退");
    }
    hasDomain = NO;
    Require(!LPLoadEnabled() && !LPSaveEnabled(YES) && !LPSaveLifecycle(1), "无域不能开启或写入");
    Require(!LPSaveSettings(LPDefaultSettings()) && !LPSaveAvatarID(@"builtin.cat"), "无域不写外观");
}
static void FieldsAndReadback(void) {
    Reset();
    LPSettings saved = LPDefaultSettings();
    Require(LPSaveSettings(saved) && notifications == 1, "外观保存返回成功并通知一次");
    Require(LPChangedFields(saved, LPLoadSettings()) == 0, "全部外观往返一致");
    saved.size = 101; saved.x = 0.1; saved.y = 0.2;
    Require(LPSaveFields(saved, LPFieldSize), "只写选中字段");
    LPSettings result = LPLoadSettings();
    Require(result.size == 101 && result.x == 0.82 && result.y == 0.68, "大小更新不覆盖拖动位置");
    saved.x = 0.4; saved.edge = 0;
    Require(LPSaveFields(saved, LPFieldHorizontal | LPFieldEdge), "水平位置和取消贴边一起保存");
    result = LPLoadSettings();
    Require(result.x == 0.4 && result.edge == 0 && result.y == 0.68, "位置更新不覆盖其他字段");
    unsigned count = notifications;
    Require(!LPSaveFields(saved, (LPFieldMask)(1u << 30)) && notifications == count, "未知字段不可写入");
    values[@"petHUD.size"] = @YES; values[@"petHUD.fps"] = @"16"; values[@"petHUD.x"] = @(NAN);
    result = LPLoadSettings();
    Require(result.size == 80 && result.fps == 9 && result.x == 0.82, "布尔、字符串、非有限数字拒绝");
    synchronizeOK = NO;
    result = LPLoadSettings();
    Require(LPChangedFields(result, LPDefaultSettings()) == 0, "同步失败不显示未确认的外观");
    synchronizeOK = YES;
    Require(LPSaveAvatarID(@"builtin.whale") && [LPLoadAvatarID() isEqualToString:@"builtin.whale"], "角色写入回读");
    values[@"petHUD.avatarID"] = @YES;
    Require([LPLoadAvatarID() isEqualToString:@"builtin.cat"], "畸形角色回退");
    Require([values[@"unrelated.background"] isEqual:@YES] && [values[@"unrelated.notifications"] isEqual:@NO], "后台与通知键保持原样");
    Require(!LPLoadEnabled() && values[@"petHUD.enabled"] == nil, "外观和角色从不写总开关");
}
static void AppearanceRefresh(void) {
    Reset();
    NSDictionary *before = values.copy;
    LPNotifyPetAppearanceChanged();
    Require([values isEqualToDictionary:before] && notifications == 1, "仅刷新通知不写入任何偏好");
    Require(!LPLoadEnabled(), "外观刷新不能开启桌宠");
    synchronizeOK = NO;
    LPNotifyPetAppearanceChanged();
    Require([values isEqualToDictionary:before] && notifications == 2, "目录刷新不借偏好同步重写角色");
}
static void NewBehaviorFields(void) {
    Reset();
    Require(!LPLoadShowInApp(), "应用内默认隐藏");
    for (id wrong in @[@1, @"true", NSNull.null]) {
        values[@"petHUD.showInApp"] = wrong;
        Require(!LPLoadShowInApp(), "应用内显示只接受真布尔值");
    }
    Require(LPSaveShowInApp(YES) && LPLoadShowInApp() && notifications == 1, "应用内显示回读并发外观通知");
    Require(!LPLoadEnabled(), "应用内显示不能开启总开关");
    LPSettings next = LPDefaultSettings();
    next.idleOpacity = 0.55; next.edgeDocking = 0; next.lockPosition = 1; next.tapAction = LPTapOpenMenu;
    LPFieldMask fields = LPFieldIdleOpacity | LPFieldEdgeDocking | LPFieldLockPosition | LPFieldTapAction;
    Require(LPSaveFields(next, fields), "写入新版行为字段");
    LPSettings readback = LPLoadSettings();
    Require(readback.idleOpacity == 0.55 && readback.edgeDocking == 0 && readback.lockPosition == 1 &&
            readback.tapAction == LPTapOpenMenu && readback.size == 80 && readback.x == 0.82,
            "行为往返不覆盖旧位置和尺寸");
    unsigned count = notifications;
    next.suppressed = 1;
    Require(!LPSaveFields(next, LPFieldSuppressed) && notifications == count && !values[@"petHUD.suppressed"],
            "认证显示抑制只保留内存，不能写成下次启动的持久授权");
    values[@"petHUD.suppressed"] = @1;
    Require(LPLoadSettings().suppressed == 0, "旧盘中抑制值不能覆盖当前后台状态");
    values[@"petHUD.idleOpacity"] = @YES; values[@"petHUD.edgeDocking"] = @YES;
    values[@"petHUD.lockPosition"] = @YES; values[@"petHUD.tapAction"] = @YES;
    readback = LPLoadSettings();
    Require(readback.idleOpacity == 1 && readback.edgeDocking == 1 && readback.lockPosition == 0 &&
            readback.tapAction == LPTapToggleBubble, "数字偏好拒绝布尔类型混淆");
    synchronizeOK = NO;
    Require(!LPLoadShowInApp() && !LPSaveShowInApp(YES) && notifications == count,
            "显示同步失败不能发成功通知或返回真值");
}
int main(void) {
    @autoreleasepool {
        MasterAndLifecycle(); FieldsAndReadback(); AppearanceRefresh(); NewBehaviorFields();
        printf("生产桌宠偏好（内存依赖）：%u 项断言通过；未访问真实偏好或系统通知。\n", checks);
    }
    return 0;
}
