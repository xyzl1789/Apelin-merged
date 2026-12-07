// SPDX-License-Identifier: MIT
// 离屏回归：只构造本测试进程的 UIView 树，不访问 UIApplication、窗口或系统服务。
#import "APPluginNativeSession.h"
#import "APPluginNativePolicy.h"
#import "APPluginNativeValues.h"
#import <objc/runtime.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdlib.h>
#import <unistd.h>
#import <math.h>
static NSUInteger checks;
static void Check(BOOL condition, NSString *message) { checks++; if (!condition) { fprintf(stderr, "失败：%s\n", message.UTF8String); exit(1); } }
static APPluginNativeSession *Session(UIView *root) {
    return [[APPluginNativeSession alloc] initWithPluginIdentifier:NSUUID.UUID.UUIDString reviewDigest:@"离屏审阅摘要" instanceID:NSUUID.UUID.UUIDString roots:^NSArray *{ return @[root]; } authorization:^BOOL{ return YES; }];
}
static id Op(APPluginNativeSession *session, NSString *op, NSDictionary *payload) {
    NSError *error; id answer = [session executeOperation:op payload:payload error:&error];
    Check(answer && !error, [NSString stringWithFormat:@"%@ 应成功：%@", op, error.localizedDescription]); return answer;
}
static void Deny(APPluginNativeSession *session, NSString *op, NSDictionary *payload) {
    NSError *error; id answer = [session executeOperation:op payload:payload error:&error]; Check(!answer && error, [op stringByAppendingString:@" 必须安全拒绝"]);
}
static NSNumber *ViewHandle(APPluginNativeSession *session, NSString *identifier) {
    NSArray *views = Op(session, @"query", @{@"match":@{@"identifier":identifier}})[@"views"];
    Check(views.count == 1, @"查询唯一离屏对象"); return views[0][@"handle"];
}
static void Set(APPluginNativeSession *s, NSNumber *h, NSString *key, id value) { Op(s, @"set", @{@"handle":h, @"key":key, @"value":value ?: NSNull.null}); }
// 命令行夹具没有 UIApplication；直接触发已真实登记的目标动作，不伪造屏幕输入。
static void FireControl(UIControl *control) {
    for (id target in control.allTargets) for (NSString *name in [control actionsForTarget:target forControlEvent:UIControlEventValueChanged]) {
        SEL selector = NSSelectorFromString(name); Method method = class_getInstanceMethod([target class], selector);
        Check(APNativeMethodMatches(method, @"vo"), @"真实注册的控件目标动作签名正确");
        ((void (*)(id, SEL, id))method_getImplementation(method))(target, selector, control);
    }
}
static UIView *Root(void) { UIView *root = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 300, 500)]; root.accessibilityIdentifier = @"根"; return root; }
static void TestTreeAndBoundary(void) {
    UIView *root = Root(); UILabel *label = [UILabel new]; label.text = @"离屏标签"; label.accessibilityIdentifier = @"标签"; [root addSubview:label];
    UITextField *secret = [UITextField new]; secret.secureTextEntry = YES; secret.text = @"不可见测试凭据"; [root addSubview:secret];
    UIView *protected = [UIView new]; protected.accessibilityIdentifier = @"授权子树"; [root addSubview:protected]; APPluginNativeSetProtectedRoot(protected, YES);
    UILabel *approval = [UILabel new]; approval.text = @"授权批准"; [protected addSubview:approval];
    APPluginNativeSession *s = Session(root);
    NSArray *views = Op(s, @"query", @{})[@"views"]; Check(views.count == 2, @"安全输入框与保护子树均不可达");
    Check([Op(s, @"query", @{@"match":@{@"regex":@"离屏.*"}})[@"views"] count] == 1, @"有界正则匹配真实 UILabel");
    Check([Op(s, @"query", @{@"match":@{@"classSuffix":@"Label", @"classContains":@"UI"}})[@"views"] count] == 1, @"类名匹配复用上游协议");
    id tree = Op(s, @"tree", @{@"layers":@YES}); NSData *data = [NSJSONSerialization dataWithJSONObject:tree options:0 error:NULL];
    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]; Check(![json containsString:secret.text] && ![json containsString:approval.text], @"视图树不暴露受保护文本");
    id layers = Op(s, @"layerTree", @{}); Check([layers[@"layers"][0][@"children"] count] == 1, @"图层树同样排除安全输入框与授权后代");
    NSNumber *rh = ViewHandle(s, @"根"); Deny(s, @"set", @{@"handle":rh, @"key":@"alpha", @"value":@0});
    Deny(s, @"subscribe", @{@"handle":rh, @"event":@"tap"});
    Deny(s, @"query", @{@"match":@{@"predicate":@"self.delegate.password.length > 0"}});
    Deny(s, @"query", @{@"match":@{@"regex":@"(a+)+$"}});
    Deny(s, @"tree", @{@"depth":@65}); Deny(s, @"query", @{@"limit":@(-1)});
    NSNumber *lh = ViewHandle(s, @"标签");
    Deny(s, @"set", @{@"handle":lh, @"key":@"delegate", @"value":NSNull.null});
    Deny(s, @"set", @{@"handle":lh, @"key":@"layer.delegate.password", @"value":@"x"});
    Deny(s, @"set", @{@"handle":lh, @"key":@"_private", @"value":@1});
    Deny(s, @"create", @{@"class":@"NSFileManager"}); Deny(s, @"create", @{@"class":@"NSURLSession"});
    Deny(s, @"invoke", @{@"class":@"NSFileManager", @"selector":@"defaultManager", @"signature":@"o"});
    Deny(s, @"invoke", @{@"handle":lh, @"selector":@"nextResponder", @"signature":@"o"});
    Deny(s, @"invoke", @{@"handle":lh, @"selector":@"setText:", @"signature":@"vd", @"args":@[@1]});
    Deny(s, @"subscribe", @{@"event":@"notification", @"name":@"凭据更新通知"});
    Deny(s, @"subscribe", @{@"event":@"kvo", @"handle":lh, @"keyPath":@"superview.nextResponder"});
    Deny(s, @"hook", @{@"class":@"NSFileManager", @"selector":@"defaultManager", @"signature":@"o"});
    [s restore];
}
static void TestTypedUndo(void) {
    UIView *root = Root(); UILabel *label = [UILabel new]; label.accessibilityIdentifier = @"标签"; label.text = nil; label.backgroundColor = UIColor.systemPurpleColor; [root addSubview:label];
    UIColor *originalColor = label.backgroundColor; label.layer.borderColor = NULL;
    APPluginNativeSession *s = Session(root); NSNumber *h = ViewHandle(s, @"标签");
    Set(s, h, @"frame", @{@"x":@3, @"y":@4, @"w":@50, @"h":@20}); Check(CGRectEqualToRect(label.frame, CGRectMake(3, 4, 50, 20)), @"真实 CGRect 写入");
    Set(s, h, @"text", @"新的标签"); Check([label.text isEqual:@"新的标签"], @"真实字符串 setter");
    Set(s, h, @"backgroundColor", @"#ff0000"); Check(CGColorEqualToColor(label.backgroundColor.CGColor, UIColor.redColor.CGColor), @"真实 UIColor 写入");
    Set(s, h, @"font", @{@"size":@24, @"weight":@"bold"}); Check(label.font.pointSize == 24, @"真实字体写入");
    Set(s, h, @"transform", @{@"scale":@2}); Check(label.transform.a == 2 && label.transform.d == 2, @"视图使用 CGAffineTransform");
    Set(s, h, @"hidden", @YES); Check(label.hidden, @"真实 BOOL getter/setter");
    Set(s, h, @"numberOfLines", @3); Check(label.numberOfLines == 3, @"真实整数 getter/setter");
    Op(s, @"invoke", @{@"handle":h, @"selector":@"setAlpha:", @"signature":@"vd", @"args":@[@0.6]}); Check(fabs(label.alpha - 0.6) < 0.001, @"vd 实数方法沿原值快照执行");
    Deny(s, @"set", @{@"handle":h, @"key":@"frame", @"value":@1});
    Deny(s, @"set", @{@"handle":h, @"key":@"frame", @"value":@{@"w":@1e100}});
    Deny(s, @"set", @{@"handle":h, @"key":@"layer.rasterizationScale", @"value":@1000000});
    Deny(s, @"set", @{@"handle":h, @"key":@"alpha", @"value":@"错误"});
    Deny(s, @"set", @{@"handle":h, @"key":@"textColor", @"hint":@"font", @"value":@{}});
    Op(s, @"invoke", @{@"handle":h, @"selector":@"setText:", @"signature":@"vo", @"args":@[@"安全调用"]}); Check([label.text isEqual:@"安全调用"], @"invoke setter 沿快照写入");
    Check([Op(s, @"invoke", @{@"handle":h, @"selector":@"text", @"signature":@"o"})[@"result"] isEqual:@"安全调用"], @"invoke 视觉 getter");
    NSNumber *layerHandle = Op(s, @"invoke", @{@"handle":h, @"selector":@"layer", @"signature":@"o"})[@"handle"];
    Set(s, layerHandle, @"transform", @{@"m11":@3, @"m22":@4}); Check(label.layer.transform.m11 == 3 && label.layer.transform.m22 == 4, @"图层使用 CATransform3D");
    Set(s, h, @"layer.borderColor", @"#00ff00"); Check(CGColorEqualToColor(label.layer.borderColor, UIColor.greenColor.CGColor), @"view.layer typed CGColor");
    [s restore]; Check(!label.text || !label.text.length, @"空文本原值按原生对象回滚");
    Check([label.backgroundColor isEqual:originalColor], [NSString stringWithFormat:@"原生 UIColor 原值回滚：%@ / %@", label.backgroundColor, originalColor]);
    Check(CGAffineTransformIsIdentity(label.transform) && CGAffineTransformIsIdentity(CATransform3DGetAffineTransform(label.layer.transform)), @"多别名变换逆序恢复");
    Check(!label.layer.borderColor, @"CGColor nil 原值恢复"); [s restore];
    Deny(s, @"set", @{@"handle":h, @"key":@"alpha", @"value":@0});
}
static void TestOwnership(void) {
    UIView *root = Root(); APPluginNativeSession *a = Session(root); APPluginNativeSession *b = Session(root);
    NSNumber *ah = ViewHandle(a, @"根"); NSNumber *bh = ViewHandle(b, @"根"); Check(![ah isEqual:bh], @"不同实例句柄不会碰撞");
    Set(a, ah, @"alpha", @0.4); Deny(b, @"set", @{@"handle":bh, @"key":@"layer.opacity", @"value":@0.1});
    Set(a, ah, @"frame", @{@"w":@100, @"h":@200}); Deny(b, @"set", @{@"handle":bh, @"key":@"bounds", @"value":@{@"w":@30}});
    Deny(b, @"set", @{@"handle":ah, @"key":@"alpha", @"value":@1});
    [a restore]; Set(b, bh, @"alpha", @0.7); [a restore]; Check(fabs(root.alpha - 0.7) < 0.001, @"后停旧实例不能覆盖新属性所有者");
    [b restore]; Check(root.alpha == 1, @"新所有者恢复自身原值");
    NSNumber *parent = Op(a, @"create", @{@"class":@"UIView"})[@"handle"];
    NSNumber *rootHandle = ViewHandle(a, @"根"); Set(a, parent, @"accessibilityIdentifier", @"实例甲创建");
    Op(a, @"add", @{@"handle":rootHandle, @"child":parent});
    Check([Op(b, @"query", @{@"match":@{@"identifier":@"实例甲创建"}})[@"views"] count] == 0, @"其他实例不能查询创建对象");
    UIView *injected = root.subviews.lastObject; injected.accessibilityIdentifier = @"改名仍隔离";
    Check([Op(b, @"tree", @{})[@"windows"][0][@"children"] count] == 0, @"树递归也不泄漏其他实例子树");
    [a restore]; [b restore];
    NSString *samePlugin = NSUUID.UUID.UUIDString;
    APPluginNativeSession *(^duplicate)(void) = ^{ return [[APPluginNativeSession alloc] initWithPluginIdentifier:samePlugin reviewDigest:@"相同摘要" instanceID:@"相同实例名" roots:^NSArray *{ return @[root]; } authorization:^BOOL{ return YES; }]; };
    APPluginNativeSession *first = duplicate(); APPluginNativeSession *second = duplicate();
    NSNumber *firstHandle = ViewHandle(first, @"根"); NSNumber *secondHandle = ViewHandle(second, @"根");
    Set(first, firstHandle, @"alpha", @0.2); Deny(second, @"set", @{@"handle":secondHandle, @"key":@"alpha", @"value":@0.8});
    [first restore]; Set(second, secondHandle, @"alpha", @0.8); [first restore]; Check(fabs(root.alpha - 0.8) < 0.001, @"同插件同名实例仍以独立令牌归属，旧回滚不覆盖新实例"); [second restore];
}
static void TestDefaultAddIndex(void) {
    UIView *root = Root(); APPluginNativeSession *s = Session(root); NSNumber *rh = ViewHandle(s, @"根");
    NSNumber *view = Op(s, @"create", @{@"class":@"UIView"})[@"handle"];
    // 原版 ctx.native.add(parent, child) 的桥接参数将省略的 index 编码为 JSON null。
    Op(s, @"add", @{@"handle":rh, @"child":view, @"index":NSNull.null});
    UIView *actualView = root.subviews.lastObject;
    Check(actualView.superview == root, @"JSON null 下标与省略下标一样追加真实 UIView");
    NSNumber *stack = Op(s, @"create", @{@"class":@"UIStackView"})[@"handle"];
    Op(s, @"add", @{@"handle":rh, @"child":stack, @"index":NSNull.null});
    NSNumber *label = Op(s, @"create", @{@"class":@"UILabel"})[@"handle"];
    Op(s, @"add", @{@"handle":stack, @"child":label, @"index":NSNull.null});
    UIStackView *actualStack = (id)root.subviews.lastObject;
    Check(actualStack.arrangedSubviews.count == 1, @"JSON null 下标追加真实 arrangedSubview");
    NSNumber *shape = Op(s, @"create", @{@"class":@"CAShapeLayer"})[@"handle"];
    Op(s, @"add", @{@"handle":view, @"child":shape, @"index":NSNull.null});
    Check([actualView.layer.sublayers.lastObject isKindOfClass:CAShapeLayer.class], @"JSON null 下标追加真实 CALayer");
    NSNumber *first = Op(s, @"create", @{@"class":@"UIView"})[@"handle"];
    Op(s, @"add", @{@"handle":rh, @"child":first, @"index":@0});
    Check(root.subviews.firstObject != actualView && root.subviews[1] == actualView, @"显式零下标仍插在首位");
    NSArray *order = root.subviews.copy;
    for (id invalid in @[@YES, @"0", @(-1), @0.5, @1001]) {
        Deny(s, @"add", @{@"handle":rh, @"child":view, @"index":invalid});
        Check([root.subviews isEqual:order], @"无效下标不改变现有视图顺序");
    }
    Deny(s, @"add", @{@"handle":rh, @"child":view, @"index":@4});
    Check([root.subviews isEqual:order], @"超出实际子节点数量不执行部分移动");
    [s restore]; Check(root.subviews.count == 0, @"停用仍完整回收默认追加的视图与图层");
}
static void TestSubtreeAndAnimation(void) {
    UIView *root = Root(); APPluginNativeSession *s = Session(root); NSNumber *rh = ViewHandle(s, @"根");
    NSNumber *stack = Op(s, @"create", @{@"class":@"UIStackView"})[@"handle"];
    NSNumber *label = Op(s, @"create", @{@"class":@"UILabel"})[@"handle"];
    NSNumber *shape = Op(s, @"create", @{@"class":@"CAShapeLayer"})[@"handle"];
    Op(s, @"add", @{@"handle":rh, @"child":stack}); Op(s, @"add", @{@"handle":stack, @"child":label}); Op(s, @"add", @{@"handle":label, @"child":shape});
    UIStackView *actualStack = (id)root.subviews.lastObject; UILabel *actualLabel = (id)actualStack.arrangedSubviews.lastObject; CAShapeLayer *actualShape = (id)actualLabel.layer.sublayers.lastObject;
    Check(actualStack.arrangedSubviews.count == 1 && [actualShape isKindOfClass:CAShapeLayer.class], @"真实 arrangedSubview 和图层注入");
    Set(s, shape, @"fillColor", @"#ff0000"); Set(s, shape, @"path", @{@"commands":@[@{@"op":@"moveTo", @"args":@[@0,@0]}, @{@"op":@"lineTo", @"args":@[@10,@20]}]});
    Check(actualShape.path && CGColorEqualToColor(actualShape.fillColor, UIColor.redColor.CGColor), @"复用现有路径与真实 CGColor 赋值");
    BOOL originalAutoresizing = actualLabel.translatesAutoresizingMaskIntoConstraints;
    Op(s, @"constrain", @{@"handle":label, @"anchor":@"width", @"toHandle":stack, @"constant":@(-20), @"priority":@750});
    NSLayoutConstraint *ownedConstraint; for (NSLayoutConstraint *constraint in actualStack.constraints) if (constraint.priority == 750) ownedConstraint = constraint;
    Check(!actualLabel.translatesAutoresizingMaskIntoConstraints && ownedConstraint.active, @"真实约束激活");
    Op(s, @"animate", @{@"handle":shape, @"id":@"颜色", @"keyPath":@"fillColor", @"from":@"#ff0000", @"to":@"#0000ff", @"duration":@4});
    NSString *animationKey = actualShape.animationKeys.lastObject; CABasicAnimation *animation = (id)[actualShape animationForKey:animationKey];
    Check(animation && CFGetTypeID((__bridge CFTypeRef)animation.toValue) == CGColorGetTypeID(), @"动画终值确为 CGColor 而非 UIColor");
    Op(s, @"animate", @{@"handle":shape, @"id":@"位移", @"keyPath":@"transform.translation.x", @"values":@[@0,@10,@0], @"keyTimes":@[@0,@0.5,@1]});
    Check(actualShape.animationKeys.count == 2, @"关键帧动画真正登记");
    Deny(s, @"animate", @{@"handle":shape, @"keyPath":@"delegate.password", @"to":@1});
    Deny(s, @"animate", @{@"handle":shape, @"duration":@(-1)});
    Deny(s, @"animate", @{@"handle":shape, @"values":@[@0,@1], @"keyTimes":@[@1,@0]});
    Op(s, @"subscribe", @{@"handle":label, @"event":@"tap", @"id":@"点按"}); Check(actualLabel.gestureRecognizers.count == 1, @"真实手势订阅已附着");
    NSNumber *labelLayer = Op(s, @"invoke", @{@"handle":label, @"selector":@"layer", @"signature":@"o"})[@"handle"]; (void)labelLayer;
    id release = Op(s, @"remove", @{@"handle":stack, @"release":@YES});
    Check([release[@"released"] integerValue] == 3, @"子树释放回收全部强句柄");
    Check(!actualStack.superview && !actualShape.animationKeys.count && !actualLabel.gestureRecognizers.count, @"子树释放同时撤销动画与订阅");
    Check(!ownedConstraint.active && actualLabel.translatesAutoresizingMaskIntoConstraints == originalAutoresizing, @"子树释放撤销自身约束并恢复真实属性原值");
    Deny(s, @"set", @{@"handle":shape, @"key":@"opacity", @"value":@0});
    Deny(s, @"set", @{@"handle":labelLayer, @"key":@"opacity", @"value":@0});
    [s restore];
}
static void TestEventsAndRevocation(void) {
    UIView *root = Root(); UISlider *slider = [UISlider new]; slider.accessibilityIdentifier = @"滑块"; [root addSubview:slider];
    __block BOOL granted = YES;
    APPluginNativeSession *s = [[APPluginNativeSession alloc] initWithPluginIdentifier:NSUUID.UUID.UUIDString reviewDigest:@"摘要" instanceID:@"实例" roots:^NSArray *{ return @[root]; } authorization:^BOOL{ return granted; }];
    NSNumber *h = ViewHandle(s, @"滑块");
    Op(s, @"subscribe", @{@"event":@"valueChanged", @"handle":h, @"id":@"值"}); slider.value = 0.75; FireControl(slider);
    NSArray *events = [s drainEvents]; Check(events.count == 1 && [events[0][@"id"] isEqual:@"值"] && fabs([events[0][@"payload"][@"value"] doubleValue] - 0.75) < 0.001, @"值事件按 id/payload 排队");
    Op(s, @"subscribe", @{@"event":@"kvo", @"handle":h, @"keyPath":@"alpha", @"id":@"观察"}); slider.alpha = 0.3;
    Check([s drainEvents].count == 1, @"真实 KVO 事件触发"); slider.alpha = 0.4;
    Op(s, @"unsubscribe", @{@"id":@"观察"}); Check(![s drainEvents].count, @"退订清除已排队的 KVO 事件"); slider.alpha = 0.5; Check(![s drainEvents].count, @"退订后 KVO 不再产生事件");
    Op(s, @"subscribe", @{@"event":@"notification", @"name":UIApplicationDidBecomeActiveNotification, @"id":@"通知"});
    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidBecomeActiveNotification object:nil]; Check([s drainEvents].count == 1, @"仅订阅公开本进程通知");
    for (NSUInteger i = 0; i < 300; i++) FireControl(slider);
    events = [s drainEvents]; Check(events.count > 0 && events.count <= 120, @"事件每秒预算真实生效");
    Set(s, h, @"alpha", @0.25); granted = NO; FireControl(slider);
    Check(s.revoked && ![s drainEvents].count, @"授权撤回立即丢弃事件");
    Check(fabs(slider.alpha - 0.5) < 0.001, @"授权撤回回滚原值");
    Deny(s, @"create", @{@"class":@"UIView"});
    [s restore];
    APPluginNativeSession *threadSession = Session(root); NSNumber *rh = ViewHandle(threadSession, @"根"); Set(threadSession, rh, @"alpha", @0.2);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL denied = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        NSError *error; denied = ![threadSession executeOperation:@"query" payload:@{} error:&error] && error != nil;
        [threadSession revoke]; dispatch_semaphore_signal(done);
    });
    Check(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0, @"后台 revoke 不等待主线程");
    Check(denied && threadSession.revoked, @"后台操作拒绝并立即封闸");
    Deny(threadSession, @"set", @{@"handle":rh, @"key":@"alpha", @"value":@1}); [threadSession restore]; Check(root.alpha == 1, @"主线程实际恢复");
}
static void TestTypedLayerAndCleanup(void) {
    UIView *root = Root(); CAShapeLayer *shape = [CAShapeLayer layer]; [root.layer addSublayer:shape];
    CGMutablePathRef path = CGPathCreateMutable(); CGPathMoveToPoint(path, NULL, 4, 5); CGPathAddCurveToPoint(path, NULL, 3, 8, 6, 9, 20, 30); shape.path = path;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceGray(); CGFloat components[] = {0.3, 0.8}; CGColorRef originalColor = CGColorCreate(space, components); shape.fillColor = originalColor;
    CABasicAnimation *hostAnimation = [CABasicAnimation animationWithKeyPath:@"opacity"]; hostAnimation.toValue = @0.5; hostAnimation.duration = 60; [shape addAnimation:hostAnimation forKey:@"主应用动画"];
    APPluginNativeSession *s = Session(root); NSNumber *h = Op(s, @"layerTree", @{})[@"layers"][0][@"children"][0][@"handle"];
    Op(s, @"subscribe", @{@"handle":h, @"event":@"kvo", @"keyPath":@"fillColor", @"id":@"颜色观察"});
    Set(s, h, @"fillColor", @"#0000ff"); NSArray *events = [s drainEvents];
    Check(events.count > 0 && [events.lastObject[@"payload"][@"old"] isKindOfClass:NSDictionary.class], @"typed KVO 提供真实 CGColor 旧值 JSON");
    Set(s, h, @"path", @{@"commands":@[@{@"op":@"moveTo", @"args":@[@1,@1]}, @{@"op":@"lineTo", @"args":@[@5,@5]}]});
    Op(s, @"animate", @{@"handle":h, @"id":@"主应用动画", @"duration":@5, @"to":@0.2});
    Check(shape.animationKeys.count == 2, @"插件动画使用内部命名空间不覆盖主应用同名动画");
    [s restore]; Check(CGPathEqualToPath(shape.path, path) && CGColorEqualToColor(shape.fillColor, originalColor), @"执行器复用原生路径、原色彩空间 undo");
    Check(shape.animationKeys.count == 1 && [shape.animationKeys[0] isEqual:@"主应用动画"], @"回滚只删除自己的动画");
    CGPathRelease(path); CGColorRelease(originalColor); CGColorSpaceRelease(space);
    APPluginNativeSession *weakHandles = Session(root); __weak UIView *weakView; NSNumber *weakHandle;
    @autoreleasepool {
        UIView *temporary = [UIView new]; temporary.accessibilityIdentifier = @"临时"; [root addSubview:temporary];
        weakHandle = ViewHandle(weakHandles, @"临时"); weakView = temporary; [temporary removeFromSuperview]; temporary = nil;
    }
    Check(!weakView, @"查询句柄不强持有主应用视图");
    Deny(weakHandles, @"set", @{@"handle":weakHandle, @"key":@"alpha", @"value":@0}); [weakHandles restore];
    UIView *createdRoot = Root(); __weak APPluginNativeSession *weakSession;
    @autoreleasepool { APPluginNativeSession *cleanup = Session(createdRoot); weakSession = cleanup; NSNumber *rh = ViewHandle(cleanup, @"根"); Set(cleanup, rh, @"alpha", @0.2); cleanup = nil; }
    Check(!weakSession && createdRoot.alpha == 1, @"释放会话兜底回滚且无自持有循环");
}
static void TestReleaseAndDisplayResources(void) {
    UIView *root = Root(); APPluginNativeSession *s = Session(root); NSNumber *rh = ViewHandle(s, @"根");
    NSNumber *child = Op(s, @"create", @{@"class":@"UIView"})[@"handle"]; Op(s, @"add", @{@"handle":rh, @"child":child});
    UIView *injected = root.subviews.lastObject;
    Op(s, @"subscribe", @{@"handle":child, @"event":@"pan", @"id":@"拖动"});
    Check([injected.gestureRecognizers.firstObject isKindOfClass:UIPanGestureRecognizer.class] && !injected.gestureRecognizers.firstObject.cancelsTouchesInView, @"真实 pan 订阅不吞主应用触摸");
    Op(s, @"subscribe", @{@"event":@"displayLink", @"id":@"帧"});
    Check([Op(s, @"unsubscribe", @{@"id":@"帧"})[@"ok"] boolValue], @"真实 CADisplayLink 能登记并回收");
    Op(s, @"remove", @{@"handle":child}); Check(!injected.superview, @"remove 不释放句柄时仅分离对象");
    Op(s, @"add", @{@"handle":rh, @"child":child}); Check(injected.superview == root, @"分离对象仍可重新加入");
    Check([Op(s, @"release", @{@"handle":child})[@"released"] integerValue] == 1 && !injected.superview && !injected.gestureRecognizers.count, @"release 真实删除自己的子树与订阅");
    NSNumber *onlyRootHandle = ViewHandle(s, @"根"); Op(s, @"release", @{@"handle":onlyRootHandle});
    Deny(s, @"invoke", @{@"handle":onlyRootHandle, @"selector":@"layer", @"signature":@"o"});
    Check(root.subviews.count == 0, @"释放查询句柄不删除主应用根视图");
    [s restore];
    APPluginNativeSession *empty = [[APPluginNativeSession alloc] initWithPluginIdentifier:NSUUID.UUID.UUIDString reviewDigest:@"摘要" instanceID:@"无根" roots:^NSArray *{ return @[]; } authorization:^BOOL{ return YES; }];
    Check([Op(empty, @"query", @{})[@"views"] count] == 0, @"空根绝不回退真实窗口"); [empty restore];
}
static void TestBudget(void) {
    id repeated = @"末叶";
    for (NSUInteger level = 0; level < 8; level++) { NSMutableArray *array = [NSMutableArray array]; for (NSUInteger i = 0; i < 64; i++) [array addObject:repeated]; repeated = array; }
    id eventValue = APNativeEventValue(repeated); Check(APNativeJSON(eventValue, 65536), @"重复容器事件按共享节点预算编码，不指数级展开");
    Check(!APNativeJSON(@{@"值":@(INFINITY)}, 262144), @"非有限 JSON 数值拒绝");
    UIView *root = Root(); APPluginNativeSession *s = Session(root); NSUInteger successes = 0;
    for (NSUInteger i = 0; i < 65; i++) { NSError *error; if ([s executeOperation:@"query" payload:@{@"limit":@0} error:&error]) successes++; }
    Check(successes == 60, @"每秒操作预算严格为 60 次"); [s restore];
    APPluginNativeSession *objects = Session(root);
    for (NSUInteger i = 0; i < 256; i++) { if (i && i % 48 == 0) usleep(1050000); Op(objects, @"create", @{@"class":@"CALayer"}); }
    Deny(objects, @"create", @{@"class":@"CALayer"}); [objects restore]; usleep(1050000); Op(objects, @"create", @{@"class":@"CALayer"}); [objects restore];
}
int main(void) { @autoreleasepool {
    Check(NSThread.isMainThread, @"测试在主线程");
    TestTreeAndBoundary(); TestTypedUndo(); TestOwnership(); TestDefaultAddIndex(); TestSubtreeAndAnimation(); TestEventsAndRevocation(); TestTypedLayerAndCleanup(); TestReleaseAndDisplayResources(); TestBudget();
    printf("原生会话离屏回归通过：%lu 项检查。\n", (unsigned long)checks); return 0;
} }
