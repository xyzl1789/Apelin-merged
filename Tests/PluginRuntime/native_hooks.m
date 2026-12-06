// SPDX-License-Identifier: MIT
// 合成 UIView 子类方法验证，不查询真实窗口或读取屏幕。
#import "APPluginNativeSession.h"
#import "APPluginNativeHooks.h"
#import "APPluginNativePolicy.h"
#import <objc/runtime.h>
#import <stdio.h>
#import <stdlib.h>
@interface APNativeHookFixture : UIView
@property(nonatomic) NSUInteger calls;
@property(nonatomic, strong) NSString *storedText;
- (NSString *)text;
- (void)setText:(NSString *)text;
@end
@implementation APNativeHookFixture
- (void)layoutSubviews { self.calls++; }
- (NSString *)text { return _storedText; }
- (void)setText:(NSString *)text { _storedText = text; self.calls++; }
@end
@interface APNativeLabelFixture : UILabel
@property(nonatomic) NSUInteger calls;
@end
@implementation APNativeLabelFixture
- (void)layoutSubviews { self.calls++; }
- (void)setText:(NSString *)text { [super setText:text]; self.calls++; }
- (NSString *)text { return [super text]; }
@end
@interface APNativeHookChild : APNativeLabelFixture
@end
@implementation APNativeHookChild
@end
static NSUInteger checks;
static void Check(BOOL ok, NSString *message) { checks++; if (!ok) { fprintf(stderr, "失败：%s\n", message.UTF8String); exit(1); } }
static APPluginNativeSession *Session(UIView *root) { return [[APPluginNativeSession alloc] initWithPluginIdentifier:NSUUID.UUID.UUIDString reviewDigest:@"审阅" instanceID:NSUUID.UUID.UUIDString roots:^NSArray *{ return @[root]; } authorization:^BOOL{ return YES; }]; }
static id Op(APPluginNativeSession *s, NSString *operation, NSDictionary *payload) { NSError *error; id answer = [s executeOperation:operation payload:payload error:&error]; Check(answer && !error, [NSString stringWithFormat:@"%@ 应成功：%@", operation, error.localizedDescription]); return answer; }
static void Deny(APPluginNativeSession *s, NSString *operation, NSDictionary *payload) { NSError *error; Check(![s executeOperation:operation payload:payload error:&error] && error != nil, [operation stringByAppendingString:@" 必须拒绝"]); }
static NSDictionary *Hook(NSString *identifier, NSString *selector, NSString *signature, NSString *mode) { return @{@"id":identifier, @"class":NSStringFromClass(APNativeLabelFixture.class), @"selector":selector, @"signature":signature, @"mode":mode}; }
static void TestModes(void) {
    APNativeLabelFixture *view = [APNativeLabelFixture new]; APPluginNativeSession *s = Session(view);
    for (NSString *mode in @[@"before", @"after", @"replace"]) {
        view.calls = 0;
        Op(s, @"hook", Hook(@"无参", @"layoutSubviews", @"v", mode));
        [view layoutSubviews]; NSArray *events = [s drainEvents];
        Check(events.count == 1 && [events[0][@"id"] isEqual:@"无参"], @"v hook 排队一个异步事件");
        Check(view.calls == ([mode isEqual:@"replace"] ? 0U : 1U), @"v before/after 保留原调用，replace 抑制");
        Op(s, @"unhook", @{@"id":@"无参"}); [view layoutSubviews]; Check(view.calls == ([mode isEqual:@"replace"] ? 1U : 2U), @"unhook 真实恢复原 IMP");
    }
    for (NSString *mode in @[@"before", @"after", @"replace"]) {
        view.calls = 0; view.text = @"原文"; NSUInteger baseline = view.calls;
        Op(s, @"hook", Hook(@"对象入参", @"setText:", @"vo", mode));
        view.text = @"事件参数"; NSArray *events = [s drainEvents];
        Check(events.count == 1 && [events[0][@"payload"][@"args"][0] isEqual:@"事件参数"], @"vo 真实对象参数按 JSON 排队");
        Check([view.text isEqual:[mode isEqual:@"replace"] ? @"原文" : @"事件参数"], @"vo replace 不等待 JS 同步返回");
        Check(view.calls == baseline + ([mode isEqual:@"replace"] ? 0U : 1U), @"vo 原调用次数正确");
        Op(s, @"unhook", @{@"id":@"对象入参"});
    }
    for (NSString *mode in @[@"before", @"after", @"replace"]) {
        view.text = @"getter 原文";
        Op(s, @"hook", Hook(@"对象返回", @"text", @"o", mode)); NSString *text = view.text;
        Check([mode isEqual:@"replace"] ? text == nil : [text isEqual:@"getter 原文"], @"o replace 返回 nil，非同步 JS 值");
        Check([s drainEvents].count == 1, @"o hook 排队异步事件"); Op(s, @"unhook", @{@"id":@"对象返回"});
    }
    [s restore];
}
static void TestIsolationAndRollback(void) {
    APNativeLabelFixture *view = [APNativeLabelFixture new]; APNativeLabelFixture *outside = [APNativeLabelFixture new];
    APPluginNativeSession *a = Session(view); APPluginNativeSession *b = Session(view);
    IMP original = class_getMethodImplementation(APNativeLabelFixture.class, @selector(layoutSubviews));
    Op(a, @"hook", Hook(@"甲", @"layoutSubviews", @"v", @"replace"));
    Deny(b, @"hook", Hook(@"乙", @"layoutSubviews", @"v", @"after"));
    outside.calls = 0; [outside layoutSubviews]; Check(outside.calls == 1 && ![a drainEvents].count, @"根以外的同类对象始终走原实现");
    APPluginNativeSetProtectedRoot(view, YES); view.calls = 0; [view layoutSubviews]; Check(view.calls == 1 && ![a drainEvents].count, @"标记保护后 hook 即刻失效"); APPluginNativeSetProtectedRoot(view, NO);
    [a restore]; Check(class_getMethodImplementation(APNativeLabelFixture.class, @selector(layoutSubviews)) == original, @"restore 恢复精确 IMP");
    Op(b, @"hook", Hook(@"乙", @"layoutSubviews", @"v", @"replace"));
    [a restore]; view.calls = 0; [view layoutSubviews]; Check(view.calls == 0 && [b drainEvents].count == 1, @"旧实例再次停用不会覆盖新实例 hook");
    [b revoke]; [view layoutSubviews]; Check(view.calls == 1, @"revoke 后真实恢复方法");
    APPluginNativeSession *c = Session(view);
    Deny(c, @"hook", @{@"class":NSStringFromClass(APNativeHookChild.class), @"selector":@"layoutSubviews", @"signature":@"v"});
    Deny(c, @"hook", Hook(@"错签名", @"setText:", @"v", @"after"));
    Deny(c, @"hook", Hook(@"错模式", @"layoutSubviews", @"v", @"同步"));
    Deny(c, @"hook", @{@"class":@"NSObject", @"selector":@"description", @"signature":@"o"});
    Deny(c, @"hook", @{@"class":NSStringFromClass(APNativeHookFixture.class), @"selector":@"text", @"signature":@"o"});
    [c restore];
}
static void ExternalLayout(id object, SEL selector) { (void)selector; [(APNativeLabelFixture *)object setCalls:999]; }
static void TestExternalChange(void) {
    APNativeLabelFixture *view = [APNativeLabelFixture new]; APPluginNativeSession *s = Session(view);
    Method method = class_getInstanceMethod(APNativeLabelFixture.class, @selector(layoutSubviews)); IMP original = method_getImplementation(method);
    Op(s, @"hook", Hook(@"外部", @"layoutSubviews", @"v", @"after")); method_setImplementation(method, (IMP)ExternalLayout);
    [s restore]; Check(method_getImplementation(method) == (IMP)ExternalLayout, @"回滚不覆盖外部后来安装的 IMP");
    method_setImplementation(method, original);
}
static void TestThreadAndPropertyConflict(void) {
    APNativeLabelFixture *view = [APNativeLabelFixture new]; view.accessibilityIdentifier = @"标签"; view.text = @"原文";
    APPluginNativeSession *a = Session(view); APPluginNativeSession *b = Session(view);
    NSNumber *h = Op(a, @"query", @{})[@"views"][0][@"handle"];
    Op(a, @"set", @{@"handle":h, @"key":@"text", @"value":@"甲属性"});
    Op(b, @"hook", Hook(@"乙替换", @"setText:", @"vo", @"replace"));
    Op(a, @"set", @{@"handle":h, @"key":@"text", @"value":@"甲继续"}); Check([view.text isEqual:@"甲继续"] && ![b drainEvents].count, @"其他 hook 不能截断已有属性所有者");
    [a restore]; [b restore]; Check([view.text isEqual:@"原文"], @"跨实例 hook 下原值精确恢复");
    APPluginNativeSession *s = Session(view);
    NSNumber *sh = Op(s, @"query", @{})[@"views"][0][@"handle"];
    Op(s, @"hook", Hook(@"替换 getter", @"text", @"o", @"replace"));
    Op(s, @"set", @{@"handle":sh, @"key":@"text", @"value":@"新文"});
    [s restore]; Check([view.text isEqual:@"原文"], @"替换 getter 不污染属性快照原值");
    APPluginNativeSession *threadSession = Session(view); Op(threadSession, @"hook", Hook(@"后台", @"layoutSubviews", @"v", @"replace"));
    view.calls = 0; dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ [view layoutSubviews]; dispatch_semaphore_signal(done); });
    Check(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0, @"后台调用不等待主线程或 JS");
    Check(view.calls == 1 && ![threadSession drainEvents].count, @"非主线程方法保持原调用且不读取 UI"); [threadSession restore];
}
static void TestRegistryOrderingAndConcurrency(void) {
    APNativeLabelFixture *view = [APNativeLabelFixture new]; APPluginNativeHooks *registry = [[APPluginNativeHooks alloc] initWithOwnerToken:@"合成独占令牌"];
    for (NSString *mode in @[@"before", @"after", @"replace"]) {
        __block NSUInteger atFire = NSNotFound; view.calls = 0; NSError *error;
        Check([registry installID:@"顺序" className:NSStringFromClass(view.class) selector:@"layoutSubviews" mode:mode signature:@"v" filter:^BOOL(id target) { return target == view; } emit:^(__unused NSString *identifier, __unused NSArray *arguments) { atFire = view.calls; } error:&error], @"直接注册表安装成功");
        [view layoutSubviews]; Check(atFire == ([mode isEqual:@"after"] ? 1U : 0U), @"before/after/replace 事件顺序符合原调用边界"); [registry restore];
    }
    dispatch_semaphore_t start = dispatch_semaphore_create(0); dispatch_semaphore_t done = dispatch_semaphore_create(0); view.calls = 0;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ @autoreleasepool { dispatch_semaphore_wait(start, DISPATCH_TIME_FOREVER); for (NSUInteger i = 0; i < 10000; i++) [view layoutSubviews]; dispatch_semaphore_signal(done); } });
    dispatch_semaphore_signal(start);
    for (NSUInteger i = 0; i < 200; i++) {
        NSError *error; Check([registry installID:@"竞争" className:NSStringFromClass(view.class) selector:@"layoutSubviews" mode:@"replace" signature:@"v" filter:^BOOL(__unused id target) { return YES; } emit:^(__unused NSString *identifier, __unused NSArray *arguments) { } error:&error], @"并发替换期间注册成功");
        [registry restore];
    }
    Check(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0 && view.calls == 10000, @"后台读 IMP 与主线程撤销竞争不悬挂、不释放在途跳板、不吞原调用");
    APPluginNativeSession *s = Session(view); Op(s, @"hook", Hook(@"清队列", @"layoutSubviews", @"v", @"after")); [view layoutSubviews]; Op(s, @"unhook", @{@"id":@"清队列"}); Check(![s drainEvents].count, @"unhook 清除已排队事件"); [s restore];
}
int main(void) { @autoreleasepool { TestModes(); TestIsolationAndRollback(); TestExternalChange(); TestThreadAndPropertyConflict(); TestRegistryOrderingAndConcurrency(); printf("原生方法离屏回归通过：%lu 项检查。\n", (unsigned long)checks); return 0; } }
