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
static NSDictionary *HookForClass(Class cls, NSString *identifier, NSString *selector, NSString *signature, NSString *mode) { return @{ @"id":identifier, @"class":NSStringFromClass(cls), @"selector":selector, @"signature":signature, @"mode":mode}; }
static NSDictionary *Hook(NSString *identifier, NSString *selector, NSString *signature, NSString *mode) { return HookForClass(APNativeLabelFixture.class, identifier, selector, signature, mode); }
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
    Check(APNativeHookAllowed(APNativeHookChild.class, @"layoutSubviews", @"v"), @"安全表允许子类使用继承的视觉 selector");
    Deny(c, @"hook", Hook(@"错签名", @"setText:", @"v", @"after"));
    Deny(c, @"hook", Hook(@"错模式", @"layoutSubviews", @"v", @"同步"));
    Deny(c, @"hook", @{@"class":@"NSObject", @"selector":@"description", @"signature":@"o"});
    Deny(c, @"hook", @{@"class":NSStringFromClass(APNativeHookFixture.class), @"selector":@"text", @"signature":@"o"});
    [c restore];
}
static void ExternalLayout(id object, SEL selector) { (void)selector; [(APNativeLabelFixture *)object setCalls:999]; }
static void TestInheritedSubclassHook(void) {
    APNativeLabelFixture *root = [APNativeLabelFixture new];
    APNativeHookChild *child = [APNativeHookChild new]; [root addSubview:child];
    SEL selector = @selector(layoutSubviews);
    Method parentMethod = class_getInstanceMethod(APNativeLabelFixture.class, selector);
    APPluginNativeSession *childSession = Session(child);
    NSDictionary *childHook = @{@"id":@"子类继承", @"class":NSStringFromClass(APNativeHookChild.class),
        @"selector":@"layoutSubviews", @"signature":@"v", @"mode":@"after"};
    Op(childSession, @"hook", childHook);
    Check(class_getInstanceMethod(APNativeHookChild.class, selector) != parentMethod, @"继承方法只在目标子类添加本地转发槽");
    child.calls = 0; [child layoutSubviews];
    Check(child.calls == 1 && [childSession drainEvents].count == 1, @"继承方法对子类实例触发一次且保留父类实现");
    [root layoutSubviews];
    Check(root.calls == 1 && ![childSession drainEvents].count, @"父类实例不会被子类 hook 捕获");

    APPluginNativeSession *parentSession = Session(root);
    Deny(parentSession, @"hook", Hook(@"同链冲突", @"layoutSubviews", @"v", @"after"));
    [childSession restore];
    child.calls = 0; [child layoutSubviews];
    Check(child.calls == 1 && ![childSession drainEvents].count, @"子类撤销后本地槽只做无事件转发");
    Op(parentSession, @"hook", Hook(@"父类后挂", @"layoutSubviews", @"v", @"after"));
    child.calls = 0; [child layoutSubviews];
    Check(child.calls == 1 && [parentSession drainEvents].count == 1, @"空闲子类槽仍跟随之后安装的父类 hook");
    [parentSession restore];
    child.calls = 0; [child layoutSubviews];
    Check(child.calls == 1 && ![parentSession drainEvents].count, @"父类 hook 撤销后子类转发回原实现");
}

static void TestInheritedSignaturesAndReinstall(void) {
    APNativeHookChild *view = [APNativeHookChild new]; APNativeHookChild *outside = [APNativeHookChild new];
    APPluginNativeSession *s = Session(view); Class cls = APNativeHookChild.class;
    IMP parentLayout = class_getMethodImplementation(APNativeLabelFixture.class, @selector(layoutSubviews));
    IMP parentSetter = class_getMethodImplementation(APNativeLabelFixture.class, @selector(setText:));
    IMP parentGetter = class_getMethodImplementation(APNativeLabelFixture.class, @selector(text));
    for (NSString *mode in @[@"before", @"after", @"replace"]) {
        view.calls = 0;
        Op(s, @"hook", HookForClass(cls, @"继承布局", @"layoutSubviews", @"v", mode));
        [view layoutSubviews];
        Check(view.calls == ([mode isEqual:@"replace"] ? 0U : 1U) && [s drainEvents].count == 1, @"继承 v 三模式保留调用边界且只产生一个事件");
        outside.calls = 0; [outside layoutSubviews];
        Check(outside.calls == 1 && ![s drainEvents].count, @"根以外同一子类的实例不受继承 hook 影响");
        APPluginNativeSetProtectedRoot(view, YES); view.calls = 0; [view layoutSubviews];
        Check(view.calls == 1 && ![s drainEvents].count, @"继承 hook 同样即时避让受保护子树");
        APPluginNativeSetProtectedRoot(view, NO);
        Op(s, @"unhook", @{@"id":@"继承布局"}); view.calls = 0; [view layoutSubviews];
        Check(view.calls == 1 && ![s drainEvents].count, @"继承 v 解除后无事件转发，允许下一次重新安装");
    }
    for (NSString *mode in @[@"before", @"after", @"replace"]) {
        view.text = @"原文"; view.calls = 0;
        Op(s, @"hook", HookForClass(cls, @"继承入参", @"setText:", @"vo", mode));
        view.text = @"事件参数"; NSArray *events = [s drainEvents];
        Check(events.count == 1 && [events[0][@"payload"][@"args"][0] isEqual:@"事件参数"], @"继承 vo 三模式精确排队对象参数");
        Check([view.text isEqual:[mode isEqual:@"replace"] ? @"原文" : @"事件参数"] && view.calls == ([mode isEqual:@"replace"] ? 0U : 1U), @"继承 setter 三模式保留或抑制父实现");
        Op(s, @"unhook", @{@"id":@"继承入参"}); view.calls = 0; view.text = @"撤销后";
        Check(view.calls == 1 && [view.text isEqual:@"撤销后"] && ![s drainEvents].count, @"继承 setter 解除后恢复原调用");
    }
    for (NSString *mode in @[@"before", @"after", @"replace"]) {
        view.text = @"原文"; outside.text = @"外部原文";
        Op(s, @"hook", HookForClass(cls, @"继承返回", @"text", @"o", mode)); NSString *answer = view.text;
        Check([mode isEqual:@"replace"] ? answer == nil : [answer isEqual:@"原文"], @"继承 getter 三模式返回父实现或空值");
        Check([s drainEvents].count == 1, @"继承 getter 三模式只产生一个事件");
        Check([outside.text isEqual:@"外部原文"] && ![s drainEvents].count, @"继承 getter 不影响根以外实例");
        Op(s, @"unhook", @{@"id":@"继承返回"});
        Check([view.text isEqual:@"原文"] && ![s drainEvents].count, @"继承 getter 解除后恢复父实现");
    }
    Check(class_getMethodImplementation(APNativeLabelFixture.class, @selector(layoutSubviews)) == parentLayout && class_getMethodImplementation(APNativeLabelFixture.class, @selector(setText:)) == parentSetter && class_getMethodImplementation(APNativeLabelFixture.class, @selector(text)) == parentGetter, @"三种继承签名的安装解除始终不改写父类 IMP");
    NSDictionary *payload = HookForClass(cls, @"撤销重挂", @"layoutSubviews", @"v", @"after");
    Op(s, @"hook", payload); [s revoke]; view.calls = 0; [view layoutSubviews];
    Check(view.calls == 1 && ![s drainEvents].count, @"继承 hook 撤销后无事件转发");
    APPluginNativeSession *next = Session(view); Op(next, @"hook", payload);
    [s restore]; view.calls = 0; [view layoutSubviews];
    Check(view.calls == 1 && [next drainEvents].count == 1, @"旧实例再次恢复不覆盖新实例继承 hook");
    [next restore]; view.calls = 0; [view layoutSubviews];
    Check(view.calls == 1 && ![next drainEvents].count, @"新实例停用后继承方法恢复无事件转发");
}
static void TestInheritedExternalChange(void) {
    APNativeHookChild *view = [APNativeHookChild new]; APPluginNativeSession *s = Session(view);
    SEL selector = @selector(layoutSubviews); Method parent = class_getInstanceMethod(APNativeLabelFixture.class, selector);
    IMP original = method_getImplementation(parent);
    NSDictionary *payload = HookForClass(APNativeHookChild.class, @"继承外部", @"layoutSubviews", @"v", @"after");
    Op(s, @"hook", payload); method_setImplementation(parent, (IMP)ExternalLayout);
    view.calls = 0; [view layoutSubviews];
    Check(view.calls == 999 && [s drainEvents].count == 1, @"活动继承槽跟随父类外部替换，不冻结旧 IMP");
    [s restore]; view.calls = 0; [view layoutSubviews];
    Check(view.calls == 999 && ![s drainEvents].count, @"停用继承槽继续跟随父类外部替换且无事件");
    Op(s, @"hook", payload); view.calls = 0; [view layoutSubviews];
    Check(view.calls == 999 && [s drainEvents].count == 1, @"父类外部替换后仍可重新安装子类局部 hook");
    Method local = class_getInstanceMethod(APNativeHookChild.class, selector); IMP trampoline = method_getImplementation(local);
    method_setImplementation(local, (IMP)ExternalLayout); [s restore];
    Check(method_getImplementation(local) == (IMP)ExternalLayout, @"子类局部实现被外部替换后撤销不得覆盖它");
    Deny(s, @"hook", payload);
    method_setImplementation(local, trampoline); method_setImplementation(parent, original);
    Op(s, @"hook", payload); view.calls = 0; [view layoutSubviews];
    Check(view.calls == 1 && [s drainEvents].count == 1, @"外部夹具还原后子类局部 hook 可重新安装");
    [s restore]; view.calls = 0; [view layoutSubviews];
    Check(view.calls == 1 && ![s drainEvents].count, @"外部替换回归收尾后只调用父类原实现");
}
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
static void TestRegistryOrderingAndConcurrency(Class fixtureClass) {
    APNativeLabelFixture *view = [fixtureClass new]; APPluginNativeHooks *registry = [[APPluginNativeHooks alloc] initWithOwnerToken:@"合成独占令牌"];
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
    APPluginNativeSession *s = Session(view); Op(s, @"hook", HookForClass(fixtureClass, @"清队列", @"layoutSubviews", @"v", @"after")); [view layoutSubviews]; Op(s, @"unhook", @{@"id":@"清队列"}); Check(![s drainEvents].count, @"unhook 清除已排队事件"); [s restore];
}
int main(void) { @autoreleasepool { TestModes(); TestIsolationAndRollback(); TestInheritedSubclassHook(); TestInheritedSignaturesAndReinstall(); TestInheritedExternalChange(); TestExternalChange(); TestThreadAndPropertyConflict(); TestRegistryOrderingAndConcurrency(APNativeLabelFixture.class); TestRegistryOrderingAndConcurrency(APNativeHookChild.class); printf("原生方法离屏回归通过：%lu 项检查。\n", (unsigned long)checks); return 0; } }
