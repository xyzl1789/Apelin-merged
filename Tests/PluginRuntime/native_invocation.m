// 只调用合成对象；不访问实际插件、屏幕、偏好或任何服务。
#import "../../Apelin/Plugins/Native/PluginNativeExceptionGuard.h"
static unsigned checks;
static void Require(BOOL value, const char *message) {
    ++checks;
    if (!value) { fprintf(stderr, "原生调用回归失败：%s\n", message); exit(1); }
}
@interface InvocationFixture : NSObject
@property (nonatomic) NSInteger calls;
- (double)add:(double)left to:(double)right;
- (BOOL)invert:(BOOL)value;
- (CGRect)move:(CGRect)value by:(CGPoint)offset;
- (UIEdgeInsets)insets:(UIEdgeInsets)value;
- (CGAffineTransform)transform:(CGAffineTransform)value;
- (NSRange)range:(NSRange)value;
- (CGSize)size:(CGSize)value;
- (SEL)selector:(SEL)value;
- (id)echo:(id)value;
- (void)touch;
- (void)raiseException;
+ (NSInteger)classNumber;
@end
@implementation InvocationFixture
- (double)add:(double)left to:(double)right { return left + right; }
- (BOOL)invert:(BOOL)value { return !value; }
- (CGRect)move:(CGRect)value by:(CGPoint)offset { return CGRectOffset(value, offset.x, offset.y); }
- (UIEdgeInsets)insets:(UIEdgeInsets)value { return value; }
- (CGAffineTransform)transform:(CGAffineTransform)value { return value; }
- (NSRange)range:(NSRange)value { return value; }
- (CGSize)size:(CGSize)value { return value; }
- (SEL)selector:(SEL)value { return value; }
- (id)echo:(id)value { return value; }
- (void)touch { self.calls++; }
- (void)raiseException { [NSException raise:@"合成异常" format:@"异常不会越过保护层"]; }
+ (NSInteger)classNumber { return 42; }
@end
int main(void) {
    @autoreleasepool {
        InvocationFixture *fixture = [InvocationFixture new];
        __block unsigned completions = 0;
        id (^call)(id, NSString *, NSArray *) = ^id(id target, NSString *selector, NSArray *args) {
            BOOL hasReturn = NO; NSString *error = nil;
            id result = [PluginNativeExceptionGuard invokeTarget:target selector:NSSelectorFromString(selector)
                arguments:args hasReturnValue:&hasReturn error:&error];
            Require(!error && hasReturn, "有效运行时签名应返回结果");
            return result;
        };
        Require([call(fixture, @"add:to:", @[@1.25, @2.5]) doubleValue] == 3.75, "两个浮点参数及浮点返回值");
        Require(![call(fixture, @"invert:", @[@YES]) boolValue], "BOOL参数和返回值");
        CGRect rect = CGRectMake(1, 2, 3, 4); CGPoint offset = CGPointMake(5, 6);
        Require(CGRectEqualToRect([call(fixture, @"move:by:", @[[NSValue valueWithCGRect:rect], [NSValue valueWithCGPoint:offset]]) CGRectValue],
            CGRectOffset(rect, 5, 6)), "结构体参数与大结构体返回值");
        UIEdgeInsets insets = UIEdgeInsetsMake(1, 2, 3, 4);
        Require(UIEdgeInsetsEqualToEdgeInsets([call(fixture, @"insets:", @[[NSValue valueWithUIEdgeInsets:insets]]) UIEdgeInsetsValue], insets), "边距往返");
        CGAffineTransform transform = CGAffineTransformMake(1, 2, 3, 4, 5, 6);
        Require(CGAffineTransformEqualToTransform([call(fixture, @"transform:", @[[NSValue valueWithCGAffineTransform:transform]]) CGAffineTransformValue], transform), "仿射变换往返");
        NSRange range = NSMakeRange(11, 19); CGSize size = CGSizeMake(7, 8);
        Require(NSEqualRanges([call(fixture, @"range:", @[[NSValue valueWithRange:range]]) rangeValue], range), "范围往返");
        Require(CGSizeEqualToSize([call(fixture, @"size:", @[[NSValue valueWithCGSize:size]]) CGSizeValue], size), "尺寸往返");
        Require([call(fixture, @"selector:", @[@"touch"]) isEqual:@"touch"], "SEL字符串往返");
        Require(call(fixture, @"echo:", @[@[@1, @2]]) != nil, "数组对象参数保活");
        Require(call(fixture, @"echo:", @[NSNull.null]) == nil, "NSNull转换为nil");
        Require([call(InvocationFixture.class, @"classNumber", @[]) integerValue] == 42, "类方法实际派发");
        BOOL hasReturn = YES; NSString *error = nil;
        [PluginNativeExceptionGuard invokeTarget:fixture selector:@selector(touch) arguments:@[] hasReturnValue:&hasReturn error:&error];
        Require(!hasReturn && !error && fixture.calls == 1, "void方法仅调用一次");
        [PluginNativeExceptionGuard invokeTarget:fixture selector:NSSelectorFromString(@"missing") arguments:@[] hasReturnValue:&hasReturn error:&error];
        Require(error.length && !hasReturn, "不存在的方法明确失败");
        error = nil;
        [PluginNativeExceptionGuard invokeTarget:fixture selector:@selector(raiseException) arguments:@[] hasReturnValue:&hasReturn error:&error];
        Require(error.length && !hasReturn, "NSException转换为错误");
        UIDeferredMenuElement *deferred = [UIDeferredMenuElement elementWithProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
            completion(@[[UIAction actionWithTitle:@"合成动作" image:nil identifier:nil handler:^(__kindof UIAction *action) { (void)action; }]]);
        }];
        Require([PluginNativeExceptionGuard fulfillDeferredMenuElement:deferred completion:^(NSArray<UIMenuElement *> *items) {
            Require(items.count == 1 && [items.firstObject.title isEqual:@"合成动作"], "延迟菜单真实物化"); completions++;
        }], "取得真实延迟菜单提供器");
        Require(completions == 1, "延迟菜单回调仅执行一次");
        Require(![PluginNativeExceptionGuard fulfillDeferredMenuElement:[UIMenu menuWithTitle:@"普通菜单" children:@[]]
            completion:^(NSArray<UIMenuElement *> *items) { (void)items; completions++; }], "普通菜单不冒充延迟提供器");
        printf("通用原生调用生产保护层：%u项断言通过；未启动插件或主应用。\n", checks);
    }
    return 0;
}
