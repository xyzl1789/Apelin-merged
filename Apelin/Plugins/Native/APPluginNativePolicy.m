// SPDX-License-Identifier: MIT
// 基于 Luros v1.0.8（93341227）；版权及许可见同目录 LICENSE。
#import "APPluginNativePolicy.h"
#import "APPluginNativeValues.h"
#import <objc/runtime.h>
#import <math.h>

NSError *APNativeError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"APPluginNativeSession" code:code userInfo:@{NSLocalizedDescriptionKey:message}];
}
static const char APProtectedKey;
void APPluginNativeSetProtectedRoot(UIView *view, BOOL protectedRoot) {
    NSCAssert(NSThread.isMainThread, @"安全子树标记必须在主线程设置");
    objc_setAssociatedObject(view, &APProtectedKey, @(protectedRoot), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static BOOL APNameSensitive(NSString *name) {
    NSString *lower = name.lowercaseString;
    for (NSString *word in @[@"approval", @"authorization", @"authentication", @"credential", @"permission", @"signin", @"keychain", @"nativegrant"]) {
        if ([lower containsString:word]) return YES;
    }
    return NO;
}
static BOOL APProtectedView(UIView *view) {
    NSUInteger depth = 0;
    for (UIView *node = view; node && depth++ < 256; node = node.superview) {
        if ([objc_getAssociatedObject(node, &APProtectedKey) boolValue] || APNameSensitive(NSStringFromClass(node.class))) return YES;
        if ([node isKindOfClass:UITextField.class] && ((UITextField *)node).secureTextEntry) return YES;
        if ([node isKindOfClass:UITextView.class] && ((UITextView *)node).secureTextEntry) return YES;
        UIResponder *responder = node.nextResponder;
        if ([responder isKindOfClass:UIViewController.class] && APNameSensitive(NSStringFromClass(responder.class))) return YES;
    }
    return depth >= 256;
}
BOOL APNativeProtectedObject(id object) {
    if ([object isKindOfClass:UIView.class]) return APProtectedView(object);
    if ([object isKindOfClass:CALayer.class]) {
        NSUInteger depth = 0;
        for (CALayer *layer = object; layer && depth++ < 256; layer = layer.superlayer) {
            if (APNameSensitive(NSStringFromClass(layer.class))) return YES;
            if ([layer.delegate isKindOfClass:UIView.class] && APProtectedView((UIView *)layer.delegate)) return YES;
        }
        return depth >= 256;
    }
    return YES;
}
static BOOL APJSONWalk(id value, NSUInteger depth, NSUInteger maxDepth, NSUInteger maxNodes, NSUInteger *nodes) {
    if (++*nodes > maxNodes || depth > maxDepth) return NO;
    if (value == NSNull.null) return YES;
    if ([value isKindOfClass:NSString.class]) return [value length] <= 16384;
    if ([value isKindOfClass:NSNumber.class]) return isfinite([value doubleValue]);
    if ([value isKindOfClass:NSArray.class]) {
        for (id item in value) if (!APJSONWalk(item, depth + 1, maxDepth, maxNodes, nodes)) return NO;
        return YES;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        for (id key in value) {
            if (![key isKindOfClass:NSString.class] || [key length] > 256 || !APJSONWalk(value[key], depth + 1, maxDepth, maxNodes, nodes)) return NO;
        }
        return YES;
    }
    return NO;
}
BOOL APNativeJSON(id value, NSUInteger byteLimit) {
    NSUInteger nodes = 0;
    if (!value || !APJSONWalk(value, 0, byteLimit >= 1048576 ? 140 : 20, byteLimit >= 1048576 ? 100000 : 20000, &nodes)) return NO;
    @try {
        NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingFragmentsAllowed error:NULL];
        return data && data.length <= byteLimit;
    } @catch (__unused NSException *exception) { return NO; }
}
static id APEventWalk(id value, NSUInteger depth, NSUInteger *remaining) {
    if (!*remaining || !value || value == NSNull.null || depth > 8) return NSNull.null;
    (*remaining)--;
    if ([value isKindOfClass:NSString.class]) return [value length] <= 4096 ? value : [value substringToIndex:4096];
    if ([value isKindOfClass:NSNumber.class]) return isfinite([value doubleValue]) ? value : NSNull.null;
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *array = [NSMutableArray array];
        for (id item in value) { if (array.count == 64 || !*remaining) break; [array addObject:APEventWalk(item, depth + 1, remaining)]; }
        return array;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *dict = [NSMutableDictionary dictionary];
        for (id key in value) {
            if (dict.count == 64 || !*remaining) break;
            if ([key isKindOfClass:NSString.class] && [key length] <= 256) dict[key] = APEventWalk(value[key], depth + 1, remaining);
        }
        return dict;
    }
    if ([value isKindOfClass:UIColor.class] || [value isKindOfClass:UIFont.class] || [value isKindOfClass:NSValue.class]) return APPluginNativeEncode(value);
    // 不调用任意对象的 description 或 KVC，也不序列化通知中的凭据对象。
    return @{@"class": NSStringFromClass([value class])};
}
id APNativeEventValue(id value) { NSUInteger remaining = 512; return APEventWalk(value, 0, &remaining); }

static NSDictionary *APViewProperties(void) {
    static NSDictionary *map; static dispatch_once_t once;
    dispatch_once(&once, ^{ map = @{
        @"frame":@"rect", @"bounds":@"rect", @"center":@"point", @"transform":@"transform",
        @"alpha":@"number", @"hidden":@"bool", @"opaque":@"bool", @"clipsToBounds":@"bool",
        @"backgroundColor":@"color", @"tintColor":@"color", @"contentMode":@"integer",
        @"layoutMargins":@"insets", @"preservesSuperviewLayoutMargins":@"bool",
        @"translatesAutoresizingMaskIntoConstraints":@"bool", @"autoresizingMask":@"integer",
        @"userInteractionEnabled":@"bool", @"accessibilityIdentifier":@"string"
    }; }); return map;
}
static NSDictionary *APLayerProperties(void) {
    static NSDictionary *map; static dispatch_once_t once;
    dispatch_once(&once, ^{ map = @{
        @"frame":@"rect", @"bounds":@"rect", @"position":@"point", @"anchorPoint":@"point",
        @"zPosition":@"number", @"anchorPointZ":@"number", @"transform":@"transform3d", @"sublayerTransform":@"transform3d",
        @"opacity":@"number", @"hidden":@"bool", @"opaque":@"bool", @"masksToBounds":@"bool",
        @"cornerRadius":@"number", @"maskedCorners":@"integer", @"cornerCurve":@"string", @"borderWidth":@"number",
        @"backgroundColor":@"color", @"borderColor":@"color", @"shadowColor":@"color", @"shadowPath":@"path",
        @"shadowOpacity":@"number", @"shadowRadius":@"number", @"shadowOffset":@"size",
        @"contentsRect":@"rect", @"contentsCenter":@"rect", @"contentsScale":@"number",
        @"rasterizationScale":@"number", @"shouldRasterize":@"bool", @"doubleSided":@"bool",
        @"allowsEdgeAntialiasing":@"bool", @"allowsGroupOpacity":@"bool", @"geometryFlipped":@"bool"
    }; }); return map;
}
NSString *APNativePropertyHint(id target, NSString *key) {
    if (![key isKindOfClass:NSString.class] || !key.length || [key containsString:@"."] || [key hasPrefix:@"_"]) return nil;
    if ([target isKindOfClass:UIView.class]) {
        NSString *hint = APViewProperties()[key]; if (hint) return hint;
        if ([target isKindOfClass:UILabel.class] || [target isKindOfClass:UITextField.class] || [target isKindOfClass:UITextView.class]) {
            NSDictionary *text = @{@"text":@"string", @"textColor":@"color", @"font":@"font", @"textAlignment":@"integer"};
            if (text[key]) return text[key];
        }
        if ([target isKindOfClass:UILabel.class]) {
            NSDictionary *label = @{@"numberOfLines":@"integer", @"lineBreakMode":@"integer", @"adjustsFontSizeToFitWidth":@"bool", @"minimumScaleFactor":@"number", @"highlightedTextColor":@"color", @"highlighted":@"bool"};
            if (label[key]) return label[key];
        }
        if ([target isKindOfClass:UIButton.class]) {
            if ([key isEqual:@"title"]) return @"string";
            if ([key isEqual:@"titleColor"]) return @"color";
        }
        if ([target isKindOfClass:UIControl.class]) {
            if ([@[@"enabled", @"selected", @"highlighted"] containsObject:key]) return @"bool";
        }
        if ([target isKindOfClass:UISlider.class] && [@[@"value", @"minimumValue", @"maximumValue"] containsObject:key]) return @"number";
        if ([target isKindOfClass:UISwitch.class] && [key isEqual:@"on"]) return @"bool";
        if ([target isKindOfClass:UIStepper.class] && [@[@"value", @"minimumValue", @"maximumValue", @"stepValue"] containsObject:key]) return @"number";
        if ([target isKindOfClass:UISegmentedControl.class] && [key isEqual:@"selectedSegmentIndex"]) return @"integer";
        if ([target isKindOfClass:UIPageControl.class] && [@[@"currentPage", @"numberOfPages"] containsObject:key]) return @"integer";
        if ([target isKindOfClass:UIStackView.class]) {
            NSDictionary *stack = @{@"axis":@"integer", @"alignment":@"integer", @"distribution":@"integer", @"spacing":@"number", @"layoutMarginsRelativeArrangement":@"bool", @"baselineRelativeArrangement":@"bool"};
            if (stack[key]) return stack[key];
        }
    }
    if ([target isKindOfClass:CALayer.class]) {
        NSString *hint = APLayerProperties()[key]; if (hint) return hint;
        if ([target isKindOfClass:CAShapeLayer.class]) {
            NSDictionary *shape = @{@"fillColor":@"color", @"strokeColor":@"color", @"path":@"path", @"lineWidth":@"number", @"strokeStart":@"number", @"strokeEnd":@"number", @"miterLimit":@"number", @"fillRule":@"string", @"lineCap":@"string", @"lineJoin":@"string", @"lineDashPhase":@"number", @"lineDashPattern":@"numbers"};
            if (shape[key]) return shape[key];
        }
        if ([target isKindOfClass:CAGradientLayer.class]) {
            NSDictionary *gradient = @{@"colors":@"color", @"locations":@"numbers", @"startPoint":@"point", @"endPoint":@"point", @"type":@"string"};
            if (gradient[key]) return gradient[key];
        }
        if ([target isKindOfClass:CATextLayer.class]) {
            NSDictionary *text = @{@"string":@"string", @"fontSize":@"number", @"foregroundColor":@"color", @"alignmentMode":@"string", @"truncationMode":@"string", @"wrapped":@"bool"};
            if (text[key]) return text[key];
        }
        if ([target isKindOfClass:CAEmitterLayer.class]) {
            NSDictionary *emitter = @{@"emitterPosition":@"point", @"emitterSize":@"size", @"emitterShape":@"string", @"emitterMode":@"string", @"birthRate":@"number", @"lifetime":@"number", @"velocity":@"number", @"scale":@"number", @"spin":@"number", @"seed":@"integer"};
            if (emitter[key]) return emitter[key];
        }
    }
    return nil;
}
BOOL APNativePropertyAllowed(id target, NSString *key) { return APNativePropertyHint(target, key) != nil; }
static SEL APGetter(id target, NSString *key) {
    SEL direct = NSSelectorFromString(key);
    if (class_getInstanceMethod([target class], direct)) return direct;
    NSString *isName = [@"is" stringByAppendingString:[key stringByReplacingCharactersInRange:NSMakeRange(0, 1) withString:[[key substringToIndex:1] uppercaseString]]];
    return NSSelectorFromString(isName);
}
static NSInvocation *APInvocation(id target, SEL selector, NSError **error) {
    Method method = class_getInstanceMethod([target class], selector);
    if (!method) { if (error) *error = APNativeError(1, @"类型没有此原生属性"); return nil; }
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
    invocation.target = target; invocation.selector = selector;
    return invocation;
}
id APNativeReadProperty(id target, NSString *key, NSError **error) {
    if (!APNativePropertyAllowed(target, key)) { if (error) *error = APNativeError(1, @"属性未列入安全类型表"); return nil; }
    if ([target isKindOfClass:UIButton.class] && [key isEqual:@"title"]) return [(UIButton *)target titleForState:UIControlStateNormal];
    if ([target isKindOfClass:UIButton.class] && [key isEqual:@"titleColor"]) return [(UIButton *)target titleColorForState:UIControlStateNormal];
    NSInvocation *invocation = APInvocation(target, APGetter(target, key), error); if (!invocation) return nil;
    if (invocation.methodSignature.numberOfArguments != 2) { if (error) *error = APNativeError(1, @"属性读取签名不匹配"); return nil; }
    [invocation invoke];
    const char *type = invocation.methodSignature.methodReturnType;
    if (type[0] == '@') { __unsafe_unretained id result; [invocation getReturnValue:&result]; return result; }
#define AP_READ_CASE(code, T, box) case code: { T v; [invocation getReturnValue:&v]; return @(box); }
    switch (type[0]) {
        AP_READ_CASE('B', BOOL, v) AP_READ_CASE('c', char, v) AP_READ_CASE('C', unsigned char, v)
        AP_READ_CASE('s', short, v) AP_READ_CASE('S', unsigned short, v) AP_READ_CASE('i', int, v) AP_READ_CASE('I', unsigned int, v)
        AP_READ_CASE('l', long, v) AP_READ_CASE('L', unsigned long, v) AP_READ_CASE('q', long long, v) AP_READ_CASE('Q', unsigned long long, v)
        AP_READ_CASE('f', float, v) AP_READ_CASE('d', double, v)
        case '{': {
            NSUInteger size = invocation.methodSignature.methodReturnLength;
            if (size > 256) break;
            unsigned char bytes[256] = {0}; [invocation getReturnValue:bytes]; return [NSValue valueWithBytes:bytes objCType:type];
        }
        default: break;
    }
#undef AP_READ_CASE
    if (error) *error = APNativeError(1, @"属性返回类型不允许"); return nil;
}
BOOL APNativeWriteProperty(id target, NSString *key, id value, NSError **error) {
    NSString *hint = APNativePropertyHint(target, key);
    if (!hint) { if (error) *error = APNativeError(1, @"属性未列入安全类型表"); return NO; }
    if ([target isKindOfClass:UIButton.class] && [key isEqual:@"title"]) { [(UIButton *)target setTitle:value forState:UIControlStateNormal]; return YES; }
    if ([target isKindOfClass:UIButton.class] && [key isEqual:@"titleColor"]) { [(UIButton *)target setTitleColor:value forState:UIControlStateNormal]; return YES; }
    NSString *selector = [NSString stringWithFormat:@"set%@%@:", [[key substringToIndex:1] uppercaseString], [key substringFromIndex:1]];
    NSInvocation *invocation = APInvocation(target, NSSelectorFromString(selector), error); if (!invocation) return NO;
    if (invocation.methodSignature.numberOfArguments != 3 || strcmp(invocation.methodSignature.methodReturnType, "v")) {
        if (error) *error = APNativeError(1, @"属性写入签名不匹配"); return NO;
    }
    const char *type = [invocation.methodSignature getArgumentTypeAtIndex:2];
    BOOL accepted = YES;
    if (type[0] == '@') {
        accepted = !value || ([hint isEqual:@"color"] && [value isKindOfClass:UIColor.class]) || ([hint isEqual:@"font"] && [value isKindOfClass:UIFont.class]) || ([hint isEqual:@"string"] && [value isKindOfClass:NSString.class]) || ([hint isEqual:@"numbers"] && [value isKindOfClass:NSArray.class]);
        if (accepted) { id argument = value; [invocation setArgument:&argument atIndex:2]; }
    } else if (type[0] == '{' && [value isKindOfClass:NSValue.class] && !strcmp([value objCType], type)) {
        NSUInteger size = 0; NSGetSizeAndAlignment(type, &size, NULL);
        if (size > 256) accepted = NO;
        else { unsigned char bytes[256] = {0}; [value getValue:bytes size:size]; [invocation setArgument:bytes atIndex:2]; }
    } else if ([value isKindOfClass:NSNumber.class]) {
#define AP_WRITE_CASE(code, T, method) case code: { T v = [value method]; [invocation setArgument:&v atIndex:2]; break; }
        switch (type[0]) {
            AP_WRITE_CASE('B', BOOL, boolValue) AP_WRITE_CASE('c', char, charValue) AP_WRITE_CASE('C', unsigned char, unsignedCharValue)
            AP_WRITE_CASE('s', short, shortValue) AP_WRITE_CASE('S', unsigned short, unsignedShortValue) AP_WRITE_CASE('i', int, intValue) AP_WRITE_CASE('I', unsigned int, unsignedIntValue)
            AP_WRITE_CASE('l', long, longValue) AP_WRITE_CASE('L', unsigned long, unsignedLongValue) AP_WRITE_CASE('q', long long, longLongValue) AP_WRITE_CASE('Q', unsigned long long, unsignedLongLongValue)
            AP_WRITE_CASE('f', float, floatValue) AP_WRITE_CASE('d', double, doubleValue)
            default: accepted = NO;
        }
#undef AP_WRITE_CASE
    } else accepted = NO;
    if (!accepted) { if (error) *error = APNativeError(1, @"值与原生属性的真实类型不匹配"); return NO; }
    [invocation invoke]; return YES;
}
static NSString *APType(char *encoding) { if (!encoding) return @""; NSString *s = @(encoding); free(encoding); return s; }
BOOL APNativeMethodMatches(Method method, NSString *signature) {
    if (!method) return NO;
    NSString *result = APType(method_copyReturnType(method)); unsigned int count = method_getNumberOfArguments(method);
    BOOL object = [result isEqual:@"@"] || [result hasPrefix:@"@\""];
    if ([signature isEqual:@"v"]) return count == 2 && [result isEqual:@"v"];
    if ([signature isEqual:@"o"]) return count == 2 && object;
    if (count != 3 || ![result isEqual:@"v"]) return NO;
    NSString *arg = APType(method_copyArgumentType(method, 2));
    if ([signature isEqual:@"vo"]) return [arg isEqual:@"@"] || [arg hasPrefix:@"@\""];
    return [signature isEqual:@"vd"] && [arg isEqual:@"d"];
}
NSString *APNativeHookProperty(NSString *selector) {
    if ([selector hasPrefix:@"set"] && [selector hasSuffix:@":"] && selector.length > 4) {
        NSString *part = [selector substringWithRange:NSMakeRange(3, selector.length - 4)];
        return [[[part substringToIndex:1] lowercaseString] stringByAppendingString:[part substringFromIndex:1]];
    }
    return selector;
}
BOOL APNativeHookAllowed(Class cls, NSString *selector, NSString *signature) {
    if (![cls isSubclassOfClass:UIView.class] && ![cls isSubclassOfClass:CALayer.class]) return NO;
    if ([signature isEqual:@"v"]) return [@[@"layoutSubviews", @"didMoveToSuperview", @"didMoveToWindow", @"layoutSublayers", @"setNeedsLayout", @"setNeedsDisplay", @"layoutIfNeeded"] containsObject:selector];
    NSString *key = APNativeHookProperty(selector);
    // 用真实类但不构造自定义对象；这里只接受基类提供的视觉属性。
    NSArray *bases = @[UIView.class, UILabel.class, UITextField.class, UITextView.class, CALayer.class, CAShapeLayer.class, CAGradientLayer.class, CATextLayer.class];
    for (Class base in bases) {
        if (![cls isSubclassOfClass:base]) continue;
        Method method = class_getInstanceMethod(base, NSSelectorFromString(selector));
        if (!method || !APNativeMethodMatches(method, signature)) continue;
        if ([@[@"backgroundColor", @"tintColor", @"textColor", @"font", @"text", @"string"] containsObject:key]) return YES;
    }
    return NO;
}

static NSMapTable *APOwners(void) {
    static NSMapTable *table; static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality valueOptions:NSPointerFunctionsStrongMemory]; }); return table;
}
static NSMapTable *APClaims(void) {
    static NSMapTable *table; static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality valueOptions:NSPointerFunctionsStrongMemory]; }); return table;
}
NSString *APNativeObjectOwner(id object) { return object ? [APOwners() objectForKey:object] : nil; }
void APNativeOwnObject(id object, NSString *owner) { [APOwners() setObject:owner forKey:object]; }
void APNativeDisownObject(id object, NSString *owner) { if ([APNativeObjectOwner(object) isEqual:owner]) [APOwners() removeObjectForKey:object]; }
static id APClaimTarget(id target) { return [target isKindOfClass:UIView.class] ? [(UIView *)target layer] : target; }
static NSString *APClaimKey(NSString *key) {
    if ([@[@"frame", @"bounds", @"center", @"position", @"anchorPoint", @"transform", @"anchorPointZ", @"zPosition"] containsObject:key]) return @"geometry";
    if ([key isEqual:@"alpha"]) return @"opacity";
    if ([key isEqual:@"clipsToBounds"]) return @"masksToBounds";
    return key;
}
BOOL APNativePropertyAvailable(id target, NSString *key, NSString *owner) {
    NSString *active = [[APClaims() objectForKey:APClaimTarget(target)] objectForKey:APClaimKey(key)];
    return !active || [active isEqual:owner];
}
BOOL APNativeClaimProperty(id target, NSString *key, NSString *owner, NSError **error) {
    if (!APNativePropertyAvailable(target, key, owner)) { if (error) *error = APNativeError(3, @"此属性或几何别名已由另一个插件实例占用"); return NO; }
    id canonical = APClaimTarget(target); NSMutableDictionary *map = [APClaims() objectForKey:canonical];
    if (!map) { map = [NSMutableDictionary dictionary]; [APClaims() setObject:map forKey:canonical]; }
    map[APClaimKey(key)] = owner; return YES;
}
void APNativeReleaseClaims(NSString *owner, NSHashTable *targets) {
    for (id object in APClaims().keyEnumerator.allObjects) {
        if (targets && ![targets containsObject:object]) continue;
        NSMutableDictionary *map = [APClaims() objectForKey:object];
        for (NSString *key in map.allKeys) if ([map[key] isEqual:owner]) [map removeObjectForKey:key];
        if (!map.count) [APClaims() removeObjectForKey:object];
    }
}
BOOL APNativeRateAllow(NSString *pluginIdentifier) {
    static NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *rates; static dispatch_once_t once;
    dispatch_once(&once, ^{ rates = [NSMutableDictionary dictionary]; });
    CFTimeInterval now = CACurrentMediaTime();
    for (NSString *key in rates.allKeys) {
        NSMutableArray *stamps = rates[key];
        while (stamps.count && now - [stamps.firstObject doubleValue] >= 1.0) [stamps removeObjectAtIndex:0];
        if (!stamps.count) [rates removeObjectForKey:key];
    }
    NSMutableArray *stamps = rates[pluginIdentifier];
    if (stamps.count >= 60 || (!stamps && rates.count >= 1024)) return NO;
    if (!stamps) { stamps = [NSMutableArray array]; rates[pluginIdentifier] = stamps; }
    [stamps addObject:@(now)]; return YES;
}
