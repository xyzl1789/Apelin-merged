// SPDX-License-Identifier: MIT
// 基于 Luros v1.0.8 PluginNativeValues；类型化赋值和原值撤销不经有损 JSON。
#import "APPluginNativeValues.h"
#import <math.h>
#import <string.h>
#import <objc/message.h>
#import <objc/runtime.h>

// CALayer 的 KVC 会默默接受不存在的动态字段；只为真实 CGColor getter/setter 派发。
static BOOL ColorAccessors(CALayer *layer, NSString *key, SEL *getter, SEL *setter) {
    if (!key.length) return NO;
    *getter = NSSelectorFromString(key);
    *setter = NSSelectorFromString([NSString stringWithFormat:@"set%@%@:", [[key substringToIndex:1] uppercaseString], [key substringFromIndex:1]]);
    Method read = class_getInstanceMethod(layer.class, *getter), write = class_getInstanceMethod(layer.class, *setter);
    if (!read || !write || method_getNumberOfArguments(read) != 2 || method_getNumberOfArguments(write) != 3) return NO;
    char *result = method_copyReturnType(read), *argument = method_copyArgumentType(write, 2), *writeResult = method_copyReturnType(write);
    BOOL valid = result && argument && writeResult && !strncmp(result, "^{CGColor", 9) && !strncmp(argument, "^{CGColor", 9) && !strcmp(writeResult, "v");
    free(result); free(argument); free(writeResult);
    return valid;
}
static CGColorRef ReadColor(CALayer *layer, SEL getter) { return ((CGColorRef (*)(id, SEL))objc_msgSend)(layer, getter); }
static void WriteColor(CALayer *layer, SEL setter, CGColorRef color) { ((void (*)(id, SEL, CGColorRef))objc_msgSend)(layer, setter, color); }

NSErrorDomain const APPluginNativeValueErrorDomain = @"com.xyzl.apelin.plugin-native-values";
static id Fail(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:APPluginNativeValueErrorDomain code:1
                                      userInfo:@{NSLocalizedDescriptionKey: message}];
    return nil;
}
static NSDictionary *Object(id value) { return [value isKindOfClass:NSDictionary.class] ? value : nil; }
static BOOL Null(id value) { return !value || value == NSNull.null; }
static BOOL Number(id value) {
    return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() && isfinite([value doubleValue]);
}
static double Scalar(NSDictionary *obj, NSString *key, double fallback) { return Number(obj[key]) ? [obj[key] doubleValue] : fallback; }
static BOOL FiniteFields(NSDictionary *obj, NSArray<NSString *> *keys) {
    for (NSString *key in keys) if (obj[key] && !Number(obj[key])) return NO;
    return YES;
}
static UIColor *Semantic(NSString *name) {
    // 与上游语义色对应；不以字符串交给 CGColorRef 的 setter。
    static NSDictionary<NSString *, UIColor *> *colors;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        colors = @{
            @"label": UIColor.labelColor, @"secondaryLabel": UIColor.secondaryLabelColor,
            @"tertiaryLabel": UIColor.tertiaryLabelColor, @"quaternaryLabel": UIColor.quaternaryLabelColor,
            @"systemBackground": UIColor.systemBackgroundColor, @"secondarySystemBackground": UIColor.secondarySystemBackgroundColor,
            @"tertiarySystemBackground": UIColor.tertiarySystemBackgroundColor, @"systemGroupedBackground": UIColor.systemGroupedBackgroundColor,
            @"separator": UIColor.separatorColor, @"opaqueSeparator": UIColor.opaqueSeparatorColor, @"link": UIColor.linkColor,
            @"systemRed": UIColor.systemRedColor, @"systemGreen": UIColor.systemGreenColor, @"systemBlue": UIColor.systemBlueColor,
            @"systemOrange": UIColor.systemOrangeColor, @"systemYellow": UIColor.systemYellowColor, @"systemPink": UIColor.systemPinkColor,
            @"systemPurple": UIColor.systemPurpleColor, @"systemTeal": UIColor.systemTealColor, @"systemIndigo": UIColor.systemIndigoColor,
            @"systemMint": UIColor.systemMintColor, @"systemCyan": UIColor.systemCyanColor, @"systemBrown": UIColor.systemBrownColor,
            @"systemGray": UIColor.systemGrayColor, @"systemGray2": UIColor.systemGray2Color, @"systemGray3": UIColor.systemGray3Color,
            @"systemGray4": UIColor.systemGray4Color, @"systemGray5": UIColor.systemGray5Color, @"systemGray6": UIColor.systemGray6Color,
            @"clear": UIColor.clearColor, @"black": UIColor.blackColor, @"white": UIColor.whiteColor
        };
    });
    return colors[name];
}
static UIColor *Color(id json) {
    if ([json isKindOfClass:NSString.class]) {
        UIColor *semantic = Semantic(json);
        if (semantic) return semantic;
        NSString *hex = [json stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([hex hasPrefix:@"#"]) hex = [hex substringFromIndex:1];
        if (hex.length != 6 && hex.length != 8) return nil;
        uint32_t value = 0;
        for (NSUInteger i = 0; i < hex.length; i++) {
            unichar ch = [hex characterAtIndex:i];
            unsigned digit;
            if (ch >= '0' && ch <= '9') digit = ch - '0';
            else if (ch >= 'a' && ch <= 'f') digit = ch - 'a' + 10;
            else if (ch >= 'A' && ch <= 'F') digit = ch - 'A' + 10;
            else return nil;
            value = (value << 4) | digit;
        }
        if (hex.length == 6) value = (value << 8) | 255;
        return [UIColor colorWithRed:((value >> 24) & 255) / 255.0 green:((value >> 16) & 255) / 255.0
                               blue:((value >> 8) & 255) / 255.0 alpha:(value & 255) / 255.0];
    }
    NSDictionary *obj = Object(json);
    if (!obj || !FiniteFields(obj, @[@"r", @"g", @"b", @"a"])) return nil;
    if ([obj[@"name"] isKindOfClass:NSString.class]) {
        UIColor *semantic = Semantic(obj[@"name"]);
        if (semantic) return semantic;
    }
    return [UIColor colorWithRed:Scalar(obj, @"r", 0) green:Scalar(obj, @"g", 0) blue:Scalar(obj, @"b", 0) alpha:Scalar(obj, @"a", 1)];
}
static id EncodeColor(CGColorRef color) {
    if (!color) return NSNull.null;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if ([[UIColor colorWithCGColor:color] getRed:&r green:&g blue:&b alpha:&a]) return @{@"r": @(r), @"g": @(g), @"b": @(b), @"a": @(a)};
    const CGFloat *components = CGColorGetComponents(color);
    size_t count = CGColorGetNumberOfComponents(color);
    if (components && count == 2) return @{@"r": @(components[0]), @"g": @(components[0]), @"b": @(components[0]), @"a": @(components[1])};
    return NSNull.null;
}
static NSDictionary *APEncodePoint(CGPoint point) { return @{@"x": @(point.x), @"y": @(point.y)}; }
static NSDictionary *APEncodeSize(CGSize size) { return @{@"w": @(size.width), @"h": @(size.height)}; }
static NSDictionary *APEncodeRect(CGRect rect) { return @{@"x": @(rect.origin.x), @"y": @(rect.origin.y), @"w": @(rect.size.width), @"h": @(rect.size.height)}; }
static NSDictionary *Transform(CATransform3D t) {
    return @{@"m11": @(t.m11), @"m12": @(t.m12), @"m13": @(t.m13), @"m14": @(t.m14),
             @"m21": @(t.m21), @"m22": @(t.m22), @"m23": @(t.m23), @"m24": @(t.m24),
             @"m31": @(t.m31), @"m32": @(t.m32), @"m33": @(t.m33), @"m34": @(t.m34),
             @"m41": @(t.m41), @"m42": @(t.m42), @"m43": @(t.m43), @"m44": @(t.m44)};
}
static CGAffineTransform Affine(NSDictionary *obj) {
    if (obj[@"rotation"]) return CGAffineTransformMakeRotation(Scalar(obj, @"rotation", 0));
    if (obj[@"scale"]) return CGAffineTransformMakeScale(Scalar(obj, @"scale", 1), Scalar(obj, @"scale", 1));
    return CGAffineTransformMake(Scalar(obj, @"a", 1), Scalar(obj, @"b", 0), Scalar(obj, @"c", 0), Scalar(obj, @"d", 1), Scalar(obj, @"tx", 0), Scalar(obj, @"ty", 0));
}
static CATransform3D Matrix(NSDictionary *obj) {
    if (!obj[@"m11"]) return CATransform3DMakeAffineTransform(Affine(obj));
    CATransform3D t = CATransform3DIdentity;
#define FIELD(name) t.name = Scalar(obj, @#name, t.name)
    FIELD(m11); FIELD(m12); FIELD(m13); FIELD(m14); FIELD(m21); FIELD(m22); FIELD(m23); FIELD(m24);
    FIELD(m31); FIELD(m32); FIELD(m33); FIELD(m34); FIELD(m41); FIELD(m42); FIELD(m43); FIELD(m44);
#undef FIELD
    return t;
}
static NSArray *TransformFields(void) {
    return @[@"a", @"b", @"c", @"d", @"tx", @"ty", @"rotation", @"scale", @"m11", @"m12", @"m13", @"m14",
             @"m21", @"m22", @"m23", @"m24", @"m31", @"m32", @"m33", @"m34", @"m41", @"m42", @"m43", @"m44"];
}
static id Path(id json, NSError **error) {
    NSArray *commands = Object(json)[@"commands"];
    if (![commands isKindOfClass:NSArray.class] || commands.count > 4096) return Fail(error, @"路径须为不超过 4096 项的命令列表。");
    CGMutablePathRef path = CGPathCreateMutable();
    for (id command in commands) {
        NSDictionary *obj = Object(command);
        NSString *op = obj[@"op"];
        NSArray *args = obj[@"args"];
        if (![op isKindOfClass:NSString.class]) continue;
        if ([op isEqual:@"close"]) { CGPathCloseSubpath(path); continue; }
        NSUInteger count = [op isEqual:@"moveTo"] || [op isEqual:@"lineTo"] ? 2 : [op isEqual:@"quadTo"] ? 4 :
            [@[@"curveTo", @"cubicTo"] containsObject:op] ? 6 : 0;
        if (!count || ![args isKindOfClass:NSArray.class] || args.count < count) continue;
        double v[6] = {0};
        for (NSUInteger i = 0; i < count; i++) {
            if (!Number(args[i])) { CGPathRelease(path); return Fail(error, @"路径坐标必须是有限数字。"); }
            v[i] = [args[i] doubleValue];
        }
        if ([op isEqual:@"moveTo"]) CGPathMoveToPoint(path, NULL, v[0], v[1]);
        else if ([op isEqual:@"lineTo"]) CGPathAddLineToPoint(path, NULL, v[0], v[1]);
        else if (count == 4) CGPathAddQuadCurveToPoint(path, NULL, v[0], v[1], v[2], v[3]);
        else CGPathAddCurveToPoint(path, NULL, v[0], v[1], v[2], v[3], v[4], v[5]);
    }
    return CFBridgingRelease(path);
}
static UIFontWeight Weight(NSString *name) {
    NSDictionary *weights = @{@"ultraLight": @(UIFontWeightUltraLight), @"thin": @(UIFontWeightThin), @"light": @(UIFontWeightLight),
        @"medium": @(UIFontWeightMedium), @"semibold": @(UIFontWeightSemibold), @"bold": @(UIFontWeightBold), @"heavy": @(UIFontWeightHeavy), @"black": @(UIFontWeightBlack)};
    return [weights[name ?: @""] doubleValue];
}

static id EncodeValue(id value, NSUInteger depth, NSUInteger *remaining) {
    if (depth > 16 || !*remaining) return NSNull.null;
    (*remaining)--;
    if (Null(value)) return NSNull.null;
    if ([value isKindOfClass:NSNumber.class]) return isfinite([value doubleValue]) ? value : NSNull.null;
    if ([value isKindOfClass:NSString.class]) return [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 65536 ? value : NSNull.null;
    if ([value isKindOfClass:UIColor.class]) return EncodeColor([value CGColor]);
    if ([value isKindOfClass:UIFont.class]) return @{@"name": [value fontName], @"size": @([value pointSize])};
    if ([value isKindOfClass:NSValue.class]) {
        const char *type = [value objCType];
        if (!strcmp(type, @encode(CGPoint))) return APEncodePoint([value CGPointValue]);
        if (!strcmp(type, @encode(CGSize))) return APEncodeSize([value CGSizeValue]);
        if (!strcmp(type, @encode(CGRect))) return APEncodeRect([value CGRectValue]);
        if (!strcmp(type, @encode(CGAffineTransform))) {
            CGAffineTransform t = [value CGAffineTransformValue];
            return @{@"a": @(t.a), @"b": @(t.b), @"c": @(t.c), @"d": @(t.d), @"tx": @(t.tx), @"ty": @(t.ty)};
        }
        if (!strcmp(type, @encode(CATransform3D))) return Transform([value CATransform3DValue]);
        if (!strcmp(type, @encode(UIEdgeInsets))) {
            UIEdgeInsets v = [value UIEdgeInsetsValue];
            return @{@"top": @(v.top), @"left": @(v.left), @"bottom": @(v.bottom), @"right": @(v.right)};
        }
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *array = [NSMutableArray new];
        for (id entry in value) {
            if (!*remaining) break;
            [array addObject:EncodeValue(entry, depth + 1, remaining)];
        }
        return array.copy;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *object = [NSMutableDictionary new];
        for (id key in value) {
            if (!*remaining) break;
            if ([key isKindOfClass:NSString.class] && [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 256) object[key] = EncodeValue(value[key], depth + 1, remaining);
        }
        return object.copy;
    }
    return @{@"class": NSStringFromClass([value class])};
}
id APPluginNativeEncode(id value) {
    NSUInteger remaining = 4096;
    return EncodeValue(value, 0, &remaining);
}

id APPluginNativeDecode(id json, NSString *hint, NSError **error) {
    if (error) *error = nil;
    if (Null(json)) return nil;
    if ([hint isEqual:@"color"]) return Color(json) ?: Fail(error, @"颜色须为语义色、六/八位十六进制值或 RGBA 对象。");
    NSDictionary *obj = Object(json);
    if ([hint isEqual:@"path"]) return Path(json, error);
    if ([hint isEqual:@"font"]) {
        if (!obj || !FiniteFields(obj, @[@"size"])) return Fail(error, @"字体大小必须是有限数字。");
        double size = Scalar(obj, @"size", [UIFont preferredFontForTextStyle:UIFontTextStyleBody].pointSize);
        if (size <= 0 || size > 512) return Fail(error, @"字体大小须在 0 至 512 点之间。");
        NSString *weight = [obj[@"weight"] isKindOfClass:NSString.class] ? obj[@"weight"] : nil;
        if ([obj[@"monospaced"] isEqual:@YES]) return [UIFont monospacedSystemFontOfSize:size weight:Weight(weight)];
        if ([obj[@"name"] isKindOfClass:NSString.class]) {
            UIFont *font = [UIFont fontWithName:obj[@"name"] size:size];
            if (font) return font;
        }
        return [UIFont systemFontOfSize:size weight:Weight(weight)];
    }
    NSArray *keys;
    if ([hint isEqual:@"point"]) keys = @[@"x", @"y"];
    else if ([hint isEqual:@"size"]) keys = @[@"w", @"h"];
    else if ([hint isEqual:@"rect"]) keys = @[@"x", @"y", @"w", @"h"];
    else if ([hint isEqual:@"insets"] || [hint isEqual:@"edgeInsets"]) keys = @[@"top", @"left", @"bottom", @"right"];
    else if ([hint isEqual:@"transform"] || [hint isEqual:@"transform3d"]) keys = TransformFields();
    if (keys) {
        if (!obj || !FiniteFields(obj, keys)) return Fail(error, @"几何或变换分量必须是有限数字。");
        if ([hint isEqual:@"point"]) return [NSValue valueWithCGPoint:CGPointMake(Scalar(obj, @"x", 0), Scalar(obj, @"y", 0))];
        if ([hint isEqual:@"size"]) return [NSValue valueWithCGSize:CGSizeMake(Scalar(obj, @"w", 0), Scalar(obj, @"h", 0))];
        if ([hint isEqual:@"rect"]) return [NSValue valueWithCGRect:CGRectMake(Scalar(obj, @"x", 0), Scalar(obj, @"y", 0), Scalar(obj, @"w", 0), Scalar(obj, @"h", 0))];
        if ([hint isEqual:@"transform3d"]) return [NSValue valueWithCATransform3D:Matrix(obj)];
        if ([hint isEqual:@"transform"]) return [NSValue valueWithCGAffineTransform:Affine(obj)];
        return [NSValue valueWithUIEdgeInsets:UIEdgeInsetsMake(Scalar(obj, @"top", 0), Scalar(obj, @"left", 0), Scalar(obj, @"bottom", 0), Scalar(obj, @"right", 0))];
    }
    return json;
}

NSString *APPluginNativeHint(NSString *key) {
    if ([key isEqual:@"color"] || [key isEqual:@"colors"] || [key hasSuffix:@"Color"]) return @"color";
    if ([@[@"path", @"shadowPath"] containsObject:key]) return @"path";
    if ([@[@"frame", @"bounds", @"contentsRect", @"contentsCenter"] containsObject:key]) return @"rect";
    if ([@[@"position", @"anchorPoint", @"center"] containsObject:key]) return @"point";
    if ([@[@"size", @"shadowOffset"] containsObject:key]) return @"size";
    if ([@[@"transform", @"sublayerTransform"] containsObject:key]) return @"transform";
    if ([key isEqual:@"font"]) return @"font";
    if ([@[@"layoutMargins", @"directionalLayoutMargins", @"edgeInsets"] containsObject:key]) return @"insets";
    return nil;
}
NSDictionary *APPluginNativeDescribePath(CGPathRef path) {
    if (!path) return @{@"empty": @YES, @"elements": @0};
    __block NSUInteger elements = 0;
    CGPathApplyWithBlock(path, ^(const CGPathElement *element) { (void)element; elements++; });
    NSMutableDictionary *result = [@{@"empty": @(CGPathIsEmpty(path)), @"elements": @(elements)} mutableCopy];
    CGRect bounds = CGPathGetBoundingBox(path);
    if (!CGRectIsNull(bounds) && isfinite(bounds.origin.x) && isfinite(bounds.origin.y) && isfinite(bounds.size.width) && isfinite(bounds.size.height)) result[@"bounds"] = APEncodeRect(bounds);
    return result.copy;
}
id APPluginNativeReadLayerValue(CALayer *layer, NSString *key) {
    if ([key isEqual:@"colors"]) {
        if (![layer isKindOfClass:CAGradientLayer.class]) return NSNull.null;
        NSMutableArray *colors = [NSMutableArray new];
        for (id color in [(CAGradientLayer *)layer colors]) [colors addObject:EncodeColor((__bridge CGColorRef)color)];
        return colors.copy;
    }
    if ([key isEqual:@"path"]) return APPluginNativeDescribePath([layer isKindOfClass:CAShapeLayer.class] ? [(CAShapeLayer *)layer path] : NULL);
    if ([key isEqual:@"shadowPath"]) return APPluginNativeDescribePath(layer.shadowPath);
    if ([key isEqual:@"transform"]) return Transform(layer.transform);
    if ([key isEqual:@"sublayerTransform"]) return Transform(layer.sublayerTransform);
    if ([key isEqual:@"backgroundColor"]) return EncodeColor(layer.backgroundColor);
    if ([key isEqual:@"borderColor"]) return EncodeColor(layer.borderColor);
    if ([key isEqual:@"shadowColor"]) return EncodeColor(layer.shadowColor);
    if ([key isEqual:@"fillColor"]) return EncodeColor([layer isKindOfClass:CAShapeLayer.class] ? [(CAShapeLayer *)layer fillColor] : NULL);
    if ([key isEqual:@"strokeColor"]) return EncodeColor([layer isKindOfClass:CAShapeLayer.class] ? [(CAShapeLayer *)layer strokeColor] : NULL);
    if ([key isEqual:@"foregroundColor"]) return EncodeColor([layer isKindOfClass:CATextLayer.class] ? [(CATextLayer *)layer foregroundColor] : NULL);
    SEL getter, setter;
    if ([APPluginNativeHint(key) isEqual:@"color"] && ColorAccessors(layer, key, &getter, &setter)) return EncodeColor(ReadColor(layer, getter));
    return NSNull.null;
}
NSDictionary *APPluginNativeApplyLayerValue(CALayer *layer, NSString *key, id json, NSString *hint, NSError **error) {
    if (error) *error = nil;
    NSString *inferred = APPluginNativeHint(key);
    if (![inferred isEqual:@"color"] && ![inferred isEqual:@"path"] && ![inferred isEqual:@"transform"]) return nil;
    if (hint && ![hint isEqual:inferred] && !([inferred isEqual:@"transform"] && [hint isEqual:@"transform3d"])) return Fail(error, @"字段类型提示与图层属性不一致，未进行 KVC 回退。");
    if ([key isEqual:@"colors"]) {
        if (![layer isKindOfClass:CAGradientLayer.class]) return Fail(error, @"colors 只属于渐变图层。");
        if (Null(json)) [(CAGradientLayer *)layer setColors:nil];
        else {
            if (![json isKindOfClass:NSArray.class] || [json count] > 64) return Fail(error, @"渐变颜色须为不超过 64 项的颜色数组。");
            NSMutableArray *colors = [NSMutableArray new];
            for (id value in json) {
                UIColor *color = Color(value);
                if (!color) return Fail(error, @"渐变颜色无效，原图层未改变。");
                [colors addObject:(__bridge id)color.CGColor];
            }
            [(CAGradientLayer *)layer setColors:colors.copy];
        }
    } else if ([inferred isEqual:@"path"]) {
        if ([key isEqual:@"path"] && ![layer isKindOfClass:CAShapeLayer.class]) return Fail(error, @"path 只属于形状图层。");
        NSError *failure = nil;
        id path = Null(json) ? nil : Path(json, &failure);
        if (failure) { if (error) *error = failure; return nil; }
        if ([key isEqual:@"shadowPath"]) layer.shadowPath = (__bridge CGPathRef)path;
        else [(CAShapeLayer *)layer setPath:(__bridge CGPathRef)path];
    } else if ([inferred isEqual:@"transform"]) {
        NSDictionary *obj = Null(json) ? @{} : Object(json);
        if (!obj || !FiniteFields(obj, TransformFields())) return Fail(error, @"变换矩阵必须由有限数字组成。");
        CATransform3D transform = Matrix(obj);
        if ([key isEqual:@"transform"]) layer.transform = transform;
        else layer.sublayerTransform = transform;
    } else {
        UIColor *color = Null(json) ? nil : Color(json);
        if (!Null(json) && !color) return Fail(error, @"图层颜色无效。");
        if ([key isEqual:@"backgroundColor"]) layer.backgroundColor = color.CGColor;
        else if ([key isEqual:@"borderColor"]) layer.borderColor = color.CGColor;
        else if ([key isEqual:@"shadowColor"]) layer.shadowColor = color.CGColor;
        else if ([key isEqual:@"fillColor"] || [key isEqual:@"strokeColor"]) {
            if (![layer isKindOfClass:CAShapeLayer.class]) return Fail(error, @"填充色和描边色只属于形状图层。");
            if ([key isEqual:@"fillColor"]) [(CAShapeLayer *)layer setFillColor:color.CGColor];
            else [(CAShapeLayer *)layer setStrokeColor:color.CGColor];
        } else if ([key isEqual:@"foregroundColor"]) {
            if (![layer isKindOfClass:CATextLayer.class]) return Fail(error, @"前景色只属于文字图层。");
            [(CATextLayer *)layer setForegroundColor:color.CGColor];
        } else {
            SEL getter, setter;
            if (!ColorAccessors(layer, key, &getter, &setter)) return Fail(error, @"该图层没有真实且类型匹配的 CGColor 属性。");
            @try { WriteColor(layer, setter, color.CGColor); }
            @catch (NSException *exception) { (void)exception; return Fail(error, @"该图层未接受指定的颜色属性。"); }
        }
    }
    return @{@"ok": @YES, @"applied": @"layer", @"value": APPluginNativeReadLayerValue(layer, key)};
}

APPluginNativeLayerUndo APPluginNativeSnapshotLayerValue(CALayer *layer, NSString *key) {
    if ([key isEqual:@"colors"] && [layer isKindOfClass:CAGradientLayer.class]) {
        NSArray *original = [[(CAGradientLayer *)layer colors] copy];
        return ^(CALayer *target) { if ([target isKindOfClass:CAGradientLayer.class]) [(CAGradientLayer *)target setColors:original]; };
    }
    if (([key isEqual:@"path"] && [layer isKindOfClass:CAShapeLayer.class]) || [key isEqual:@"shadowPath"]) {
        BOOL shadow = [key isEqual:@"shadowPath"];
        id original = (__bridge id)(shadow ? layer.shadowPath : [(CAShapeLayer *)layer path]);
        return ^(CALayer *target) {
            if (shadow) target.shadowPath = (__bridge CGPathRef)original;
            else if ([target isKindOfClass:CAShapeLayer.class]) [(CAShapeLayer *)target setPath:(__bridge CGPathRef)original];
        };
    }
    if ([@[@"transform", @"sublayerTransform"] containsObject:key]) {
        BOOL sublayer = [key isEqual:@"sublayerTransform"];
        CATransform3D original = sublayer ? layer.sublayerTransform : layer.transform;
        return ^(CALayer *target) { if (sublayer) target.sublayerTransform = original; else target.transform = original; };
    }
    CGColorRef color;
    if ([key isEqual:@"backgroundColor"]) color = layer.backgroundColor;
    else if ([key isEqual:@"borderColor"]) color = layer.borderColor;
    else if ([key isEqual:@"shadowColor"]) color = layer.shadowColor;
    else if ([key isEqual:@"fillColor"] && [layer isKindOfClass:CAShapeLayer.class]) color = [(CAShapeLayer *)layer fillColor];
    else if ([key isEqual:@"strokeColor"] && [layer isKindOfClass:CAShapeLayer.class]) color = [(CAShapeLayer *)layer strokeColor];
    else if ([key isEqual:@"foregroundColor"] && [layer isKindOfClass:CATextLayer.class]) color = [(CATextLayer *)layer foregroundColor];
    else {
        SEL getter, setter;
        if (![APPluginNativeHint(key) isEqual:@"color"] || !ColorAccessors(layer, key, &getter, &setter)) return nil;
        id original = (__bridge id)ReadColor(layer, getter);
        return ^(CALayer *target) {
            SEL currentGetter, currentSetter;
            if (ColorAccessors(target, key, &currentGetter, &currentSetter)) WriteColor(target, currentSetter, (__bridge CGColorRef)original);
        };
    }
    id original = (__bridge id)color;
    return ^(CALayer *target) {
        CGColorRef value = (__bridge CGColorRef)original;
        if ([key isEqual:@"backgroundColor"]) target.backgroundColor = value;
        else if ([key isEqual:@"borderColor"]) target.borderColor = value;
        else if ([key isEqual:@"shadowColor"]) target.shadowColor = value;
        else if ([key isEqual:@"fillColor"] && [target isKindOfClass:CAShapeLayer.class]) [(CAShapeLayer *)target setFillColor:value];
        else if ([key isEqual:@"strokeColor"] && [target isKindOfClass:CAShapeLayer.class]) [(CAShapeLayer *)target setStrokeColor:value];
        else if ([key isEqual:@"foregroundColor"] && [target isKindOfClass:CATextLayer.class]) [(CATextLayer *)target setForegroundColor:value];
    };
}

NSDictionary *APPluginNativeDescribeLayer(CALayer *layer) {
    NSMutableDictionary *obj = [@{@"class": NSStringFromClass(layer.class), @"frame": APEncodeRect(layer.frame), @"bounds": APEncodeRect(layer.bounds),
        @"position": APEncodePoint(layer.position), @"anchorPoint": APEncodePoint(layer.anchorPoint), @"zPosition": @(layer.zPosition), @"opacity": @(layer.opacity),
        @"hidden": @(layer.hidden), @"masksToBounds": @(layer.masksToBounds), @"cornerRadius": @(layer.cornerRadius), @"borderWidth": @(layer.borderWidth),
        @"shadowOpacity": @(layer.shadowOpacity), @"shadowRadius": @(layer.shadowRadius), @"shadowOffset": APEncodeSize(layer.shadowOffset),
        @"sublayers": @(layer.sublayers.count), @"superlayer": layer.superlayer ? NSStringFromClass(layer.superlayer.class) : NSNull.null} mutableCopy];
    for (NSString *key in @[@"backgroundColor", @"borderColor", @"shadowColor", @"shadowPath"]) obj[key] = APPluginNativeReadLayerValue(layer, key);
    if ([layer isKindOfClass:CAShapeLayer.class]) {
        CAShapeLayer *shape = (CAShapeLayer *)layer;
        for (NSString *key in @[@"fillColor", @"strokeColor", @"path"]) obj[key] = APPluginNativeReadLayerValue(layer, key);
        [obj addEntriesFromDictionary:@{@"lineWidth": @(shape.lineWidth), @"strokeStart": @(shape.strokeStart), @"strokeEnd": @(shape.strokeEnd),
            @"miterLimit": @(shape.miterLimit), @"fillRule": shape.fillRule, @"lineCap": shape.lineCap, @"lineJoin": shape.lineJoin}];
    }
    if ([layer isKindOfClass:CAGradientLayer.class]) {
        CAGradientLayer *gradient = (CAGradientLayer *)layer;
        [obj addEntriesFromDictionary:@{@"colors": APPluginNativeReadLayerValue(layer, @"colors"), @"locations": gradient.locations ?: @[],
            @"startPoint": APEncodePoint(gradient.startPoint), @"endPoint": APEncodePoint(gradient.endPoint), @"type": gradient.type}];
    }
    if ([layer isKindOfClass:CATextLayer.class]) {
        CATextLayer *text = (CATextLayer *)layer;
        [obj addEntriesFromDictionary:@{@"string": APPluginNativeEncode(text.string), @"fontSize": @(text.fontSize),
            @"foregroundColor": APPluginNativeReadLayerValue(layer, @"foregroundColor"), @"alignmentMode": text.alignmentMode, @"truncationMode": text.truncationMode}];
    }
    if ([layer isKindOfClass:CAEmitterLayer.class]) {
        CAEmitterLayer *emitter = (CAEmitterLayer *)layer;
        [obj addEntriesFromDictionary:@{@"emitterShape": emitter.emitterShape, @"emitterMode": emitter.emitterMode, @"birthRate": @(emitter.birthRate)}];
    }
    return obj.copy;
}
