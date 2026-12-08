// SPDX-License-Identifier: MIT
// 基于 Luros v1.0.8（93341227）的 PluginNativeSwizzle；版权及许可见同目录 LICENSE。
#import "APPluginNativeHooks.h"
#import "APPluginNativePolicy.h"
#import <objc/runtime.h>

@interface APNativeHookEntry : NSObject
@property(nonatomic, copy) NSString *owner;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, copy) NSString *mode;
@property(nonatomic, copy) BOOL (^filter)(id);
@property(nonatomic, copy) void (^emit)(NSString *, NSArray *);
@end
@implementation APNativeHookEntry
@end
@interface APNativeHookSlot : NSObject
@property(nonatomic) Class targetClass;
@property(nonatomic) SEL selector;
@property(nonatomic) IMP original;
@property(nonatomic) IMP trampoline;
@property(nonatomic) BOOL inheritedMethod;
@property(nonatomic, copy) NSString *signature;
@property(nonatomic, strong) NSLock *lock;
@property(nonatomic, strong, nullable) APNativeHookEntry *entry;
@end
@implementation APNativeHookSlot
@end
static NSMutableDictionary<NSString *, APNativeHookSlot *> *APHookSlots(void) {
    static NSMutableDictionary *slots; static dispatch_once_t once;
    dispatch_once(&once, ^{ slots = [NSMutableDictionary dictionary]; }); return slots;
}
static NSString *APHookKey(Class cls, SEL selector) { return [NSString stringWithFormat:@"%@#%@", NSStringFromClass(cls), NSStringFromSelector(selector)]; }
static IMP APHookOriginal(APNativeHookSlot *slot) {
    if (slot.inheritedMethod) {
        Class superclass = class_getSuperclass(slot.targetClass);
        Method inherited = superclass ? class_getInstanceMethod(superclass, slot.selector) : NULL;
        IMP current = inherited ? method_getImplementation(inherited) : NULL;
        if (current && current != slot.trampoline) return current;
    }
    return slot.original;
}
static APNativeHookEntry *APApplicableEntry(APNativeHookSlot *slot, id target) {
    // UIKit 的非主线程调用保持原状，绝不同步派发或等待 IPC。
    if (!NSThread.isMainThread) return nil;
    [slot.lock lock]; APNativeHookEntry *entry = slot.entry; [slot.lock unlock];
    if (!entry) return nil;
    @try { return entry.filter(target) ? entry : nil; } @catch (__unused NSException *exception) { return nil; }
}
static void APFire(APNativeHookEntry *entry, NSArray *arguments) {
    if (!entry) return;
    @try { entry.emit(entry.identifier, arguments); } @catch (__unused NSException *exception) { }
}
static IMP APTrampoline(APNativeHookSlot *slot) {
    if ([slot.signature isEqual:@"v"]) {
        return imp_implementationWithBlock(^(id target) {
            APNativeHookEntry *entry = APApplicableEntry(slot, target);
            if ([entry.mode isEqual:@"before"]) APFire(entry, @[]);
            if (![entry.mode isEqual:@"replace"]) ((void (*)(id, SEL))APHookOriginal(slot))(target, slot.selector);
            if (entry && ![entry.mode isEqual:@"before"]) APFire(entry, @[]);
        });
    }
    if ([slot.signature isEqual:@"o"]) {
        return imp_implementationWithBlock(^id(id target) {
            APNativeHookEntry *entry = APApplicableEntry(slot, target);
            if ([entry.mode isEqual:@"before"]) APFire(entry, @[]);
            id result = [entry.mode isEqual:@"replace"] ? nil : ((id (*)(id, SEL))APHookOriginal(slot))(target, slot.selector);
            if (entry && ![entry.mode isEqual:@"before"]) APFire(entry, @[]);
            return result;
        });
    }
    return imp_implementationWithBlock(^(id target, id argument) {
        APNativeHookEntry *entry = APApplicableEntry(slot, target);
        NSArray *args = entry ? @[APNativeEventValue(argument)] : @[];
        if ([entry.mode isEqual:@"before"]) APFire(entry, args);
        if (![entry.mode isEqual:@"replace"]) ((void (*)(id, SEL, id))APHookOriginal(slot))(target, slot.selector, argument);
        if (entry && ![entry.mode isEqual:@"before"]) APFire(entry, args);
    });
}
@implementation APPluginNativeHooks {
    NSString *_owner;
    NSMutableDictionary<NSString *, APNativeHookSlot *> *_owned;
}
- (instancetype)initWithOwnerToken:(NSString *)token {
    if ((self = [super init])) { _owner = [token copy]; _owned = [NSMutableDictionary dictionary]; } return self;
}
- (NSUInteger)count { return _owned.count; }
- (BOOL)installID:(NSString *)identifier className:(NSString *)className selector:(NSString *)selectorName mode:(NSString *)mode signature:(NSString *)signature filter:(BOOL (^)(id))filter emit:(void (^)(NSString *, NSArray *))emit error:(NSError **)error {
    if (!NSThread.isMainThread) { if (error) *error = APNativeError(1, @"方法 hook 必须在主线程安装"); return NO; }
    Class cls = NSClassFromString(className); SEL selector = NSSelectorFromString(selectorName);
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method || !APNativeHookAllowed(cls, selectorName, signature) || !APNativeMethodMatches(method, signature)) {
        if (error) *error = APNativeError(1, @"方法不在安全视觉接口表内或真实签名不匹配"); return NO;
    }
    Class parent = class_getSuperclass(cls);
    BOOL inherited = parent && class_getInstanceMethod(parent, selector) == method;
    if (![@[@"before", @"after", @"replace"] containsObject:mode] || !identifier.length || identifier.length > 128) {
        if (error) *error = APNativeError(1, @"方法 hook 模式或标识无效"); return NO;
    }
    if (_owned[identifier] || _owned.count >= 32) { if (error) *error = APNativeError(3, @"方法 hook 标识已存在或超过预算"); return NO; }
    for (APNativeHookSlot *other in APHookSlots().allValues) {
        [other.lock lock]; BOOL active = other.entry != nil; [other.lock unlock];
        if (active && other.selector == selector && ([cls isSubclassOfClass:other.targetClass] || [other.targetClass isSubclassOfClass:cls])) {
            if (error) *error = APNativeError(3, @"同一方法或继承链已有其他实例的 hook"); return NO;
        }
    }
    NSString *key = APHookKey(cls, selector); APNativeHookSlot *slot = APHookSlots()[key];
    BOOL newSlot = slot == nil;
    if (slot) {
        IMP current = method_getImplementation(method);
        if ((current != slot.original && current != slot.trampoline) || ![slot.signature isEqual:signature]) {
            if (error) *error = APNativeError(3, @"方法已被外部替换，不能覆盖其实现"); return NO;
        }
    } else {
        if (APHookSlots().count >= 128) { if (error) *error = APNativeError(2, @"进程方法槽预算已用完"); return NO; }
        slot = [APNativeHookSlot new]; slot.targetClass = cls; slot.selector = selector;
        slot.original = method_getImplementation(method); slot.inheritedMethod = inherited;
        slot.signature = signature; slot.lock = [NSLock new]; slot.trampoline = APTrampoline(slot);
        if (inherited && !class_addMethod(cls, selector, slot.trampoline, method_getTypeEncoding(method))) {
            if (error) *error = APNativeError(3, @"无法在目标子类安装局部继承转发槽"); return NO;
        }
        APHookSlots()[key] = slot;
    }
    APNativeHookEntry *entry = [APNativeHookEntry new]; entry.owner = _owner; entry.identifier = identifier; entry.mode = mode; entry.filter = filter; entry.emit = emit;
    [slot.lock lock]; slot.entry = entry; [slot.lock unlock];
    if (!newSlot || !inherited) method_setImplementation(method, slot.trampoline);
    _owned[identifier] = slot; return YES;
}
- (BOOL)removeID:(NSString *)identifier {
    NSAssert(NSThread.isMainThread, @"方法 hook 必须在主线程回收");
    APNativeHookSlot *slot = _owned[identifier]; if (!slot) return NO;
    [slot.lock lock]; BOOL ours = [slot.entry.owner isEqual:_owner] && [slot.entry.identifier isEqual:identifier];
    if (ours) slot.entry = nil; [slot.lock unlock];
    if (ours) {
        Method method = class_getInstanceMethod(slot.targetClass, slot.selector);
        if (method && method_getImplementation(method) == slot.trampoline && !slot.inheritedMethod) {
            method_setImplementation(method, slot.original);
        }
        // 继承方法保留无处理器的本地转发槽；它动态跟随父类当前 IMP，避免后续 hook 失联。
    }
    [_owned removeObjectForKey:identifier];
    // 槽和有界跳板进程内保留，避免另一线程刚读取 IMP 时 imp_removeBlock 释放其代码。
    // 空槽永远转发原实现；后停的旧实例不能覆盖后来的实例或外部 hook。
    return ours;
}
- (void)restore { for (NSString *identifier in _owned.allKeys) [self removeID:identifier]; }
@end
