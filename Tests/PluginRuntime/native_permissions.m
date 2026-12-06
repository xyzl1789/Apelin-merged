// 只用内存偏好与合成原生记录，不读取真实插件、窗口、账号或偏好文件。
#import "APPluginNativePermissions.h"
#import <CoreFoundation/CoreFoundation.h>
#import <stdio.h>

@interface APPluginRecord (NativePermissionFixture)
- (instancetype)initFixture:(NSString *)identifier digest:(NSString *)digest revision:(NSString *)revision enabled:(BOOL)enabled capabilities:(NSArray *)capabilities;
@end
// 本可执行文件不链接真实存储实现；身份类型与生产头一致，值完全由夹具构造。
@implementation APPluginRecord
@synthesize identifier = _identifier, displayName = _displayName, manifest = _manifest;
@synthesize reviewDigest = _reviewDigest, requestedCapabilities = _requestedCapabilities;
@synthesize enabled = _enabled, authorizationRevision = _authorizationRevision;
- (instancetype)initFixture:(NSString *)identifier digest:(NSString *)digest revision:(NSString *)revision enabled:(BOOL)enabled capabilities:(NSArray *)capabilities {
    if ((self = [super init])) {
        _identifier = identifier.copy; _displayName = @"原生权限夹具"; _manifest = @{@"version":@"1"};
        _reviewDigest = digest.copy; _requestedCapabilities = capabilities.copy;
        _enabled = enabled; _authorizationRevision = revision.copy;
    }
    return self;
}
@end
@interface MemoryDefaults : NSUserDefaults
@property (nonatomic) NSMutableDictionary *values;
@property (nonatomic) BOOL failNextSync;
@end
@implementation MemoryDefaults
- (instancetype)init {
    if ((self = [super initWithSuiteName:@"com.xyzl.native-permissions.fixture-only"])) _values = [NSMutableDictionary new];
    return self;
}
- (id)objectForKey:(NSString *)key { return _values[key]; }
- (void)setObject:(id)value forKey:(NSString *)key { if (value) _values[key] = value; else [_values removeObjectForKey:key]; }
- (BOOL)synchronize { BOOL success = !_failNextSync; _failNextSync = NO; return success; }
@end
static NSUInteger checks;
static void Require(BOOL value, NSString *message) {
    checks++;
    if (!value) { fprintf(stderr, "原生权限回归失败：%s\n", message.UTF8String); exit(1); }
}
static APPluginRecord *Record(NSString *identifier, NSString *digest, NSString *revision, BOOL enabled, NSArray *capabilities) {
    return [[APPluginRecord alloc] initFixture:identifier digest:digest revision:revision enabled:enabled capabilities:capabilities];
}
int main(void) {
    @autoreleasepool {
        NSString *digest = [@"a" stringByPaddingToLength:64 withString:@"a" startingAtIndex:0];
        NSString *revision = NSUUID.UUID.UUIDString;
        APPluginRecord *record = Record(@"com.xyzl.native-fixture", digest, revision, YES, @[@"native"]);
        MemoryDefaults *defaults = [MemoryDefaults new];
        APPluginNativePermissions *policy = [[APPluginNativePermissions alloc] initWithDefaults:defaults];
        NSError *error = nil;
        Require(policy && !policy.isMasterEnabled && ![policy hasGrantForRecord:record] && defaults.values.count == 0, @"初始读取不注册默认开启，也不写任何偏好");
        Require([policy setGranted:YES forRecord:record error:&error] && !error, @"人工授权冻结的摘要与原授权修订");
        Require(!policy.isMasterEnabled && ![policy hasGrantForRecord:record], @"逐插件授权不能顺便打开总开关");
        Require([policy setMasterEnabled:YES error:&error] && !error && [policy hasGrantForRecord:record], @"两层明确人工开关同时成立才允许");
        Require(![policy hasGrantForRecord:Record(record.identifier, [@"b" stringByPaddingToLength:64 withString:@"b" startingAtIndex:0], revision, YES, @[@"native"])], @"不能把同ID旧摘要授权借给更新字节");
        Require(![policy hasGrantForRecord:Record(record.identifier, digest, NSUUID.UUID.UUIDString, YES, @[@"native"])], @"停用再启用的新授权修订不能继承native许可");
        Require(![policy hasGrantForRecord:Record(@"com.xyzl.other", digest, revision, YES, @[@"native"])], @"另一个插件不共享授权");
        Require(![policy hasGrantForRecord:Record(record.identifier, digest, revision, NO, @[@"native"])], @"停用插件不因独立许可仍可调用native");
        Require(![policy hasGrantForRecord:Record(record.identifier, digest, revision, YES, @[@"tools.register"])], @"旧工具授权不自动扩成native");
        Require(![policy setGranted:YES forRecord:Record(record.identifier, digest, revision, NO, @[@"native"]) error:&error] && error, @"授权入口拒绝未启用记录");
        Require([policy setMasterEnabled:NO error:&error] && ![policy hasGrantForRecord:record], @"关闭总开关立即使所有许可不可用");
        Require([defaults.values[@"plugins.native.grants.v1"] count] == 1, @"总开关关闭不删除原授权数据");
        Require([policy setMasterEnabled:YES error:&error], @"只有再次明确打开总开关才恢复许可条件");
        for (id invalid in @[@1, @0, @"true", @[], @{}, NSNull.null]) {
            defaults.values[@"plugins.native.master.v1"] = invalid;
            Require(!policy.isMasterEnabled && ![policy hasGrantForRecord:record], @"总开关严格要求CFBoolean，数值1和文本都不是授权");
        }
        Require([policy setMasterEnabled:YES error:&error], @"明确写入可替换错误类型的总开关");
        NSMutableDictionary *grants = [defaults.values[@"plugins.native.grants.v1"] mutableCopy];
        grants[@"unknown.future"] = @[@"原样保留"];
        defaults.values[@"plugins.native.grants.v1"] = grants.copy;
        APPluginRecord *other = Record(@"com.xyzl.other", digest, revision, YES, @[@"native"]);
        Require([policy setGranted:YES forRecord:other error:&error] && [policy hasGrantForRecord:other], @"另一插件必须独立人工授权");
        Require([defaults.values[@"plugins.native.grants.v1"][@"unknown.future"] isEqual:@[@"原样保留"]], @"保存不丢未知条目");
        Require([policy setGranted:NO forRecord:record error:&error] && ![policy hasGrantForRecord:record] && [policy hasGrantForRecord:other], @"撤销只影响明确目标，其他插件保留");
        Require([policy removeGrantForIdentifier:record.identifier error:&error] && !error, @"重复撤销幂等");
        Require([policy setGranted:YES forRecord:record error:&error], @"重新人工确认同一记录");
        defaults.failNextSync = YES;
        Require(![policy setMasterEnabled:YES error:&error] && error && !policy.isMasterEnabled && ![policy hasGrantForRecord:record], @"同步失败时拒绝缓存中的true，不误报成功");
        Require([policy setMasterEnabled:YES error:&error] && [policy hasGrantForRecord:record], @"明确重试成功后解除总开关不确定栅栏");
        defaults.failNextSync = YES;
        Require(![policy setGranted:YES forRecord:record error:&error] && error && ![policy hasGrantForRecord:record], @"授权写入失败即使缓存已改也不能授予");
        Require([policy hasGrantForRecord:other], @"单条授权失败不夺走其他已确认许可");
        Require([policy setGranted:YES forRecord:record error:&error] && [policy hasGrantForRecord:record], @"人工重试成功后解除该插件不确定状态");
        defaults.failNextSync = YES;
        Require(![policy removeGrantForIdentifier:record.identifier error:&error] && error && ![policy hasGrantForRecord:record], @"撤销同步失败仍拒绝当前进程继续使用");
        Require([policy setGranted:YES forRecord:record error:&error], @"再次明确授权仍须经过保存确认");
        id preserved = @[@"损坏状态仍保留"];
        defaults.values[@"plugins.native.grants.v1"] = preserved;
        Require(![policy hasGrantForRecord:record], @"损坏授权列表默认关闭");
        Require(![policy setGranted:YES forRecord:record error:&error] && error && defaults.values[@"plugins.native.grants.v1"] == preserved, @"不把损坏列表用空授权覆盖");
        Require(![policy removeGrantForIdentifier:record.identifier error:&error] && error && defaults.values[@"plugins.native.grants.v1"] == preserved, @"撤销也不悄悄清除损坏原数据");
        defaults.values[@"plugins.native.grants.v1"] = @{};
        for (NSString *invalid in @[@"../outside", @"com.xyzl/other", @"UPPER", @"", @"a..b", @"a__b"]) {
            Require(![policy removeGrantForIdentifier:invalid error:&error] && error, @"拒绝非法或混淆插件标识");
        }
        NSMutableDictionary *full = [NSMutableDictionary new];
        for (NSUInteger index = 0; index < 256; index++) full[[NSString stringWithFormat:@"reserved.%lu", (unsigned long)index]] = @[@"保留"];
        defaults.values[@"plugins.native.grants.v1"] = full.copy;
        Require(![policy setGranted:YES forRecord:record error:&error] && error && [defaults.values[@"plugins.native.grants.v1"] count] == 256, @"达到上限不清空旧授权腾位置");
        for (NSString *badDigest in @[@"a", [digest uppercaseString], [@"z" stringByPaddingToLength:64 withString:@"z" startingAtIndex:0]]) {
            Require(![policy setGranted:YES forRecord:Record(record.identifier, badDigest, revision, YES, @[@"native"]) error:&error] && error, @"授权摘要必须为完整规范64位十六进制");
        }
        Require(![policy setGranted:YES forRecord:Record(record.identifier, digest, @"not-a-revision", YES, @[@"native"]) error:&error] && error, @"无真实UUID修订的记录不能授权");
        printf("原生能力人工授权 %lu 项断言通过；只用内存偏好，不运行生产插件。\n", (unsigned long)checks);
    }
    return 0;
}
