#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import "../../Apelin/Interface/Plugins/APPluginTableFooter.h"

// 只创建本探针的离屏表格，不启动UIApplication、不读取屏幕或生产插件。
static unsigned checks;
static void Require(BOOL value, const char *message) {
    checks++;
    if (!value) { fprintf(stderr, "插件页脚组合失败：%s\n", message); exit(1); }
}
static BOOL Equal(CGFloat a, CGFloat b) { return fabs(a - b) < 0.01; }

@interface FooterTable : UITableView
@property(nonatomic) unsigned assignments;
@end
@implementation FooterTable
- (void)setTableFooterView:(UIView *)view {
    self.assignments++;
    [super setTableFooterView:view];
}
@end

static FooterTable *Table(CGFloat width) {
    return [[FooterTable alloc] initWithFrame:CGRectMake(0, 0, width, 600) style:UITableViewStylePlain];
}
static UIView *Footer(CGFloat height) {
    UIView *view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, height)];
    [view.heightAnchor constraintEqualToConstant:height].active = YES;
    return view;
}
static void CheckViews(UITableView *table, NSArray<UIView *> *views, CGFloat width) {
    UIView *root = table.tableFooterView;
    if (!views.count) { Require(root == nil, "没有任何来源时页脚为空"); return; }
    if (views.count == 1) { Require(root == views.firstObject, "单来源直接使用原视图"); }
    else {
        if (![root.subviews isEqualToArray:views]) {
            fprintf(stderr, "页脚诊断：第%u断言，预期%lu个，实际%lu个；根=%s\n", checks + 1,
                    (unsigned long)views.count, (unsigned long)root.subviews.count, NSStringFromClass(root.class).UTF8String);
            for (UIView *v in views) fprintf(stderr, "预期 %p，高%.0f，父=%s\n", (__bridge void *)v, v.frame.size.height, NSStringFromClass(v.superview.class).UTF8String);
            for (UIView *v in root.subviews) fprintf(stderr, "实际 %p，高%.0f\n", (__bridge void *)v, v.frame.size.height);
        }
        Require([root.subviews isEqualToArray:views], "多来源顺序为应用、旧版、新版且无复制");
        Require(!root.isAccessibilityElement, "组合容器不遮挡可访问性子控件");
    }
    CGFloat height = 0;
    for (UIView *view in views) {
        Require(Equal(view.frame.origin.x, 0) && Equal(view.frame.origin.y, height), "无额外边距且按顺序堆叠");
        Require(Equal(view.frame.size.width, width), "每个来源使用当前页面宽度");
        Require(view.frame.size.height >= 0 && isfinite(view.frame.size.height), "高度非负且有限");
        height += view.frame.size.height;
    }
    if (!Equal(root.frame.size.width, width) || !Equal(root.frame.size.height, height)) {
        fprintf(stderr, "页脚尺寸诊断：第%u断言，根宽高%.0f/%.0f，预期%.0f/%.0f，表宽%.0f\n",
                checks + 1, root.frame.size.width, root.frame.size.height, width, height, table.bounds.size.width);
    }
    Require(Equal(root.frame.size.width, width) && Equal(root.frame.size.height, height), "页脚尺寸等于全部当前来源之和");
}

static void Lifecycle(void) {
    FooterTable *table = Table(320);
    UIView *base = Footer(21), *old = Footer(51), *new = Footer(37);
    table.tableFooterView = base;
    Require(![APPluginTableFooter setLurosFooter:new inTable:table], "未声明管理的页面保持上游接线");
    Require(![APPluginTableFooter clearLurosInTable:table], "未管理页面不吞掉还原");
    [APPluginTableFooter setLegacyFooter:old inTable:table];
    Require(table.tableFooterView == base, "未管理页面的旧槽不能替换页面");
    [APPluginTableFooter manageTable:table];
    [APPluginTableFooter manageTable:table];
    CheckViews(table, @[base], 320);
    Require([APPluginTableFooter setLurosFooter:new inTable:table], "显式管理页面接收新版");
    CheckViews(table, @[base, new], 320);
    [APPluginTableFooter setLegacyFooter:old inTable:table];
    CheckViews(table, @[base, old, new], 320);
    UIView *firstContainer = table.tableFooterView;
    [APPluginTableFooter manageTable:table];
    Require(table.tableFooterView == firstContainer, "重复声明不把组合视图当应用原页脚");
    unsigned before = table.assignments;
    [APPluginTableFooter layoutTable:table];
    Require(table.assignments == before, "相同布局不反复赋值触发布局循环");
    UIView *newerOld = Footer(63);
    [APPluginTableFooter setLegacyFooter:newerOld inTable:table];
    Require(old.superview == nil, "旧槽刷新释放被替换旧视图");
    CheckViews(table, @[base, newerOld, new], 320);
    NSLayoutConstraint *height = newerOld.constraints.firstObject;
    height.constant = 87;
    before = table.assignments;
    [APPluginTableFooter layoutTable:table];
    Require(Equal(newerOld.frame.size.height, 87), "动态字号产生的新高度重新测量");
    Require(table.assignments == before + 1, "同一容器高度变化重新赋值给表格");
    Require([APPluginTableFooter clearLurosInTable:table], "新版撤销被组合器接管");
    Require(new.superview == nil, "新版撤销移除新版视图");
    CheckViews(table, @[base, newerOld], 320);
    [APPluginTableFooter setLegacyFooter:nil inTable:table];
    Require(newerOld.superview == nil, "旧版撤销移除旧控件");
    CheckViews(table, @[base], 320);
    [APPluginTableFooter layoutTable:table];
    CheckViews(table, @[base], 320);
}

static void OrdersAndIsolation(void) {
    for (unsigned order = 0; order < 2; order++) {
        FooterTable *table = Table(390);
        UIView *old = Footer(44), *new = Footer(66);
        [APPluginTableFooter manageTable:table];
        if (order) {
            [APPluginTableFooter setLurosFooter:new inTable:table];
            CheckViews(table, @[new], 390);
            [APPluginTableFooter setLegacyFooter:old inTable:table];
        } else {
            [APPluginTableFooter setLegacyFooter:old inTable:table];
            CheckViews(table, @[old], 390);
            [APPluginTableFooter setLurosFooter:new inTable:table];
        }
        CheckViews(table, @[old, new], 390);
        CGRect frame = table.frame; frame.size.width = 510; table.frame = frame;
        [APPluginTableFooter layoutTable:table];
        CheckViews(table, @[old, new], 510);
        [APPluginTableFooter setLegacyFooter:nil inTable:table];
        CheckViews(table, @[new], 510);
        [APPluginTableFooter clearLurosInTable:table];
        CheckViews(table, @[], 510);
        [APPluginTableFooter clearLurosInTable:table];
        [APPluginTableFooter setLegacyFooter:nil inTable:table];
        CheckViews(table, @[], 510);
    }
    FooterTable *a = Table(320), *b = Table(400);
    [APPluginTableFooter manageTable:a]; [APPluginTableFooter manageTable:b];
    UIView *left = Footer(30), *right = Footer(40);
    [APPluginTableFooter setLegacyFooter:left inTable:a];
    [APPluginTableFooter setLurosFooter:right inTable:b];
    [APPluginTableFooter clearLurosInTable:a];
    CheckViews(a, @[left], 320); CheckViews(b, @[right], 400);
    [APPluginTableFooter setLegacyFooter:nil inTable:a];
    CheckViews(a, @[], 320); CheckViews(b, @[right], 400);
}

static void ExternalReplacement(void) {
    FooterTable *table = Table(340);
    UIView *original = Footer(15), *old = Footer(28), *new = Footer(39), *replacement = Footer(58);
    table.tableFooterView = original;
    [APPluginTableFooter manageTable:table];
    [APPluginTableFooter setLegacyFooter:old inTable:table];
    [APPluginTableFooter setLurosFooter:new inTable:table];
    table.tableFooterView = replacement;
    [APPluginTableFooter layoutTable:table];
    CheckViews(table, @[replacement, old, new], 340);
    Require(original.superview == nil, "应用原页脚替换后不再被组合器保留在树中");
    [APPluginTableFooter clearLurosInTable:table];
    [APPluginTableFooter setLegacyFooter:nil inTable:table];
    CheckViews(table, @[replacement], 340);
    table.tableFooterView = nil;
    [APPluginTableFooter layoutTable:table];
    CheckViews(table, @[], 340);
    [APPluginTableFooter setLurosFooter:new inTable:table];
    CheckViews(table, @[new], 340);
    table.tableFooterView = replacement;
    [APPluginTableFooter clearLurosInTable:table];
    CheckViews(table, @[replacement], 340);
}

static void InvalidViews(void) {
    FooterTable *table = Table(320);
    UIView *base = Footer(12), *old = Footer(23), *new = Footer(34);
    table.tableFooterView = base;
    [APPluginTableFooter manageTable:table];
    [APPluginTableFooter setLegacyFooter:old inTable:table];
    [APPluginTableFooter setLurosFooter:new inTable:table];
    UIView *root = table.tableFooterView;
    NSArray<UIView *> *invalid = @[table, base, old, root];
    for (UIView *view in invalid) {
        Require([APPluginTableFooter setLurosFooter:view inTable:table], "无效输入也不能退回直接替换");
        Require(table.tableFooterView == root, "无效输入不更换当前组合");
        CheckViews(table, @[base, old, new], 320);
    }
    UIView *foreignParent = [UIView new], *foreignChild = Footer(45);
    [foreignParent addSubview:foreignChild];
    [APPluginTableFooter setLurosFooter:foreignChild inTable:table];
    Require(foreignChild.superview == foreignParent, "不能搬走其他页面控件");
    UIView *parent = [UIView new]; [parent addSubview:table];
    [APPluginTableFooter setLurosFooter:parent inTable:table];
    Require(table.superview == parent, "不能把表格祖先放入页脚形成循环");
    UIView *nested = Footer(10); [old addSubview:nested];
    [APPluginTableFooter setLurosFooter:nested inTable:table];
    Require(nested.superview == old, "不能搬走旧槽内部控件当新版根");
    [APPluginTableFooter setLegacyFooter:new inTable:table];
    Require(table.tableFooterView == root, "两个槽不能共同持有同一视图");
    CheckViews(table, @[base, old, new], 320);
    __block BOOL accepted = YES, ranOffMain = NO;
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        ranOffMain = !NSThread.isMainThread;
        accepted = [APPluginTableFooter clearLurosInTable:table];
        [APPluginTableFooter setLegacyFooter:nil inTable:table];
        [APPluginTableFooter layoutTable:table];
        dispatch_semaphore_signal(finished);
    });
    Require(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC * 2)) == 0 && ranOffMain,
            "探针必须实际运行在其他线程，而不是dispatch_sync的当前线程优化");
    Require(!accepted, "非主线程调用拒绝，不异步重放旧更新");
    CheckViews(table, @[base, old, new], 320);
}

__attribute__((noinline))
static void MakeTemporaryTable(UITableView * __weak *weakTable, UIView * __weak *weakOld,
                               UIView * __weak *weakNew, UIView * __weak *weakBase) {
    FooterTable *temporary = Table(320);
    UIView *base = Footer(10), *legacy = Footer(20), *luros = Footer(30);
    *weakTable = temporary; *weakOld = legacy; *weakNew = luros; *weakBase = base;
    temporary.tableFooterView = base;
    [APPluginTableFooter manageTable:temporary];
    [APPluginTableFooter setLegacyFooter:legacy inTable:temporary];
    [APPluginTableFooter setLurosFooter:luros inTable:temporary];
}

static void ReleaseAndZeroWidth(void) {
    FooterTable *table = Table(0);
    [APPluginTableFooter manageTable:table];
    UIView *old = Footer(20), *new = Footer(22);
    [APPluginTableFooter setLegacyFooter:old inTable:table];
    [APPluginTableFooter setLurosFooter:new inTable:table];
    Require(table.tableFooterView == nil && old.superview == nil && new.superview == nil,
            "零宽预布局不装入虚构宽度，来源槽保留等待布局");
    CGRect frame = table.frame; frame.size.width = 360; table.frame = frame;
    [APPluginTableFooter layoutTable:table];
    CheckViews(table, @[old, new], 360);
    __weak UITableView *weakTable;
    __weak UIView *weakOld;
    __weak UIView *weakNew;
    __weak UIView *weakBase;
    @autoreleasepool {
        MakeTemporaryTable(&weakTable, &weakOld, &weakNew, &weakBase);
    }
    Require(weakTable == nil, "组合状态不反向强持有表格");
    // UIKit的布局事务可延迟持有已摘除视图，提交本探针的事务后再检查最终释放。
    for (unsigned turn = 0; turn < 5 && (weakOld || weakNew || weakBase); turn++) {
        @autoreleasepool {
            [CATransaction flush];
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
        }
    }
    if (weakOld || weakNew || weakBase) {
        fprintf(stderr, "释放诊断：旧=%d，新=%d，原=%d\n", weakOld != nil, weakNew != nil, weakBase != nil);
    }
    Require(weakOld == nil && weakNew == nil && weakBase == nil, "页面释放同时释放三种来源视图");
}

int main(void) {
    @autoreleasepool {
        Require(NSThread.isMainThread, "探针在主线程创建离屏UIKit对象");
        Lifecycle(); OrdersAndIsolation(); ExternalReplacement(); InvalidViews(); ReleaseAndZeroWidth();
        printf("插件页脚生产组合器：%u项离屏断言通过；未展示设置页或执行Swift接线。\n", checks);
    }
    return 0;
}
