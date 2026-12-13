#import "PluginNativeExceptionGuard.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <string.h>

// 对齐 Luros e62b0ca0 的运行时编组；只传递签名能表示的值，不猜测 IMP ABI。
static const char *LPStripQualifiers(const char *type) {
    if (!type) return "";
    while (*type == 'r' || *type == 'n' || *type == 'N' || *type == 'o' ||
           *type == 'O' || *type == 'R' || *type == 'V') type++;
    return type;
}

@implementation PluginNativeExceptionGuard
+ (id)catching:(id (^)(void))block error:(NSString **)error {
    @try { return block(); }
    @catch (NSException *exception) {
        if (error) *error = exception.reason ?: exception.name;
        return nil;
    }
}

+ (id)invokeTarget:(id)target selector:(SEL)selector arguments:(NSArray *)arguments
    hasReturnValue:(BOOL *)hasReturnValue error:(NSString **)error {
    if (hasReturnValue) *hasReturnValue = NO;
    if (error) *error = nil;
    @try {
        NSMethodSignature *sig = [target methodSignatureForSelector:selector];
        if (!sig) {
            if (error) *error = [NSString stringWithFormat:@"目标不响应 %@", NSStringFromSelector(selector)];
            return nil;
        }
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        inv.target = target;
        inv.selector = selector;
        NSUInteger paramCount = sig.numberOfArguments > 2 ? sig.numberOfArguments - 2 : 0;
        NSMutableArray *retained = [NSMutableArray arrayWithCapacity:paramCount];
        for (NSUInteger i = 0; i < paramCount; i++) {
            const char *type = LPStripQualifiers([sig getArgumentTypeAtIndex:i + 2]);
            id val = i < arguments.count ? arguments[i] : NSNull.null;
            BOOL isNull = val == nil || val == NSNull.null;
            switch (type[0]) {
                case '@': case '#': {
                    id obj = isNull ? nil : val;
                    if (obj) [retained addObject:obj];
                    [inv setArgument:&obj atIndex:i + 2];
                    break;
                }
                case ':': {
                    SEL value = !isNull && [val isKindOfClass:NSString.class] ? NSSelectorFromString(val) : NULL;
                    [inv setArgument:&value atIndex:i + 2];
                    break;
                }
#define LP_NUMBER_ARGUMENT(code, ctype, getter, fallback) \
                case code: { \
                    ctype value = !isNull && [val isKindOfClass:NSNumber.class] ? [val getter] : fallback; \
                    [inv setArgument:&value atIndex:i + 2]; break; \
                }
                LP_NUMBER_ARGUMENT('B', bool, boolValue, false)
                LP_NUMBER_ARGUMENT('c', char, charValue, 0)
                LP_NUMBER_ARGUMENT('C', unsigned char, unsignedCharValue, 0)
                LP_NUMBER_ARGUMENT('s', short, shortValue, 0)
                LP_NUMBER_ARGUMENT('S', unsigned short, unsignedShortValue, 0)
                LP_NUMBER_ARGUMENT('i', int, intValue, 0)
                LP_NUMBER_ARGUMENT('I', unsigned int, unsignedIntValue, 0)
                LP_NUMBER_ARGUMENT('l', long, longValue, 0)
                LP_NUMBER_ARGUMENT('L', unsigned long, unsignedLongValue, 0)
                LP_NUMBER_ARGUMENT('q', long long, longLongValue, 0)
                LP_NUMBER_ARGUMENT('Q', unsigned long long, unsignedLongLongValue, 0)
                LP_NUMBER_ARGUMENT('f', float, floatValue, 0.0f)
                LP_NUMBER_ARGUMENT('d', double, doubleValue, 0.0)
#undef LP_NUMBER_ARGUMENT
                case '{': {
#define LP_STRUCT_ARGUMENT(prefix, ctype, getter, fallback) \
                    if (strncmp(type, prefix, sizeof(prefix) - 1) == 0) { \
                        ctype value = !isNull && [val isKindOfClass:NSValue.class] ? [val getter] : fallback; \
                        [inv setArgument:&value atIndex:i + 2]; \
                    }
                    LP_STRUCT_ARGUMENT("{CGRect=", CGRect, CGRectValue, CGRectZero)
                    else LP_STRUCT_ARGUMENT("{CGPoint=", CGPoint, CGPointValue, CGPointZero)
                    else LP_STRUCT_ARGUMENT("{CGSize=", CGSize, CGSizeValue, CGSizeZero)
                    else LP_STRUCT_ARGUMENT("{UIEdgeInsets=", UIEdgeInsets, UIEdgeInsetsValue, UIEdgeInsetsZero)
                    else LP_STRUCT_ARGUMENT("{_NSRange=", NSRange, rangeValue, NSMakeRange(0, 0))
                    else LP_STRUCT_ARGUMENT("{CGAffineTransform=", CGAffineTransform, CGAffineTransformValue, CGAffineTransformIdentity)
                    else {
                        if (error) *error = [NSString stringWithFormat:@"不支持第 %lu 项结构体参数 %s", (unsigned long)i, type];
                        return nil;
                    }
#undef LP_STRUCT_ARGUMENT
                    break;
                }
                case '^': case '?': {
                    void *ptr = NULL;
                    [inv setArgument:&ptr atIndex:i + 2];
                    break;
                }
                default:
                    if (error) *error = [NSString stringWithFormat:@"不支持第 %lu 项参数类型 %s", (unsigned long)i, type];
                    return nil;
            }
        }
        [inv invoke];
        const char *retType = LPStripQualifiers(sig.methodReturnType);
        if (retType[0] == 'v') return nil;
        if (hasReturnValue) *hasReturnValue = YES;
        switch (retType[0]) {
            case '@': case '#': {
                __unsafe_unretained id raw = nil;
                [inv getReturnValue:&raw];
                id strongObject = raw;
                return strongObject;
            }
            case ':': {
                SEL value = NULL;
                [inv getReturnValue:&value];
                return value ? NSStringFromSelector(value) : nil;
            }
#define LP_NUMBER_RETURN(code, ctype, fallback) \
            case code: { ctype value = fallback; [inv getReturnValue:&value]; return @(value); }
            LP_NUMBER_RETURN('B', bool, false)
            LP_NUMBER_RETURN('c', char, 0)
            LP_NUMBER_RETURN('C', unsigned char, 0)
            LP_NUMBER_RETURN('s', short, 0)
            LP_NUMBER_RETURN('S', unsigned short, 0)
            LP_NUMBER_RETURN('i', int, 0)
            LP_NUMBER_RETURN('I', unsigned int, 0)
            LP_NUMBER_RETURN('l', long, 0)
            LP_NUMBER_RETURN('L', unsigned long, 0)
            LP_NUMBER_RETURN('q', long long, 0)
            LP_NUMBER_RETURN('Q', unsigned long long, 0)
            LP_NUMBER_RETURN('f', float, 0.0f)
            LP_NUMBER_RETURN('d', double, 0.0)
#undef LP_NUMBER_RETURN
            case '{': {
#define LP_STRUCT_RETURN(prefix, ctype, fallback, factory) \
                if (strncmp(retType, prefix, sizeof(prefix) - 1) == 0) { \
                    ctype value = fallback; [inv getReturnValue:&value]; return [NSValue factory:value]; \
                }
                LP_STRUCT_RETURN("{CGRect=", CGRect, CGRectZero, valueWithCGRect)
                else LP_STRUCT_RETURN("{CGPoint=", CGPoint, CGPointZero, valueWithCGPoint)
                else LP_STRUCT_RETURN("{CGSize=", CGSize, CGSizeZero, valueWithCGSize)
                else LP_STRUCT_RETURN("{UIEdgeInsets=", UIEdgeInsets, UIEdgeInsetsZero, valueWithUIEdgeInsets)
                else LP_STRUCT_RETURN("{_NSRange=", NSRange, NSMakeRange(0, 0), valueWithRange)
                else LP_STRUCT_RETURN("{CGAffineTransform=", CGAffineTransform, CGAffineTransformIdentity, valueWithCGAffineTransform)
#undef LP_STRUCT_RETURN
                return nil;
            }
            default: return nil;
        }
    } @catch (NSException *exception) {
        if (error) *error = exception.reason ?: exception.name;
        return nil;
    }
}

+ (BOOL)fulfillDeferredMenuElement:(UIMenuElement *)element
                        completion:(void (^)(NSArray<UIMenuElement *> *_Nullable))completion {
    @try {
        id raw = nil;
        SEL providerSelector = NSSelectorFromString(@"elementProvider");
        if ([element respondsToSelector:providerSelector]) raw = ((id (*)(id, SEL))objc_msgSend)(element, providerSelector);
        if (!raw) {
            for (Class cls = element.class; cls && cls != NSObject.class; cls = class_getSuperclass(cls)) {
                Ivar ivar = class_getInstanceVariable(cls, "_elementProvider");
                if (ivar) { raw = object_getIvar(element, ivar); if (raw) break; }
            }
        }
        if (!raw) {
            @try { raw = [element valueForKey:@"elementProvider"]; }
            @catch (NSException *ignored) { raw = nil; }
        }
        if (!raw) return NO;
        typedef void (^LPDeferredCompletion)(NSArray<UIMenuElement *> *);
        typedef void (^LPDeferredProvider)(LPDeferredCompletion);
        LPDeferredProvider provider = (LPDeferredProvider)raw;
        provider(^(NSArray<UIMenuElement *> *items) { if (completion) completion(items); });
        return YES;
    } @catch (NSException *exception) { return NO; }
}
@end
