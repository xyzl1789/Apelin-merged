#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 仅组合本页面明确交付的视图；不读取插件、窗口、授权或实例，不承担任何执行权限。
NS_SWIFT_UI_ACTOR
@interface APPluginTableFooter : NSObject
+ (void)manageTable:(UITableView *)table NS_SWIFT_NAME(manage(_:));
+ (void)setLegacyFooter:(nullable UIView *)footer inTable:(UITableView *)table NS_SWIFT_NAME(setLegacy(_:in:));
/// YES 表示此表由组合器管理；非法视图会被忽略，不能回退到直接替换绕过检查。
+ (BOOL)setLurosFooter:(UIView *)footer inTable:(UITableView *)table NS_SWIFT_NAME(setLuros(_:in:));
+ (BOOL)clearLurosInTable:(UITableView *)table NS_SWIFT_NAME(clearLuros(in:));
+ (void)layoutTable:(UITableView *)table NS_SWIFT_NAME(layout(in:));
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

NS_ASSUME_NONNULL_END
