#import "APPluginTableFooter.h"
#import <objc/runtime.h>
#import <math.h>

/// 表只保留自己的状态；反向表引用为weak，释放页面不会留下全局视图缓存。
@interface APPluginFooterState : NSObject
@property(nonatomic, weak) UITableView *table;
@property(nonatomic, strong, nullable) UIView *base;
@property(nonatomic, strong, nullable) UIView *legacy;
@property(nonatomic, strong, nullable) UIView *luros;
@property(nonatomic, strong, nullable) UIView *installed;
@property(nonatomic, strong) UIView *container;
@property(nonatomic) BOOL layingOut;
- (instancetype)initWithTable:(UITableView *)table;
- (void)render;
- (BOOL)accepts:(nullable UIView *)view other:(nullable UIView *)other;
@end

@implementation APPluginFooterState
- (instancetype)initWithTable:(UITableView *)table {
    if ((self = [super init])) {
        _table = table;
        _base = table.tableFooterView;
        _installed = _base;
        _container = [UIView new];
        _container.backgroundColor = UIColor.clearColor;
        _container.isAccessibilityElement = NO;
    }
    return self;
}

- (BOOL)accepts:(UIView *)view other:(UIView *)other {
    if (!view) return YES;
    UITableView *table = self.table;
    if (!table || view == self.container || view == self.base || view == other ||
        [table isDescendantOfView:view] ||
        (self.base && ([self.base isDescendantOfView:view] || [view isDescendantOfView:self.base])) ||
        (other && ([other isDescendantOfView:view] || [view isDescendantOfView:other]))) return NO;
    // 只接收本页新建或组合器已经持有的视图；不能把别处的控件搬进页脚。
    return !view.superview || view.superview == self.container || view == self.installed;
}

static CGFloat FooterHeight(UIView *view, CGFloat width) {
    CGRect frame = view.frame;
    frame.size.width = width;
    view.frame = frame;
    CGSize size = [view systemLayoutSizeFittingSize:CGSizeMake(width, UILayoutFittingCompressedSize.height)
                    withHorizontalFittingPriority:UILayoutPriorityRequired
                          verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGFloat height = size.height;
    if (!isfinite(height) || height <= 0) height = view.bounds.size.height;
    return isfinite(height) && height > 0 ? ceil(height) : 0;
}

- (void)render {
    UITableView *table = self.table;
    if (!table || self.layingOut) return;
    self.layingOut = YES;
    @try {
        // 应用若换了自己的页脚，以当前新视图为准，绝不在撤销插件时复活旧视图。
        if (table.tableFooterView != self.installed) {
            UIView *current = table.tableFooterView;
            self.base = current == self.legacy || current == self.luros || current == self.container ? nil : current;
        }
        CGFloat width = table.bounds.size.width;
        if (!isfinite(width) || width <= 0) return; // 页面尚未布局，保留槽位等待真实宽度。
        CGRect previous = table.tableFooterView.frame;
        UIView *previousFooter = table.tableFooterView;
        NSMutableArray<UIView *> *views = [NSMutableArray new];
        if (self.base) [views addObject:self.base];
        if (self.legacy && ![views containsObject:self.legacy]) [views addObject:self.legacy];
        if (self.luros && ![views containsObject:self.luros]) [views addObject:self.luros];
        for (UIView *old in self.container.subviews.copy) [old removeFromSuperview];
        UIView *root = nil;
        if (views.count == 1) {
            // 仅新版时仍直接使用原版面板，不加包裹、边距或额外控件。
            root = views.firstObject;
            root.frame = CGRectMake(0, 0, width, FooterHeight(root, width));
        } else if (views.count > 1) {
            // UITableView会移除其旧直挂页脚；须先解除登记，再把它当组合子视图重挂。
            if (previousFooter != self.container) table.tableFooterView = nil;
            CGFloat y = 0;
            for (UIView *view in views) {
                CGFloat height = FooterHeight(view, width);
                view.frame = CGRectMake(0, y, width, height);
                [self.container addSubview:view];
                y += height;
            }
            self.container.frame = CGRectMake(0, 0, width, y);
            root = self.container;
        }
        // UITableView需要重新赋值才更新页脚高度；相同布局不触发无尽布局循环。
        BOOL changed = previousFooter != root || !CGRectEqualToRect(previous, root.frame);
        self.installed = root;
        if (changed) table.tableFooterView = root;
    } @finally {
        self.layingOut = NO;
    }
}
@end

static char FooterStateKey;

@implementation APPluginTableFooter
+ (APPluginFooterState *)stateForTable:(UITableView *)table {
    return NSThread.isMainThread ? objc_getAssociatedObject(table, &FooterStateKey) : nil;
}
+ (void)manageTable:(UITableView *)table {
    if (!NSThread.isMainThread || [self stateForTable:table]) return;
    objc_setAssociatedObject(table, &FooterStateKey, [[APPluginFooterState alloc] initWithTable:table], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
+ (void)setLegacyFooter:(UIView *)footer inTable:(UITableView *)table {
    APPluginFooterState *state = [self stateForTable:table];
    if (!state || ![state accepts:footer other:state.luros]) return;
    state.legacy = footer;
    [state render];
}
+ (BOOL)setLurosFooter:(UIView *)footer inTable:(UITableView *)table {
    APPluginFooterState *state = [self stateForTable:table];
    if (!state) return NO;
    if ([state accepts:footer other:state.legacy]) {
        state.luros = footer;
        [state render];
    }
    return YES;
}
+ (BOOL)clearLurosInTable:(UITableView *)table {
    APPluginFooterState *state = [self stateForTable:table];
    if (!state) return NO;
    state.luros = nil;
    [state render];
    return YES;
}
+ (void)layoutTable:(UITableView *)table {
    [[self stateForTable:table] render];
}
@end
