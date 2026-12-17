// 使用可控对象执行生产前台快照；不注入、不启动服务、不写设备设置。
#define APELIN_FOREGROUND_TEST 1
#import <Foundation/Foundation.h>
#import "../../Background/ApelinForeground.m"

static id FocusApplication;
static BOOL FocusLocked, FocusLockKnown = YES;
@interface UIApplication : NSObject
+ (id)sharedApplication;
- (id)_accessibilityFrontMostApplication;
@end
@implementation UIApplication
+ (id)sharedApplication { static id app; if (!app) app = [self new]; return app; }
- (id)_accessibilityFrontMostApplication { return FocusApplication; }
@end
@interface SBLockScreenManager : NSObject
+ (id)sharedInstance;
- (BOOL)isUILocked;
@end
@implementation SBLockScreenManager
+ (id)sharedInstance { return FocusLockKnown ? [self new] : [NSObject new]; }
- (BOOL)isUILocked { return FocusLocked; }
@end
@interface FocusProcess : NSObject
@property int pid;
@end
@implementation FocusProcess @end
@interface FocusApp : NSObject
@property (copy) NSString *bundleIdentifier;
@property (strong) FocusProcess *processState;
@end
@implementation FocusApp @end
#import "../../Background/ForegroundFocusServer.h"

int main(void) {
    @autoreleasepool {
        FocusApp *app = [FocusApp new];
        app.bundleIdentifier = @"com.example.visible";
        app.processState = [FocusProcess new];
        app.processState.pid = 1234;
        FocusApplication = app;
        atomic_store(&APFApplied, true);
        atomic_store(&APFRequest, UINT64_C(0x123400000001));
        NSDictionary *snapshot = APFFocusSnapshot();
        NSCAssert([snapshot[@"verified"] isEqual:@YES] && [snapshot[@"bundle_id"] isEqual:app.bundleIdentifier] &&
                  [snapshot[@"pid"] isEqual:@1234], @"可见应用应返回自己的身份");
        app.bundleIdentifier = @"wiki.qaq.apelin";
        app.processState.pid = 5678;
        snapshot = APFFocusSnapshot();
        NSCAssert([snapshot[@"bundle_id"] isEqual:@"wiki.qaq.apelin"] && [snapshot[@"pid"] isEqual:@5678], @"不能一律排除本应用或沿用旧前台");
        FocusLocked = YES;
        NSCAssert([APFFocusSnapshot()[@"verified"] isEqual:@NO], @"锁屏不允许读取底层应用");
        FocusLocked = NO;
        FocusLockKnown = NO;
        NSCAssert([APFFocusSnapshot()[@"verified"] isEqual:@NO], @"未知锁屏状态不可验证");
        FocusLockKnown = YES;
        FocusApplication = nil;
        NSCAssert([APFFocusSnapshot()[@"verified"] isEqual:@NO], @"没有真实焦点不可猜测");
        FocusApplication = app;
        app.processState.pid = 0;
        NSCAssert([APFFocusSnapshot()[@"verified"] isEqual:@NO], @"陈旧进程不可验证");
        app.processState = nil;
        NSCAssert([APFFocusSnapshot()[@"verified"] isEqual:@NO], @"没有进程状态不可验证");
        NSCAssert(atomic_load(&APFApplied) && atomic_load(&APFRequest) == UINT64_C(0x123400000001), @"前台查询不能改变保活请求");
        puts("前台快照 8 组检查通过：切换、本应用、锁屏、未知、陈旧 PID 与保活隔离");
    }
    return 0;
}
