// 只构造临时离屏图层；不读真实窗口、偏好、插件目录，不连接生产宿主。
#import "APPluginNativeValues.h"
#import <math.h>
#import <stdio.h>
#import <stdlib.h>

@interface APTestNativeColorLayer : CALayer
@property (nonatomic) CGColorRef sampledColor;
@property (nonatomic, strong) UIColor *objectColor;
@end
@implementation APTestNativeColorLayer {
    CGColorRef _sampled;
}
- (CGColorRef)sampledColor { return _sampled; }
- (void)setSampledColor:(CGColorRef)value {
    CGColorRef retained = value ? CGColorRetain(value) : NULL;
    if (_sampled) CGColorRelease(_sampled);
    _sampled = retained;
}
- (void)dealloc { if (_sampled) CGColorRelease(_sampled); }
@end

static unsigned checks;
static void Require(BOOL value, const char *message) {
    checks++;
    if (!value) { fprintf(stderr, "原生类型回归失败：%s\n", message); exit(1); }
}
static BOOL Near(double a, double b) { return fabs(a - b) < 0.00001; }
static id Decode(id value, NSString *hint) {
    NSError *error = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
    id result = APPluginNativeDecode(value, hint, &error);
    Require(error == nil, "成功解码须清空旧错误");
    return result;
}
static void Rejected(id value, NSString *hint) {
    NSError *error = nil;
    Require(APPluginNativeDecode(value, hint, &error) == nil && [error.domain isEqual:APPluginNativeValueErrorDomain] && error.localizedDescription.length > 0, "拒绝畸形类型值并保留原因");
}
static NSDictionary *Apply(CALayer *layer, NSString *key, id value) {
    NSError *error = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
    NSDictionary *result = APPluginNativeApplyLayerValue(layer, key, value, nil, &error);
    Require(result != nil && error == nil && [result[@"ok"] isEqual:@YES] && [result[@"applied"] isEqual:@"layer"], "类型化赋值须返回真实回读");
    return result;
}
static NSDictionary *Square(void) {
    return @{@"commands": @[
        @{@"op": @"moveTo", @"args": @[@16, @16]}, @{@"op": @"lineTo", @"args": @[@48, @16]},
        @{@"op": @"lineTo", @"args": @[@48, @48]}, @{@"op": @"lineTo", @"args": @[@16, @48]}, @{@"op": @"close"}
    ]};
}
static NSUInteger PaintedPixels(CALayer *layer) {
    // 这里统计程序自己生成的离屏位图，不是截图，也不读取屏幕像素。
    enum { Side = 64, Stride = Side * 4 };
    uint8_t *pixels = calloc(Side, Stride);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, Side, Side, 8, Stride, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    Require(context != NULL, "离屏位图上下文存在");
    [layer renderInContext:context];
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < Side * Side; i++) if (pixels[i * 4 + 3] > 0) count++;
    CGContextRelease(context); free(pixels);
    return count;
}
static void TestColors(void) {
    NSArray *names = @[@"label", @"secondaryLabel", @"tertiaryLabel", @"quaternaryLabel", @"systemBackground", @"secondarySystemBackground",
        @"tertiarySystemBackground", @"systemGroupedBackground", @"separator", @"opaqueSeparator", @"link", @"systemRed", @"systemGreen", @"systemBlue",
        @"systemOrange", @"systemYellow", @"systemPink", @"systemPurple", @"systemTeal", @"systemIndigo", @"systemMint", @"systemCyan", @"systemBrown",
        @"systemGray", @"systemGray2", @"systemGray3", @"systemGray4", @"systemGray5", @"systemGray6", @"clear", @"black", @"white"];
    for (NSString *name in names) Require([Decode(name, @"color") isKindOfClass:UIColor.class], "上游语义色全部可解码");
    UIColor *red = Decode(@" #Ff000080 ", @"color");
    CGFloat r = 0, g = 0, b = 0, a = 0;
    Require([red getRed:&r green:&g blue:&b alpha:&a] && Near(r, 1) && Near(g, 0) && Near(b, 0) && Near(a, 128.0 / 255), "八位十六进制是RGBA而不是ARGB");
    Require([APPluginNativeEncode(Decode(@"ffffff", @"color")) isEqual:@{@"r": @1, @"g": @1, @"b": @1, @"a": @1}], "六位颜色默认不透明，按实际RGBA比较而非UIColor色彩空间身份");
    Require([Decode(@{@"name": @"systemBlue"}, @"color") isEqual:UIColor.systemBlueColor], "对象语义色");
    NSDictionary *rgba = @{@"r": @0.25, @"g": @0.5, @"b": @0.75, @"a": @0.125};
    Require([APPluginNativeEncode(Decode(rgba, @"color")) isEqual:rgba], "RGBA颜色往返");
    Rejected(@"#gg0000", @"color"); Rejected(@"#12345", @"color"); Rejected(@"#fff", @"color"); Rejected(@YES, @"color");
    Rejected(@{@"r": @(NAN)}, @"color"); Rejected(@{@"a": @"1"}, @"color");
    Require(CFGetTypeID((__bridge CFTypeRef)APPluginNativeEncode(@YES)) == CFBooleanGetTypeID() && [APPluginNativeEncode(@1.5) isEqual:@1.5], "布尔和数字不能混淆");
    Require(APPluginNativeEncode(nil) == NSNull.null && Decode(NSNull.null, @"color") == nil, "空值保持空，支持撤销至nil");
    id nested = @1;
    for (NSUInteger i = 0; i < 100; i++) nested = @[nested];
    id encoded = APPluginNativeEncode(nested);
    Require([NSJSONSerialization isValidJSONObject:encoded], "深层原生容器输出仍为有界JSON");
    NSUInteger depth = 0;
    while ([encoded isKindOfClass:NSArray.class]) { depth++; encoded = [encoded firstObject]; }
    Require(depth == 17 && encoded == NSNull.null, "原生编码深度预算生效");
    Require(APPluginNativeEncode([@"x" stringByPaddingToLength:65537 withString:@"x" startingAtIndex:0]) == NSNull.null, "原生字符串超限不复制输出");
    NSMutableArray *wide = [NSMutableArray new];
    for (NSUInteger i = 0; i < 5000; i++) [wide addObject:@1];
    Require([APPluginNativeEncode(wide) count] == 4095, "递归共享节点预算而非逐层重新计数");
}
static void TestGeometry(void) {
    NSArray *hints = @[@"point", @"size", @"rect", @"insets", @"edgeInsets", @"transform"];
    NSArray *inputs = @[@{@"x": @3, @"y": @4}, @{@"w": @20, @"h": @30}, @{@"x": @1, @"y": @2, @"w": @30, @"h": @40},
        @{@"top": @1, @"left": @2, @"bottom": @3, @"right": @4}, @{@"top": @1, @"left": @2, @"bottom": @3, @"right": @4},
        @{@"a": @1, @"b": @2, @"c": @3, @"d": @4, @"tx": @5, @"ty": @6}];
    for (NSUInteger i = 0; i < hints.count; i++) Require([APPluginNativeEncode(Decode(inputs[i], hints[i])) isEqual:inputs[i]], "几何结构按正确NSValue类型往返");
    CGAffineTransform scale = [Decode(@{@"scale": @2}, @"transform") CGAffineTransformValue];
    Require(Near(scale.a, 2) && Near(scale.d, 2), "二维缩放描述");
    CGAffineTransform rotation = [Decode(@{@"rotation": @(M_PI_2)}, @"transform") CGAffineTransformValue];
    Require(Near(rotation.a, 0) && Near(rotation.b, 1), "二维弧度旋转");
    CATransform3D matrix = [Decode(@{@"m11": @2, @"m22": @3, @"m34": @0.1, @"m41": @20}, @"transform3d") CATransform3DValue];
    Require(Near(matrix.m11, 2) && Near(matrix.m22, 3) && Near(matrix.m34, 0.1) && Near(matrix.m41, 20) && Near(matrix.m44, 1), "三维矩阵与单位默认值");
    for (NSString *hint in hints) { Rejected(@[], hint); Rejected(@{@"x": @(INFINITY), @"w": @(NAN), @"a": @(NAN), @"top": @YES}, hint); }
    Require([Decode(@{@"size": @16, @"weight": @"semibold", @"monospaced": @YES}, @"font") isKindOfClass:UIFont.class], "字体与等宽字体");
    Require([APPluginNativeEncode(Decode(@{@"size": @16}, @"font"))[@"size"] isEqual:@16], "字体编码保留字号");
    Rejected(@{@"size": @0}, @"font"); Rejected(@{@"size": @(NAN)}, @"font"); Rejected(@{@"size": @513}, @"font");
}
static void TestPaths(void) {
    CGPathRef square = (__bridge CGPathRef)Decode(Square(), @"path");
    NSDictionary *description = APPluginNativeDescribePath(square);
    Require([description[@"elements"] isEqual:@5] && [description[@"empty"] isEqual:@NO], "路径实际包含五段");
    Require([description[@"bounds"] isEqual:@{@"x": @16, @"y": @16, @"w": @32, @"h": @32}], "路径回读的是实际CGPath边界");
    id curves = Decode(@{@"commands": @[@{@"op": @"moveTo", @"args": @[@0, @0]}, @{@"op": @"quadTo", @"args": @[@1, @2, @3, @4]},
        @{@"op": @"curveTo", @"args": @[@1, @2, @3, @4, @5, @6]}, @{@"op": @"cubicTo", @"args": @[@1, @2, @3, @4, @5, @6]}, @{@"op": @"close"}]}, @"path");
    Require([APPluginNativeDescribePath((__bridge CGPathRef)curves)[@"elements"] isEqual:@5], "二次与两种三次曲线命令");
    Require([APPluginNativeDescribePath(NULL)[@"empty"] isEqual:@YES], "空路径描述");
    Rejected(@{}, @"path"); Rejected(@{@"commands": @"bad"}, @"path");
    Rejected(@{@"commands": @[@{@"op": @"moveTo", @"args": @[@(NAN), @1]}]}, @"path");
}
static void TestLayerValues(void) {
    CAShapeLayer *shape = [CAShapeLayer layer]; shape.frame = CGRectMake(0, 0, 64, 64); shape.fillColor = NULL;
    APPluginNativeLayerUndo undoPath = APPluginNativeSnapshotLayerValue(shape, @"path");
    APPluginNativeLayerUndo undoColor = APPluginNativeSnapshotLayerValue(shape, @"fillColor");
    Require(undoPath != nil && undoColor != nil && PaintedPixels(shape) == 0, "空形状图层且可保存nil原值");
    Apply(shape, @"path", Square());
    NSDictionary *colorResult = Apply(shape, @"fillColor", @"#ff0000");
    Require([colorResult[@"value"] isEqual:@{@"r": @1, @"g": @0, @"b": @0, @"a": @1}], "setter回读真实CGColor");
    NSUInteger pixels = PaintedPixels(shape);
    Require(pixels >= 1000 && pixels <= 1100, "实际渲染出方形像素，不是仅返回成功");
    printf("形状图层离屏绘制：%lu 个非透明像素。\n", (unsigned long)pixels);
    undoColor(shape); Require(shape.fillColor == NULL && PaintedPixels(shape) == 0, "原值撤销真实清空绘制");
    undoPath(shape); Require(shape.path == NULL, "路径撤销还原nil");
    Apply(shape, @"path", Square());
    CGPathRef original = CGPathRetain(shape.path);
    APPluginNativeLayerUndo undo = APPluginNativeSnapshotLayerValue(shape, @"path");
    Apply(shape, @"path", @{@"commands": @[]}); undo(shape);
    Require(CGPathEqualToPath(shape.path, original), "路径撤销保留原生曲线而非描述性JSON"); CGPathRelease(original);
    for (NSString *key in @[@"backgroundColor", @"borderColor", @"shadowColor", @"fillColor", @"strokeColor"]) {
        Apply(shape, key, @"#12345678");
        id before = APPluginNativeReadLayerValue(shape, key);
        APPluginNativeLayerUndo restore = APPluginNativeSnapshotLayerValue(shape, key);
        Apply(shape, key, @"white"); restore(shape);
        Require([before isEqual:APPluginNativeReadLayerValue(shape, key)], "每种CGColor属性按原值撤销");
    }
    for (NSString *key in @[@"transform", @"sublayerTransform"]) {
        APPluginNativeLayerUndo restore = APPluginNativeSnapshotLayerValue(shape, key);
        Apply(shape, key, @{@"scale": @2, @"tx": @5});
        Require([APPluginNativeReadLayerValue(shape, key)[@"m11"] isEqual:@2], "二维描述转真实三维图层变换");
        Apply(shape, key, @{@"m11": @3, @"m34": @0.2});
        Require(Near([APPluginNativeReadLayerValue(shape, key)[@"m34"] doubleValue], 0.2), "完整三维矩阵赋值");
        restore(shape); Require([APPluginNativeReadLayerValue(shape, key)[@"m11"] isEqual:@1], "三维原矩阵精确还原");
    }
    CAGradientLayer *gradient = [CAGradientLayer layer];
    APPluginNativeLayerUndo restoreGradient = APPluginNativeSnapshotLayerValue(gradient, @"colors");
    Apply(gradient, @"colors", @[@"#ff0000", @"#0000ff"]);
    Require(gradient.colors.count == 2 && [APPluginNativeReadLayerValue(gradient, @"colors") count] == 2, "渐变数组持有CGColor而非UIColor");
    id oldColors = gradient.colors;
    NSError *error = nil;
    Require(APPluginNativeApplyLayerValue(gradient, @"colors", @[@"white", @"bad-color"], nil, &error) == nil && error != nil && gradient.colors == oldColors, "畸形渐变不得部分写入");
    restoreGradient(gradient); Require(gradient.colors == nil, "渐变原nil值还原");
    CATextLayer *text = [CATextLayer layer];
    APPluginNativeLayerUndo restoreText = APPluginNativeSnapshotLayerValue(text, @"foregroundColor");
    id foreground = APPluginNativeReadLayerValue(text, @"foregroundColor");
    Apply(text, @"foregroundColor", @"systemBlue"); restoreText(text);
    Require([foreground isEqual:APPluginNativeReadLayerValue(text, @"foregroundColor")], "文字CGColor原值还原");
    Apply(shape, @"shadowPath", Square());
    Require(!CGPathIsEmpty(shape.shadowPath), "shadowPath正确赋CGPath");
    for (CALayer *layer in @[shape, gradient, text, [CAEmitterLayer layer], [CALayer layer]]) {
        NSDictionary *state = APPluginNativeDescribeLayer(layer);
        Require([NSJSONSerialization isValidJSONObject:state] && state[@"class"] != nil, "子类图层描述可编码且读取真实状态");
    }
    for (NSString *key in @[@"colors", @"path", @"fillColor", @"strokeColor", @"foregroundColor", @"notAColor"]) {
        error = nil;
        Require(APPluginNativeApplyLayerValue([CALayer layer], key, [key isEqual:@"path"] ? Square() : @"white", nil, &error) == nil && error != nil, "不存在的CG属性明确拒绝");
    }
    APTestNativeColorLayer *custom = [APTestNativeColorLayer layer];
    APPluginNativeLayerUndo restoreCustom = APPluginNativeSnapshotLayerValue(custom, @"sampledColor");
    Apply(custom, @"sampledColor", @"#ff0000");
    Require(custom.sampledColor != NULL && [APPluginNativeReadLayerValue(custom, @"sampledColor")[@"r"] isEqual:@1], "自定义CGColor字段经过真实ABI赋值和回读");
    restoreCustom(custom); Require(custom.sampledColor == NULL, "自定义CGColor字段原值撤销");
    error = nil;
    Require(APPluginNativeApplyLayerValue(custom, @"objectColor", @"white", nil, &error) == nil && error != nil && custom.objectColor == nil, "拒绝把CGColor传给UIColor对象setter");
    error = nil;
    Require(APPluginNativeApplyLayerValue(shape, @"fillColor", @"white", @"point", &error) == nil && error != nil, "错误类型提示不得偷偷KVC赋错类型");
    error = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
    Require(APPluginNativeApplyLayerValue(shape, @"opacity", @0.5, nil, &error) == nil && error == nil, "普通属性交还上层原生执行器，不假报已处理");
    __weak CALayer *weakLayer;
    APPluginNativeLayerUndo held;
    @autoreleasepool { CALayer *temporary = [CALayer layer]; weakLayer = temporary; held = APPluginNativeSnapshotLayerValue(temporary, @"backgroundColor"); }
    Require(weakLayer == nil && held != nil, "撤销闭包不强持有目标图层，不妨碍子树回收");
}
int main(void) {
    @autoreleasepool {
        Require(NSThread.isMainThread, "UI原生值回归在主线程执行");
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        TestColors(); TestGeometry(); TestPaths(); TestLayerValues();
        [CATransaction commit];
        printf("原生类型层：%u 项断言通过；未测试真实窗口、授权、事件或hook。\n", checks);
    }
    return 0;
}
