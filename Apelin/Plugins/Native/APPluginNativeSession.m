// SPDX-License-Identifier: MIT
// 基于 Luros v1.0.8（93341227）的 PluginNativeExecutor；版权及许可见同目录 LICENSE。
#import "APPluginNativeSession.h"
#import "APPluginNativePolicy.h"
#import "APPluginNativeValues.h"
#import "APPluginNativeHooks.h"
#import <stdatomic.h>
#import <math.h>

NSErrorDomain const APPluginNativeSessionErrorDomain = @"APPluginNativeSession";
@interface APNativeHandle : NSObject
@property(nonatomic, weak) id object;
@property(nonatomic, strong, nullable) id retained;
@end
@implementation APNativeHandle
@end
@interface APNativeEdit : NSObject
@property(nonatomic, weak) id target;
@property(nonatomic, copy) NSString *key;
@property(nonatomic, copy) void (^undo)(id target);
@end
@implementation APNativeEdit
@end
@interface APNativeResource : NSObject
@property(nonatomic, weak, nullable) id target;
@property(nonatomic, weak, nullable) id other;
@property(nonatomic, copy) void (^remove)(void);
@end
@implementation APNativeResource
@end
@interface APNativeEventProxy : NSObject
@property(nonatomic, copy) void (^fire)(id _Nullable sender);
@end
@implementation APNativeEventProxy
- (void)receive:(id)sender { if (_fire) _fire(sender); }
- (void)tick:(CADisplayLink *)link { if (_fire) _fire(link); }
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    (void)keyPath; (void)object; (void)context; if (_fire) _fire(change);
}
@end
static NSString *APString(id input) { return [input isKindOfClass:NSString.class] ? input : nil; }
static BOOL APInteger(id input, NSInteger min, NSInteger max, NSInteger *answer) {
    if (![input isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)input) == CFBooleanGetTypeID()) return NO;
    double value = [input doubleValue];
    if (!isfinite(value) || trunc(value) != value || value < min || value > max) return NO;
    if (answer) *answer = (NSInteger)value; return YES;
}
static BOOL APNumber(id input, double min, double max) { return [input isKindOfClass:NSNumber.class] && isfinite([input doubleValue]) && [input doubleValue] >= min && [input doubleValue] <= max; }
static BOOL APVisualNumbers(id value) {
    if ([value isKindOfClass:NSNumber.class]) return APNumber(value, -1000000, 1000000);
    if ([value isKindOfClass:NSDictionary.class]) { for (id key in value) if (!APVisualNumbers(value[key])) return NO; }
    if ([value isKindOfClass:NSArray.class]) { for (id item in value) if (!APVisualNumbers(item)) return NO; }
    return YES;
}
static id APFail(NSError **error, NSInteger code, NSString *message) { if (error) *error = APNativeError(code, message); return nil; }
static NSString *APViewText(UIView *view) {
    if (APNativeProtectedObject(view)) return nil;
    if ([view isKindOfClass:UILabel.class]) return [(UILabel *)view text];
    if ([view isKindOfClass:UITextField.class]) return [(UITextField *)view text];
    if ([view isKindOfClass:UITextView.class]) return [(UITextView *)view text];
    if ([view isKindOfClass:UIButton.class]) return [(UIButton *)view titleForState:UIControlStateNormal];
    return nil;
}
static NSString *APState(UIGestureRecognizerState state) {
    switch (state) {
        case UIGestureRecognizerStateBegan: return @"began";
        case UIGestureRecognizerStateChanged: return @"changed";
        case UIGestureRecognizerStateEnded: return @"ended";
        case UIGestureRecognizerStateCancelled: return @"cancelled";
        case UIGestureRecognizerStateFailed: return @"failed";
        default: return @"possible";
    }
}

@implementation APPluginNativeSession {
    APPluginNativeRoots _roots;
    APPluginNativeAuthorization _authorization;
    NSString *_owner;
    atomic_bool _revokedFlag;
    BOOL _restoring;
    NSMutableDictionary<NSNumber *, APNativeHandle *> *_handles;
    NSMapTable<id, NSNumber *> *_reverse;
    NSMutableArray<APNativeEdit *> *_edits;
    NSMutableDictionary<NSString *, APNativeResource *> *_subscriptions;
    NSMutableDictionary<NSString *, APNativeResource *> *_animations;
    NSMutableArray<APNativeResource *> *_constraints;
    APPluginNativeHooks *_hooks;
    NSLock *_eventLock;
    NSMutableArray<NSDictionary *> *_events;
    NSUInteger _eventBytes;
    CFTimeInterval _eventStart;
    NSUInteger _eventCount;
}
- (instancetype)initWithPluginIdentifier:(NSString *)pluginIdentifier reviewDigest:(NSString *)reviewDigest instanceID:(NSString *)instanceID roots:(APPluginNativeRoots)roots authorization:(APPluginNativeAuthorization)authorization {
    if ((self = [super init])) {
        _pluginIdentifier = [pluginIdentifier copy]; _reviewDigest = [reviewDigest copy]; _instanceID = [instanceID copy];
        _roots = [roots copy]; _authorization = [authorization copy]; _owner = NSUUID.UUID.UUIDString;
        atomic_init(&_revokedFlag, false);
        _handles = [NSMutableDictionary dictionary];
        _reverse = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality valueOptions:NSPointerFunctionsStrongMemory];
        _edits = [NSMutableArray array]; _subscriptions = [NSMutableDictionary dictionary]; _animations = [NSMutableDictionary dictionary]; _constraints = [NSMutableArray array];
        _hooks = [[APPluginNativeHooks alloc] initWithOwnerToken:_owner]; _eventLock = [NSLock new]; _events = [NSMutableArray array];
        if (!_pluginIdentifier.length || !_reviewDigest.length || !_instanceID.length || !roots || !authorization) atomic_store(&_revokedFlag, true);
    } return self;
}
- (BOOL)isRevoked { return atomic_load_explicit(&_revokedFlag, memory_order_acquire); }
- (BOOL)authorized {
    if (self.revoked || _restoring || !NSThread.isMainThread) return NO;
    BOOL granted = NO;
    @try { granted = _authorization && _authorization(); } @catch (__unused NSException *exception) { }
    if (!granted) [self revoke];
    return granted && !self.revoked;
}
- (NSArray<UIView *> *)rootViews {
    NSArray *input = _roots ? _roots() : @[];
    if (![input isKindOfClass:NSArray.class] || input.count > 64) return @[];
    NSMutableArray *views = [NSMutableArray array];
    for (id view in input) if ([view isKindOfClass:UIView.class] && !APNativeProtectedObject(view)) [views addObject:view];
    return views;
}
- (BOOL)canAddress:(id)object {
    if (!object || APNativeProtectedObject(object)) return NO;
    CALayer *layer = [object isKindOfClass:UIView.class] ? [(UIView *)object layer] : ([object isKindOfClass:CALayer.class] ? object : nil);
    if (!layer) return NO;
    BOOL own = NO; NSUInteger depth = 0;
    for (CALayer *cursor = layer; cursor && depth++ < 256; cursor = cursor.superlayer) {
        NSString *owner = APNativeObjectOwner(cursor);
        if (!owner && [cursor.delegate isKindOfClass:UIView.class]) owner = APNativeObjectOwner(cursor.delegate);
        if (owner && ![owner isEqual:_owner]) return NO;
        if ([owner isEqual:_owner]) own = YES;
    }
    if (depth >= 256) return NO;
    NSString *direct = APNativeObjectOwner(object);
    if (direct && ![direct isEqual:_owner]) return NO;
    if (own || [direct isEqual:_owner]) return YES;
    for (UIView *root in [self rootViews]) {
        NSUInteger distance = 0;
        for (CALayer *cursor = layer; cursor && distance++ < 256; cursor = cursor.superlayer) if (cursor == root.layer) return YES;
    }
    return NO;
}
- (BOOL)isCreated:(id)object { return [APNativeObjectOwner(object) isEqual:_owner]; }
- (BOOL)canMutate:(id)object {
    if (![self canAddress:object]) return NO;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:object]; NSUInteger visited = 0;
    NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality | NSPointerFunctionsStrongMemory];
    while (stack.count) {
        id node = stack.lastObject; [stack removeLastObject];
        if ([seen containsObject:node]) continue; [seen addObject:node];
        if (++visited > 2048 || APNativeProtectedObject(node)) return NO;
        NSString *owner = APNativeObjectOwner(node); if (owner && ![owner isEqual:_owner]) return NO;
        if ([node isKindOfClass:UIView.class]) { [stack addObjectsFromArray:[node subviews]]; [stack addObject:[node layer]]; }
        else if ([node isKindOfClass:CALayer.class]) [stack addObjectsFromArray:[node sublayers] ?: @[]];
    }
    return YES;
}
- (nullable NSNumber *)registerObject:(id)object created:(BOOL)created error:(NSError **)error {
    for (NSNumber *identifier in _handles.allKeys) if (!_handles[identifier].object) [self forget:identifier];
    NSNumber *existing = [_reverse objectForKey:object]; if (existing && _handles[existing]) return existing;
    NSUInteger strongCount = 0;
    for (APNativeHandle *handle in _handles.allValues) if (handle.retained) strongCount++;
    if (_handles.count >= 1024 || (created && strongCount >= 256)) return APFail(error, 2, @"原生对象或句柄预算已用完");
    static int64_t nextHandle = 1;
    if (nextHandle >= 9007199254740991LL) return APFail(error, 2, @"原生句柄空间已用完");
    NSNumber *identifier = @(nextHandle++); APNativeHandle *entry = [APNativeHandle new]; entry.object = object;
    if (created) { entry.retained = object; APNativeOwnObject(object, _owner); }
    _handles[identifier] = entry; [_reverse setObject:identifier forKey:object]; return identifier;
}
- (id)resolve:(id)input error:(NSError **)error {
    NSInteger handle = 0;
    if (!APInteger(input, 1, 9007199254740991LL, &handle)) return APFail(error, 1, @"句柄必须是本实例中的正整数");
    id object = _handles[@(handle)].object;
    if (![self canAddress:object]) return APFail(error, 1, @"句柄已失效、超出授权子树或属于另一个实例");
    return object;
}
- (void)forget:(NSNumber *)handle {
    APNativeHandle *entry = _handles[handle]; id object = entry.object;
    if (object && [[_reverse objectForKey:object] isEqual:handle]) [_reverse removeObjectForKey:object];
    [_handles removeObjectForKey:handle];
}
- (void)enqueue:(NSString *)identifier payload:(id)payload {
    if (![self authorized] || !identifier.length || !APNativeJSON(payload, 65536)) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingFragmentsAllowed error:NULL];
    [_eventLock lock];
    if (!self.revoked) {
        CFTimeInterval now = CACurrentMediaTime();
        if (now - _eventStart >= 1.0) { _eventStart = now; _eventCount = 0; }
        if (_eventCount < 120 && _events.count < 256 && _eventBytes + data.length <= 524288) {
            [_events addObject:@{@"id":identifier, @"payload":payload}]; _eventCount++; _eventBytes += data.length;
        }
    }
    [_eventLock unlock];
}
- (NSArray<NSDictionary *> *)drainEvents {
    if (NSThread.isMainThread && ![self authorized]) return @[];
    [_eventLock lock]; NSArray *result = self.revoked ? @[] : [_events copy]; [_events removeAllObjects]; _eventBytes = 0; [_eventLock unlock]; return result;
}
- (void)dropEvents:(NSString *)identifier {
    if (!identifier) return;
    [_eventLock lock];
    NSIndexSet *indices = [_events indexesOfObjectsPassingTest:^BOOL(NSDictionary *event, NSUInteger index, BOOL *stop) { (void)index; (void)stop; return [event[@"id"] isEqual:identifier]; }];
    [_events removeObjectsAtIndexes:indices]; _eventBytes = 0;
    for (NSDictionary *event in _events) _eventBytes += [NSJSONSerialization dataWithJSONObject:event[@"payload"] options:NSJSONWritingFragmentsAllowed error:NULL].length;
    [_eventLock unlock];
}
- (void)revoke {
    atomic_store_explicit(&_revokedFlag, true, memory_order_release);
    [_eventLock lock]; [_events removeAllObjects]; _eventBytes = 0; [_eventLock unlock];
    if (NSThread.isMainThread) [self restore]; else dispatch_async(dispatch_get_main_queue(), ^{ [self restore]; });
}
- (void)restore {
    if (!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(), ^{ [self restore]; }); return; }
    if (_restoring) return; _restoring = YES;
    [_eventLock lock]; [_events removeAllObjects]; _eventBytes = 0; [_eventLock unlock];
    [_hooks restore];
    for (APNativeResource *resource in _subscriptions.allValues) { @try { resource.remove(); } @catch (__unused NSException *exception) { } }
    [_subscriptions removeAllObjects];
    for (APNativeResource *resource in _animations.allValues) { @try { resource.remove(); } @catch (__unused NSException *exception) { } }
    [_animations removeAllObjects];
    for (APNativeResource *resource in _constraints.reverseObjectEnumerator) { @try { resource.remove(); } @catch (__unused NSException *exception) { } }
    [_constraints removeAllObjects];
    for (APNativeEdit *edit in _edits.reverseObjectEnumerator) {
        id target = edit.target;
        if (target) { @try { edit.undo(target); } @catch (__unused NSException *exception) { } }
    }
    [_edits removeAllObjects];
    for (APNativeHandle *entry in _handles.allValues) {
        id object = entry.object;
        if (![self isCreated:object]) continue;
        @try {
            if ([object isKindOfClass:UIView.class]) {
                UIView *view = object; if ([view.superview isKindOfClass:UIStackView.class]) [(UIStackView *)view.superview removeArrangedSubview:view];
                [view removeFromSuperview];
            } else if ([object isKindOfClass:CALayer.class]) [object removeFromSuperlayer];
        } @catch (__unused NSException *exception) { }
        APNativeDisownObject(object, _owner);
    }
    [_handles removeAllObjects]; [_reverse removeAllObjects]; APNativeReleaseClaims(_owner, nil);
    [_eventLock lock]; [_events removeAllObjects]; _eventBytes = 0; [_eventLock unlock]; _restoring = NO;
}
- (void)dealloc {
    // 正常生命周期由协调器先 revoke。兜底只移动清理闭包，绝不在后台线程访问 UIKit。
    atomic_store(&_revokedFlag, true);
    APPluginNativeHooks *hooks = _hooks;
    NSArray *resources = [[_subscriptions.allValues arrayByAddingObjectsFromArray:_animations.allValues] arrayByAddingObjectsFromArray:_constraints];
    NSArray *edits = [_edits copy]; NSArray *handles = _handles.allValues; NSString *owner = _owner;
    void (^cleanup)(void) = ^{
        [hooks restore];
        for (APNativeResource *resource in resources.reverseObjectEnumerator) { @try { resource.remove(); } @catch (__unused NSException *exception) { } }
        for (APNativeEdit *edit in edits.reverseObjectEnumerator) if (edit.target) { @try { edit.undo(edit.target); } @catch (__unused NSException *exception) { } }
        for (APNativeHandle *entry in handles) {
            id object = entry.object;
            if (![APNativeObjectOwner(object) isEqual:owner]) continue;
            if ([object isKindOfClass:UIView.class]) { UIView *view = object; if ([view.superview isKindOfClass:UIStackView.class]) [(UIStackView *)view.superview removeArrangedSubview:view]; [view removeFromSuperview]; }
            else if ([object isKindOfClass:CALayer.class]) [object removeFromSuperlayer];
            APNativeDisownObject(object, owner);
        }
        APNativeReleaseClaims(owner, nil);
    };
    if (NSThread.isMainThread) cleanup(); else dispatch_async(dispatch_get_main_queue(), cleanup);
}
- (id)executeOperation:(NSString *)operation payload:(NSDictionary *)payload error:(NSError **)error {
    if (error) *error = nil;
    if (!NSThread.isMainThread) return APFail(error, 1, @"原生操作只可在主线程执行，不等待 UIKit 或 IPC");
    if (![operation isKindOfClass:NSString.class] || ![payload isKindOfClass:NSDictionary.class] || !APNativeJSON(payload, 262144)) return APFail(error, 1, @"原生操作输入不是有界 JSON");
    if ([operation isEqual:@"restore"]) { [self restore]; return @{@"ok":@YES}; }
    if (([operation isEqual:@"unsubscribe"] || [operation isEqual:@"unhook"]) && !self.revoked) {
        NSString *identifier = APString(payload[@"id"]); BOOL removed = NO;
        if (identifier) {
            if ([operation isEqual:@"unhook"]) removed = [_hooks removeID:identifier];
            else { APNativeResource *resource = _subscriptions[identifier]; if (resource) { [_subscriptions removeObjectForKey:identifier]; resource.remove(); removed = YES; } }
            [self dropEvents:identifier];
        }
        return @{@"ok":@(removed)};
    }
    if (![self authorized]) return APFail(error, 4, @"此插件实例的原生授权已撤销");
    if (!APNativeRateAllow(_pluginIdentifier)) return APFail(error, 2, @"原生操作超过每秒 60 次预算");
    @try {
        id result;
        if ([operation isEqual:@"query"] || [operation isEqual:@"tree"]) result = [self query:payload tree:[operation isEqual:@"tree"] error:error];
        else if ([operation isEqual:@"layerTree"]) result = [self layerTree:payload error:error];
        else if ([operation isEqual:@"create"]) result = [self create:payload error:error];
        else if ([operation isEqual:@"set"]) result = [self set:payload error:error];
        else if ([operation isEqual:@"add"]) result = [self add:payload error:error];
        else if ([operation isEqual:@"remove"] || [operation isEqual:@"release"]) result = [self remove:payload release:[operation isEqual:@"release"] error:error];
        else if ([operation isEqual:@"constrain"]) result = [self constrain:payload error:error];
        else if ([operation isEqual:@"animate"]) result = [self animate:payload error:error];
        else if ([operation isEqual:@"subscribe"]) result = [self subscribe:payload error:error];
        else if ([operation isEqual:@"invoke"]) result = [self invoke:payload error:error];
        else if ([operation isEqual:@"hook"]) result = [self hook:payload error:error];
        else return APFail(error, 1, @"未知的原生操作");
        if (result && !APNativeJSON(result, 1048576)) return APFail(error, 2, @"原生操作响应超过 JSON 节点、深度或字节预算");
        return result;
    } @catch (__unused NSException *exception) {
        return APFail(error, 1, @"UIKit 拒绝了本次有界原生操作");
    }
}

// 查询只使用传入根子树；没有任意谓词、对象 KVC 或窗口回退。
- (NSMutableDictionary *)descriptor:(UIView *)view handle:(NSNumber *)handle {
    NSMutableDictionary *result = [@{@"class":NSStringFromClass(view.class), @"frame":APPluginNativeEncode([NSValue valueWithCGRect:view.frame]), @"bounds":APPluginNativeEncode([NSValue valueWithCGRect:view.bounds]), @"center":APPluginNativeEncode([NSValue valueWithCGPoint:view.center]), @"transform":APPluginNativeEncode([NSValue valueWithCGAffineTransform:view.transform]), @"alpha":@(view.alpha), @"hidden":@(view.hidden), @"interactive":@(view.userInteractionEnabled)} mutableCopy];
    if (handle) result[@"handle"] = handle;
    if (view.accessibilityIdentifier) result[@"identifier"] = APNativeEventValue(view.accessibilityIdentifier);
    NSString *text = APViewText(view); if (text) result[@"text"] = APNativeEventValue(text);
    return result;
}
- (NSArray<UIView *> *)selectedRoots:(NSDictionary *)payload error:(NSError **)error {
    if (!payload[@"handle"] || payload[@"handle"] == NSNull.null) return [self rootViews];
    id target = [self resolve:payload[@"handle"] error:error];
    if (![target isKindOfClass:UIView.class]) return APFail(error, 1, @"视图树根必须是视图句柄");
    return @[target];
}
- (BOOL)matches:(UIView *)view match:(NSDictionary *)match regex:(NSRegularExpression *)regex {
    NSString *name = NSStringFromClass(view.class); NSString *className = APString(match[@"className"]);
    if (className && ![name isEqual:className] && ([className containsString:@"."] || ![[name componentsSeparatedByString:@"."].lastObject isEqual:className])) return NO;
    if (match[@"classSuffix"] && ![name hasSuffix:match[@"classSuffix"]]) return NO;
    if (match[@"classContains"] && ![name containsString:match[@"classContains"]]) return NO;
    if (match[@"identifier"] && ![view.accessibilityIdentifier isEqual:match[@"identifier"]]) return NO;
    NSString *text = APViewText(view);
    if (match[@"text"] && ![text isEqual:match[@"text"]]) return NO;
    if (regex && (!text || text.length > 4096 || ![regex firstMatchInString:text options:0 range:NSMakeRange(0, text.length)])) return NO;
    return YES;
}
- (id)viewNode:(UIView *)view depth:(NSUInteger)depth max:(NSUInteger)max layers:(BOOL)layers visited:(NSUInteger *)visited error:(NSError **)error {
    if (![self canAddress:view]) return nil;
    if (++*visited > 1000) return APFail(error, 2, @"视图树节点超过 1000 个预算");
    NSNumber *handle = [self registerObject:view created:NO error:error]; if (!handle) return nil;
    NSMutableDictionary *node = [self descriptor:view handle:handle];
    if (layers) node[@"layer"] = APPluginNativeDescribeLayer(view.layer);
    if (depth < max) {
        NSMutableArray *children = [NSMutableArray array];
        for (UIView *child in view.subviews) {
            if (![self canAddress:child]) continue;
            id description = [self viewNode:child depth:depth + 1 max:max layers:layers visited:visited error:error]; if (!description) return nil;
            [children addObject:description];
        }
        if (children.count) node[@"children"] = children;
    } return node;
}
- (id)query:(NSDictionary *)payload tree:(BOOL)tree error:(NSError **)error {
    NSInteger limit = 200, depth = 64;
    if (payload[@"limit"] && !APInteger(payload[@"limit"], 0, 1000, &limit)) return APFail(error, 1, @"查询上限须在 0 至 1000 之间");
    if (payload[@"depth"] && !APInteger(payload[@"depth"], 0, 64, &depth)) return APFail(error, 1, @"树深度须在 0 至 64 之间");
    NSDictionary *match = payload[@"match"] ?: @{};
    if (![match isKindOfClass:NSDictionary.class]) return APFail(error, 1, @"查询条件须为对象");
    for (NSString *key in match) if (![@[@"className", @"classSuffix", @"classContains", @"identifier", @"text", @"regex"] containsObject:key] || !APString(match[key])) return APFail(error, 1, @"查询仅接受封闭匹配字段，不允许 predicate");
    NSRegularExpression *regex;
    if (match[@"regex"]) {
        NSString *pattern = match[@"regex"];
        // 拒绝分组、分支、回引和重复量词，避免主线程上出现指数级回溯。
        if (pattern.length > 128 || [pattern rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"()|{}\\"]].location != NSNotFound) return APFail(error, 1, @"正则只允许有界无分组、分支和回引的匹配");
        NSUInteger repeats = 0; for (NSUInteger i = 0; i < pattern.length; i++) if ([ @"*+?" rangeOfString:[pattern substringWithRange:NSMakeRange(i, 1)]].location != NSNotFound) repeats++;
        if (repeats > 1) return APFail(error, 1, @"正则最多包含一个重复量词");
        regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:error]; if (!regex) return nil;
    }
    NSArray *roots = [self selectedRoots:payload error:error]; if (!roots) return nil;
    NSMutableArray *result = [NSMutableArray array]; NSUInteger visited = 0;
    if (tree) {
        for (UIView *root in roots) { id node = [self viewNode:root depth:0 max:(NSUInteger)depth layers:[payload[@"layers"] boolValue] visited:&visited error:error]; if (!node) return nil; [result addObject:node]; }
        return @{@"windows":result};
    }
    NSMutableArray *stack = [roots mutableCopy];
    while (stack.count && result.count < (NSUInteger)limit) {
        UIView *view = stack.lastObject; [stack removeLastObject];
        if (++visited > 1000) return APFail(error, 2, @"查询遍历超过 1000 个节点预算");
        if (![self canAddress:view]) continue;
        if ([self matches:view match:match regex:regex]) { NSNumber *handle = [self registerObject:view created:NO error:error]; if (!handle) return nil; [result addObject:[self descriptor:view handle:handle]]; }
        [stack addObjectsFromArray:view.subviews];
    } return @{@"views":result};
}
- (id)layerNode:(CALayer *)layer handle:(NSNumber *)handle depth:(NSUInteger)depth max:(NSUInteger)max visited:(NSUInteger *)visited error:(NSError **)error {
    if (![self canAddress:layer]) return nil;
    if (++*visited > 1000) return APFail(error, 2, @"图层树节点超过 1000 个预算");
    NSMutableDictionary *node = [APPluginNativeDescribeLayer(layer) mutableCopy];
    NSNumber *identifier = handle ?: [self registerObject:layer created:NO error:error]; if (!identifier) return nil; node[@"handle"] = identifier;
    if (depth < max) {
        NSMutableArray *children = [NSMutableArray array];
        for (CALayer *child in layer.sublayers) {
            if (![self canAddress:child]) continue;
            id description = [self layerNode:child handle:nil depth:depth + 1 max:max visited:visited error:error]; if (!description) return nil; [children addObject:description];
        }
        if (children.count) node[@"children"] = children;
    } return node;
}
- (id)layerTree:(NSDictionary *)payload error:(NSError **)error {
    NSInteger depth = 8;
    if (payload[@"depth"] && !APInteger(payload[@"depth"], 0, 64, &depth)) return APFail(error, 1, @"图层树深度须在 0 至 64 之间");
    NSUInteger visited = 0;
    if (!payload[@"handle"] || payload[@"handle"] == NSNull.null) {
        NSMutableArray *array = [NSMutableArray array];
        for (UIView *root in [self rootViews]) { id node = [self layerNode:root.layer handle:nil depth:0 max:depth visited:&visited error:error]; if (!node) return nil; [array addObject:node]; }
        return @{@"layers":array};
    }
    id object = [self resolve:payload[@"handle"] error:error]; if (!object) return nil;
    CALayer *layer = [object isKindOfClass:UIView.class] ? [object layer] : object;
    id node = [self layerNode:layer handle:payload[@"handle"] depth:0 max:depth visited:&visited error:error];
    return node ? @{@"layer":node} : nil;
}

// 只构造 UIKit 视觉对象和图层，不开放任意 NSObject 构造器。
- (id)create:(NSDictionary *)payload error:(NSError **)error {
    NSString *className = APString(payload[@"class"]);
    NSArray *classes = @[@"UIView", @"UILabel", @"UIButton", @"UIStackView", @"UIControl", @"UISlider", @"UISwitch", @"UIStepper", @"UIPageControl", @"UISegmentedControl", @"UIImageView", @"UITextField", @"UITextView", @"UIScrollView", @"UIProgressView", @"CALayer", @"CAShapeLayer", @"CAGradientLayer", @"CATextLayer", @"CAEmitterLayer"];
    if (![classes containsObject:className ?: @""]) return APFail(error, 1, @"只能构造白名单中的 UIKit 视图或图层");
    Class cls = NSClassFromString(className); id object = [[cls alloc] init];
    if ([object isKindOfClass:UIView.class]) [(UIView *)object setUserInteractionEnabled:payload[@"interactive"] ? [payload[@"interactive"] boolValue] : YES];
    NSNumber *handle = [self registerObject:object created:YES error:error]; return handle ? @{@"handle":handle} : nil;
}
- (BOOL)snapshot:(id)target key:(NSString *)key error:(NSError **)error {
    if (!APNativePropertyAllowed(target, key)) { APFail(error, 1, @"属性不在封闭视觉类型表内"); return NO; }
    if (!APNativePropertyAvailable(target, key, _owner)) { APFail(error, 3, @"此属性或其别名被另一插件实例占用"); return NO; }
    for (APNativeEdit *edit in _edits) if (edit.target == target && [edit.key isEqual:key]) return YES;
    if (_edits.count >= 1024) { APFail(error, 2, @"属性修改预算已用完"); return NO; }
    if (!APNativeClaimProperty(target, key, _owner, error)) return NO;
    void (^undo)(id);
    BOOL wasRestoring = _restoring; _restoring = YES;
    @try {
        if ([target isKindOfClass:CALayer.class]) {
            APPluginNativeLayerUndo original = APPluginNativeSnapshotLayerValue(target, key);
            if (original) undo = ^(id object) { original(object); };
        }
        if (!undo) {
            NSError *problem; id original = APNativeReadProperty(target, key, &problem);
            if (problem) { if (error) *error = problem; return NO; }
            undo = ^(id object) { APNativeWriteProperty(object, key, original, NULL); };
        }
    } @finally { _restoring = wasRestoring; }
    APNativeEdit *edit = [APNativeEdit new]; edit.target = target; edit.key = key; edit.undo = undo; [_edits addObject:edit]; return YES;
}
- (id)set:(NSDictionary *)payload error:(NSError **)error {
    id target = [self resolve:payload[@"handle"] error:error]; if (!target) return nil;
    NSString *key = APString(payload[@"key"]);
    if ([key hasPrefix:@"layer."] && [target isKindOfClass:UIView.class]) { target = [(UIView *)target layer]; key = [key substringFromIndex:6]; }
    NSString *expected = key ? APNativePropertyHint(target, key) : nil;
    if (!expected) return APFail(error, 1, @"只能设置封闭视觉类型表中的单个属性");
    NSString *hint = APString(payload[@"hint"]) ?: expected;
    BOOL aliases = ([expected isEqual:@"transform3d"] && [hint isEqual:@"transform"]) || ([expected isEqual:@"insets"] && [hint isEqual:@"edgeInsets"]);
    if (![hint isEqual:expected] && !aliases) return APFail(error, 1, @"类型提示与原生属性不匹配");
    id json = payload[@"value"] ?: NSNull.null;
    if (!APVisualNumbers(json)) return APFail(error, 2, @"视觉坐标、矩阵或路径分量超过幅度预算");
    if ([@[@"contentsScale", @"rasterizationScale"] containsObject:key] && !APNumber(json, 0.1, 8)) return APFail(error, 2, @"图层像素缩放须在 0.1 至 8 之间");
    if (([expected isEqual:@"number"] || [expected isEqual:@"integer"] || [expected isEqual:@"bool"]) && !APNumber(json, -1000000, 1000000)) return APFail(error, 1, @"数值属性须为有界有限数字");
    if ([expected isEqual:@"integer"] && trunc([json doubleValue]) != [json doubleValue]) return APFail(error, 1, @"枚举与计数属性须为整数");
    if ([expected isEqual:@"numbers"]) {
        if (![json isKindOfClass:NSArray.class] || [json count] > 256) return APFail(error, 1, @"数值数组过长或类型错误");
        for (id number in json) if (!APNumber(number, -1000000, 1000000)) return APFail(error, 1, @"数组须只含有限数字");
    }
    if (json == NSNull.null && ![@[@"color", @"font", @"string", @"path", @"numbers"] containsObject:expected]) return APFail(error, 1, @"此原生值类型不允许空值");
    // 先解码确认输入，再登记原值；CG 图层字段由现有真实 typed 层赋值。
    NSError *problem; id decoded;
    if (!([key isEqual:@"colors"] && [target isKindOfClass:CAGradientLayer.class])) decoded = APPluginNativeDecode(json, hint, &problem);
    if (problem) { if (error) *error = problem; return nil; }
    if (![self authorized] || ![self canMutate:target]) return APFail(error, 4, @"本次修改前授权或目标子树已失效或受保护");
    if (![self snapshot:target key:key error:error]) return nil;
    if ([target isKindOfClass:CALayer.class]) {
        NSDictionary *applied = APPluginNativeApplyLayerValue(target, key, json, hint, &problem);
        if (problem) { if (error) *error = problem; return nil; }
        if (applied) return applied;
    }
    if (!APNativeWriteProperty(target, key, decoded, error)) return nil;
    return @{@"ok":@YES, @"applied":@"typed", @"value":APNativeEventValue(APNativeReadProperty(target, key, NULL))};
}
- (id)add:(NSDictionary *)payload error:(NSError **)error {
    id parent = [self resolve:payload[@"handle"] error:error]; if (!parent) return nil;
    id child = [self resolve:payload[@"child"] error:error]; if (!child) return nil;
    if (![self canMutate:parent] || ![self canMutate:child]) return APFail(error, 4, @"不能向受保护或其他实例的子树注入对象");
    if (![self isCreated:child]) return APFail(error, 4, @"只能移动本实例创建的视图和图层");
    CALayer *parentLayer = [parent isKindOfClass:UIView.class] ? [parent layer] : parent;
    CALayer *childLayer = [child isKindOfClass:UIView.class] ? [child layer] : child;
    for (CALayer *cursor = parentLayer; cursor; cursor = cursor.superlayer) if (cursor == childLayer) return APFail(error, 1, @"不能构造父子循环");
    NSInteger index = -1;
    id requestedIndex = payload[@"index"];
    if (requestedIndex && requestedIndex != NSNull.null && !APInteger(requestedIndex, 0, 1000, &index)) return APFail(error, 1, @"子节点下标无效");
    NSUInteger count;
    if ([parent isKindOfClass:UIView.class] && [child isKindOfClass:UIView.class]) {
        UIView *view = parent; UIView *subview = child;
        if ([view isKindOfClass:UIStackView.class]) {
            UIStackView *stack = parent; if (index > (NSInteger)stack.arrangedSubviews.count) return APFail(error, 1, @"排列下标超出范围");
            if ([subview.superview isKindOfClass:UIStackView.class]) [(UIStackView *)subview.superview removeArrangedSubview:subview];
            if (index < 0) [stack addArrangedSubview:subview]; else [stack insertArrangedSubview:subview atIndex:index]; count = stack.arrangedSubviews.count;
        } else {
            if (index > (NSInteger)view.subviews.count) return APFail(error, 1, @"视图下标超出范围");
            if ([subview.superview isKindOfClass:UIStackView.class]) [(UIStackView *)subview.superview removeArrangedSubview:subview];
            if (index < 0) [view addSubview:subview]; else [view insertSubview:subview atIndex:index]; count = view.subviews.count;
        }
    } else if ([child isKindOfClass:CALayer.class]) {
        if (index > (NSInteger)parentLayer.sublayers.count) return APFail(error, 1, @"图层下标超出范围");
        if (index < 0) [parentLayer addSublayer:child]; else [parentLayer insertSublayer:child atIndex:(unsigned)index]; count = parentLayer.sublayers.count;
    } else return APFail(error, 1, @"不支持此父子类型组合");
    return @{@"ok":@YES, @"children":@(count), @"parentClass":NSStringFromClass([parent class])};
}
- (NSHashTable *)subtree:(id)root {
    NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        if (seen.count >= 4096) return nil;
        id object = stack.lastObject; [stack removeLastObject]; if ([seen containsObject:object]) continue; [seen addObject:object];
        if ([object isKindOfClass:UIView.class]) { [stack addObjectsFromArray:[object subviews]]; [stack addObject:[object layer]]; }
        else if ([object isKindOfClass:CALayer.class]) [stack addObjectsFromArray:[object sublayers] ?: @[]];
    }
    return seen;
}
- (NSUInteger)releaseTree:(id)root error:(NSError **)error {
    NSHashTable *objects = [self subtree:root];
    if (!objects) { APFail(error, 2, @"子树释放超过 4096 个原生节点预算，未执行部分回收"); return NSNotFound; }
    NSUInteger freed = 0;
    for (NSString *identifier in _subscriptions.allKeys) { APNativeResource *sub = _subscriptions[identifier]; if (sub.target && [objects containsObject:sub.target]) { [_subscriptions removeObjectForKey:identifier]; [self dropEvents:identifier]; sub.remove(); } }
    for (NSString *identifier in _animations.allKeys) { APNativeResource *animation = _animations[identifier]; if ([objects containsObject:animation.target]) { [_animations removeObjectForKey:identifier]; animation.remove(); } }
    for (APNativeResource *resource in _constraints.copy) if ([objects containsObject:resource.target] || [objects containsObject:resource.other]) { resource.remove(); [_constraints removeObject:resource]; }
    for (APNativeEdit *edit in _edits.reverseObjectEnumerator.allObjects) if ([objects containsObject:edit.target]) { if (edit.target) edit.undo(edit.target); [_edits removeObject:edit]; }
    for (NSNumber *handle in _handles.allKeys) { APNativeHandle *entry = _handles[handle]; if ([objects containsObject:entry.object]) { if (entry.retained) freed++; APNativeDisownObject(entry.object, _owner); [self forget:handle]; } }
    APNativeReleaseClaims(_owner, objects);
    if ([root isKindOfClass:UIView.class]) { UIView *view = root; if ([view.superview isKindOfClass:UIStackView.class]) [(UIStackView *)view.superview removeArrangedSubview:view]; [view removeFromSuperview]; }
    else [root removeFromSuperlayer]; return freed;
}
- (id)remove:(NSDictionary *)payload release:(BOOL)release error:(NSError **)error {
    id object = [self resolve:payload[@"handle"] error:error]; if (!object) return nil;
    BOOL created = [self isCreated:object];
    if (release || [payload[@"release"] boolValue]) {
        if (created) { NSUInteger freed = [self releaseTree:object error:error]; return freed == NSNotFound ? nil : @{@"ok":@YES, @"released":@(freed)}; }
        for (NSString *identifier in _subscriptions.allKeys) { APNativeResource *sub = _subscriptions[identifier]; if (sub.target == object) { [_subscriptions removeObjectForKey:identifier]; [self dropEvents:identifier]; sub.remove(); } }
        [self forget:payload[@"handle"]]; return @{@"ok":@YES};
    }
    if (!created) return APFail(error, 4, @"不能删除主应用或其他实例的视图和图层");
    if ([object isKindOfClass:UIView.class]) { UIView *view = object; if ([view.superview isKindOfClass:UIStackView.class]) [(UIStackView *)view.superview removeArrangedSubview:view]; [view removeFromSuperview]; }
    else [object removeFromSuperlayer]; return @{@"ok":@YES};
}

// 约束只接受固定锚点，双方必须仍在授权子树且有共同祖先。
- (id)constrain:(NSDictionary *)payload error:(NSError **)error {
    id input = [self resolve:payload[@"handle"] error:error]; if (!input) return nil;
    if (![input isKindOfClass:UIView.class]) return APFail(error, 1, @"约束目标必须是视图");
    UIView *view = input; UIView *other = view.superview ?: view;
    if (payload[@"toHandle"] && payload[@"toHandle"] != NSNull.null) {
        id target = [self resolve:payload[@"toHandle"] error:error]; if (!target) return nil;
        if (![target isKindOfClass:UIView.class]) return APFail(error, 1, @"约束参照目标必须是视图"); other = target;
    }
    if (![self canMutate:view] || ![self canMutate:other]) return APFail(error, 4, @"约束目标超出授权子树或包含受保护后代");
    NSDictionary *attributes = @{@"top":@(NSLayoutAttributeTop), @"bottom":@(NSLayoutAttributeBottom), @"centerY":@(NSLayoutAttributeCenterY), @"leading":@(NSLayoutAttributeLeading), @"trailing":@(NSLayoutAttributeTrailing), @"left":@(NSLayoutAttributeLeft), @"right":@(NSLayoutAttributeRight), @"centerX":@(NSLayoutAttributeCenterX), @"width":@(NSLayoutAttributeWidth), @"height":@(NSLayoutAttributeHeight)};
    NSString *anchor = APString(payload[@"anchor"]); NSString *toAnchor = APString(payload[@"toAnchor"]) ?: anchor;
    NSNumber *lhs = attributes[anchor ?: @""]; NSNumber *rhs = attributes[toAnchor ?: @""];
    NSArray *yAxis = @[@"top", @"bottom", @"centerY"]; NSArray *dimension = @[@"width", @"height"];
    if (!lhs || !rhs || [yAxis containsObject:anchor] != [yAxis containsObject:toAnchor] || [dimension containsObject:anchor] != [dimension containsObject:toAnchor]) return APFail(error, 1, @"未知锚点或锚点维度不匹配");
    BOOL common = NO; for (UIView *node = view; node; node = node.superview) if (other == node || [other isDescendantOfView:node]) { common = YES; break; }
    if (!common) return APFail(error, 1, @"约束双方没有共同祖先");
    id constant = payload[@"constant"] ?: @0; id priority = payload[@"priority"] ?: @1000;
    if (!APNumber(constant, -1000000, 1000000) || !APNumber(priority, 1, 1000)) return APFail(error, 1, @"约束常量或优先级超出范围");
    if (_constraints.count >= 256) return APFail(error, 2, @"约束预算已用完");
    if (![self snapshot:view key:@"translatesAutoresizingMaskIntoConstraints" error:error] || !APNativeClaimProperty(view, @"frame", _owner, error)) return nil;
    NSLayoutConstraint *constraint = [NSLayoutConstraint constraintWithItem:view attribute:lhs.integerValue relatedBy:NSLayoutRelationEqual toItem:other attribute:rhs.integerValue multiplier:1 constant:[constant doubleValue]];
    constraint.priority = [priority floatValue]; constraint.active = payload[@"active"] ? [payload[@"active"] boolValue] : YES;
    view.translatesAutoresizingMaskIntoConstraints = NO;
    APNativeResource *resource = [APNativeResource new]; resource.target = view; resource.other = other;
    resource.remove = ^{ constraint.active = NO; }; [_constraints addObject:resource]; return @{@"ok":@YES};
}
- (id)animationValue:(id)json key:(NSString *)key hint:(NSString *)hint error:(NSError **)error {
    if (json == NSNull.null) return nil;
    if (!APVisualNumbers(json)) return APFail(error, 2, @"动画值超过有限幅度预算");
    if ([key isEqual:@"colors"]) {
        if (![json isKindOfClass:NSArray.class] || [json count] > 64) return APFail(error, 1, @"渐变动画须为有界颜色数组");
        NSMutableArray *colors = [NSMutableArray array];
        for (id item in json) { UIColor *color = APPluginNativeDecode(item, @"color", error); if (!color) return nil; [colors addObject:(__bridge id)color.CGColor]; }
        return colors;
    }
    id value = APPluginNativeDecode(json, hint, error);
    if ([value isKindOfClass:UIColor.class]) return (__bridge id)[(UIColor *)value CGColor];
    if (([hint isEqual:@"number"] || [hint isEqual:@"integer"]) && !APNumber(value, -1000000, 1000000)) return APFail(error, 1, @"动画值须为有界有限数字");
    return value;
}
- (id)animate:(NSDictionary *)payload error:(NSError **)error {
    id object = [self resolve:payload[@"handle"] error:error]; if (!object) return nil;
    CALayer *layer = [object isKindOfClass:UIView.class] ? [object layer] : object;
    if (![self canMutate:object]) return APFail(error, 4, @"动画目标包含受保护或其他实例的子树");
    NSString *keyPath = APString(payload[@"keyPath"]) ?: @"opacity";
    NSString *base = [keyPath componentsSeparatedByString:@"."].firstObject;
    NSArray *derived = @[@"transform.rotation", @"transform.rotation.z", @"transform.rotation.x", @"transform.rotation.y", @"transform.scale", @"transform.scale.x", @"transform.scale.y", @"transform.translation.x", @"transform.translation.y", @"position.x", @"position.y", @"bounds.size.width", @"bounds.size.height"];
    if (![keyPath isEqual:base] && ![derived containsObject:keyPath]) return APFail(error, 1, @"动画路径不在封闭视觉类型表内");
    NSString *hint = APNativePropertyHint(layer, base);
    if (!hint || [hint isEqual:@"string"] || [hint isEqual:@"bool"] || [hint isEqual:@"numbers"]) return APFail(error, 1, @"此属性不可用于原生动画");
    if (![keyPath isEqual:base]) hint = @"number";
    NSString *requestedHint = APString(payload[@"hint"]);
    if (requestedHint && ![requestedHint isEqual:hint] && !([hint isEqual:@"transform3d"] && [requestedHint isEqual:@"transform"])) return APFail(error, 1, @"动画类型提示与真实属性不匹配");
    id duration = payload[@"duration"] ?: @0.3; id begin = payload[@"begin"] ?: @0; id repeat = payload[@"repeat"] ?: @0;
    if (!APNumber(duration, 0, 600) || !APNumber(begin, 0, 60) || !APNumber(repeat, 0, 100) || [duration doubleValue] * ([repeat doubleValue] + 1) > 3600) return APFail(error, 1, @"动画持续时间、延迟或重复次数超出预算");
    NSString *identifier = APString(payload[@"id"]) ?: NSUUID.UUID.UUIDString;
    if (!identifier.length || identifier.length > 128 || (!_animations[identifier] && _animations.count >= 128)) return APFail(error, 2, @"动画标识无效或动画预算已用完");
    CAPropertyAnimation *animation;
    if (payload[@"values"]) {
        NSArray *values = payload[@"values"];
        if (![values isKindOfClass:NSArray.class] || values.count < 2 || values.count > 256) return APFail(error, 1, @"关键帧须包含 2 至 256 个值");
        NSMutableArray *decoded = [NSMutableArray array];
        for (id json in values) { NSError *problem; id value = [self animationValue:json key:base hint:hint error:&problem]; if (!value || problem) { if (error) *error = problem ?: APNativeError(1, @"关键帧不允许空值"); return nil; } [decoded addObject:value]; }
        CAKeyframeAnimation *keyframe = [CAKeyframeAnimation animationWithKeyPath:keyPath]; keyframe.values = decoded;
        if (payload[@"keyTimes"]) {
            NSArray *times = payload[@"keyTimes"];
            if (![times isKindOfClass:NSArray.class] || times.count != values.count) return APFail(error, 1, @"关键帧时间数量不匹配");
            double previous = -1;
            for (id time in times) { if (!APNumber(time, 0, 1) || [time doubleValue] < previous) return APFail(error, 1, @"关键帧时间须在 0 至 1 之间单调递增"); previous = [time doubleValue]; }
            keyframe.keyTimes = times;
        }
        animation = keyframe;
    } else {
        CABasicAnimation *basic = [CABasicAnimation animationWithKeyPath:keyPath]; NSError *problem;
        basic.fromValue = [self animationValue:payload[@"from"] ?: NSNull.null key:base hint:hint error:&problem]; if (problem) { if (error) *error = problem; return nil; }
        basic.toValue = [self animationValue:payload[@"to"] ?: NSNull.null key:base hint:hint error:&problem]; if (problem) { if (error) *error = problem; return nil; }
        basic.autoreverses = [payload[@"autoreverses"] boolValue]; animation = basic;
    }
    NSString *fill = APString(payload[@"fill"]) ?: @"both"; NSString *timing = APString(payload[@"timing"]);
    if (![@[@"both", @"forwards", @"backwards", @"removed"] containsObject:fill] || (timing && ![@[@"linear", @"easeIn", @"easeOut", @"easeInEaseOut", @"default"] containsObject:timing])) return APFail(error, 1, @"未知动画填充或时间函数");
    animation.duration = [duration doubleValue]; animation.beginTime = [layer convertTime:CACurrentMediaTime() fromLayer:nil] + [begin doubleValue]; animation.fillMode = fill; animation.repeatCount = [repeat floatValue];
    if (timing) animation.timingFunction = [CAMediaTimingFunction functionWithName:timing];
    if (!APNativeClaimProperty(layer, base, _owner, error)) return nil;
    APNativeResource *previous = _animations[identifier]; if (previous) previous.remove();
    NSString *internalKey = [NSString stringWithFormat:@"xyzl.native.%@.%@", _owner, identifier];
    [layer addAnimation:animation forKey:internalKey];
    APNativeResource *resource = [APNativeResource new]; resource.target = layer; __weak CALayer *weakLayer = layer;
    resource.remove = ^{ [weakLayer removeAnimationForKey:internalKey]; }; _animations[identifier] = resource;
    return @{@"ok":@YES, @"id":identifier};
}
- (id)controlValue:(UIControl *)control {
    if (APNativeProtectedObject(control)) return NSNull.null;
    if ([control isKindOfClass:UISlider.class]) return @([(UISlider *)control value]);
    if ([control isKindOfClass:UISwitch.class]) return @([(UISwitch *)control isOn]);
    if ([control isKindOfClass:UIStepper.class]) return @([(UIStepper *)control value]);
    if ([control isKindOfClass:UISegmentedControl.class]) return @([(UISegmentedControl *)control selectedSegmentIndex]);
    if ([control isKindOfClass:UIPageControl.class]) return @([(UIPageControl *)control currentPage]);
    if ([control isKindOfClass:UIDatePicker.class]) return @([(UIDatePicker *)control date].timeIntervalSince1970);
    if ([control isKindOfClass:UITextField.class]) return APNativeEventValue([(UITextField *)control text]);
    return NSNull.null;
}
- (id)subscribe:(NSDictionary *)payload error:(NSError **)error {
    NSString *event = APString(payload[@"event"]); NSString *identifier = APString(payload[@"id"]) ?: NSUUID.UUID.UUIDString;
    if (!event || !identifier.length || identifier.length > 128 || _subscriptions[identifier] || _subscriptions.count >= 128) return APFail(error, 3, @"订阅类型、标识或预算无效");
    id target;
    if (![@[@"notification", @"displayLink"] containsObject:event] || payload[@"handle"]) { target = [self resolve:payload[@"handle"] error:error]; if (!target) return nil; }
    APNativeResource *resource = [APNativeResource new]; resource.target = target;
    __weak APPluginNativeSession *weakSelf = self; __weak id weakTarget = target;
    APNativeEventProxy *proxy = [APNativeEventProxy new];
    if ([event isEqual:@"tap"] || [event isEqual:@"pan"]) {
        if (![target isKindOfClass:UIView.class] || ![self canMutate:target]) return APFail(error, 1, @"手势订阅目标须为无受保护后代的视图");
        UIGestureRecognizer *gesture = [event isEqual:@"tap"] ? [UITapGestureRecognizer new] : [UIPanGestureRecognizer new];
        gesture.cancelsTouchesInView = NO; gesture.delaysTouchesBegan = NO; gesture.delaysTouchesEnded = NO;
        proxy.fire = ^(UIGestureRecognizer *recognizer) {
            APPluginNativeSession *session = weakSelf; UIView *view = weakTarget;
            if (![session canMutate:view]) return;
            NSMutableDictionary *body = [@{@"state":APState(recognizer.state)} mutableCopy];
            if ([recognizer isKindOfClass:UIPanGestureRecognizer.class]) body[@"translation"] = APPluginNativeEncode([NSValue valueWithCGPoint:[(UIPanGestureRecognizer *)recognizer translationInView:view]]);
            [session enqueue:identifier payload:body];
        };
        [gesture addTarget:proxy action:@selector(receive:)]; [(UIView *)target addGestureRecognizer:gesture];
        resource.remove = ^{ (void)proxy; [(UIView *)weakTarget removeGestureRecognizer:gesture]; };
    } else if ([event isEqual:@"valueChanged"]) {
        if (![target isKindOfClass:UIControl.class]) return APFail(error, 1, @"值订阅目标必须是控件");
        proxy.fire = ^(UIControl *control) { APPluginNativeSession *session = weakSelf; if ([session canAddress:control]) [session enqueue:identifier payload:@{@"value":[session controlValue:control]}]; };
        [(UIControl *)target addTarget:proxy action:@selector(receive:) forControlEvents:UIControlEventValueChanged];
        resource.remove = ^{ [(UIControl *)weakTarget removeTarget:proxy action:@selector(receive:) forControlEvents:UIControlEventValueChanged]; };
    } else if ([event isEqual:@"kvo"]) {
        NSString *key = APString(payload[@"keyPath"]); id observed = target;
        if ([key hasPrefix:@"layer."] && [observed isKindOfClass:UIView.class]) { observed = [(UIView *)observed layer]; key = [key substringFromIndex:6]; }
        if (!key || !APNativePropertyAllowed(observed, key)) return APFail(error, 1, @"KVO 只接受封闭视觉属性，不允许多段路径");
        resource.target = observed; __weak id weakObserved = observed;
        BOOL typed = [observed isKindOfClass:CALayer.class] && APPluginNativeSnapshotLayerValue(observed, key) != nil;
        __block id previousJSON = typed ? APPluginNativeReadLayerValue(observed, key) : nil;
        proxy.fire = ^(NSDictionary *change) {
            APPluginNativeSession *session = weakSelf; id current = weakObserved;
            if (!NSThread.isMainThread || ![session canAddress:current]) return;
            id newValue = typed ? APPluginNativeReadLayerValue(current, key) : APNativeEventValue(change[NSKeyValueChangeNewKey]);
            id oldValue = typed ? previousJSON : APNativeEventValue(change[NSKeyValueChangeOldKey]);
            if (typed) previousJSON = newValue;
            [session enqueue:identifier payload:@{@"new":newValue ?: NSNull.null, @"old":oldValue ?: NSNull.null}];
        };
        [observed addObserver:proxy forKeyPath:key options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld context:NULL];
        resource.remove = ^{ id current = weakObserved; if (current) [current removeObserver:proxy forKeyPath:key context:NULL]; };
    } else if ([event isEqual:@"notification"]) {
        NSString *name = APString(payload[@"name"]);
        NSArray *safe = @[UIApplicationDidBecomeActiveNotification, UIApplicationWillResignActiveNotification, UIApplicationDidEnterBackgroundNotification, UIApplicationWillEnterForegroundNotification, UIContentSizeCategoryDidChangeNotification];
        BOOL textNote = [name isEqual:UITextFieldTextDidChangeNotification] || [name isEqual:UITextViewTextDidChangeNotification];
        if (![safe containsObject:name ?: @""] && !(textNote && target && ([target isKindOfClass:UITextField.class] || [target isKindOfClass:UITextView.class]))) return APFail(error, 4, @"只允许公开生命周期通知或本句柄的文本通知");
        id token = [NSNotificationCenter.defaultCenter addObserverForName:name object:target queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            APPluginNativeSession *session = weakSelf;
            if (weakTarget && ![session canAddress:weakTarget]) return;
            [session enqueue:identifier payload:@{@"name":name, @"object":note.object ? @{@"class":NSStringFromClass([note.object class])} : NSNull.null}];
        }];
        resource.remove = ^{ [NSNotificationCenter.defaultCenter removeObserver:token]; };
    } else if ([event isEqual:@"displayLink"]) {
        proxy.fire = ^(__unused id sender) { APPluginNativeSession *session = weakSelf; if (weakTarget && ![session canAddress:weakTarget]) return; [session enqueue:identifier payload:@{@"timestamp":@(CACurrentMediaTime())}]; };
        CADisplayLink *link = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(tick:)];
        link.preferredFramesPerSecond = 30; [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        resource.remove = ^{ [link invalidate]; };
    } else return APFail(error, 1, @"未知的原生事件");
    _subscriptions[identifier] = resource; return @{@"id":identifier};
}
- (id)invoke:(NSDictionary *)payload error:(NSError **)error {
    // 不开放类方法、任意 selector 或任意对象返回句柄；所有可变调用沿同一快照路径。
    if (payload[@"class"]) return APFail(error, 4, @"原生调用不开放类方法");
    id target = [self resolve:payload[@"handle"] error:error]; if (!target) return nil;
    NSString *selectorName = APString(payload[@"selector"]); NSString *signature = APString(payload[@"signature"]) ?: @"v";
    if (!selectorName) return APFail(error, 1, @"缺少原生方法名称");
    Method method = class_getInstanceMethod([target class], NSSelectorFromString(selectorName));
    if (!APNativeMethodMatches(method, signature)) return APFail(error, 1, @"请求签名与真实方法签名不匹配");
    NSArray *args = payload[@"args"] ?: @[];
    if (![args isKindOfClass:NSArray.class] || args.count != (([signature isEqual:@"vo"] || [signature isEqual:@"vd"]) ? 1U : 0U)) return APFail(error, 1, @"方法实参数量不匹配");
    if ([signature isEqual:@"vo"] || [signature isEqual:@"vd"]) {
        if (![selectorName hasPrefix:@"set"] || ![selectorName hasSuffix:@":"]) return APFail(error, 4, @"仅允许视觉属性的安全 setter");
        NSString *key = APNativeHookProperty(selectorName);
        NSMutableDictionary *setPayload = [@{@"handle":payload[@"handle"], @"key":key, @"value":args[0]} mutableCopy];
        if (payload[@"hint"]) setPayload[@"hint"] = payload[@"hint"];
        id answer = [self set:setPayload error:error]; return answer ? @{@"result":NSNull.null} : nil;
    }
    if ([signature isEqual:@"o"]) {
        if ([selectorName isEqual:@"layer"] && [target isKindOfClass:UIView.class]) {
            CALayer *layer = [target layer]; NSNumber *handle = [self registerObject:layer created:NO error:error];
            return handle ? @{@"result":@{@"class":NSStringFromClass(layer.class)}, @"handle":handle} : nil;
        }
        if (!APNativePropertyAllowed(target, selectorName)) return APFail(error, 4, @"只允许读取封闭视觉属性");
        id value = APNativeReadProperty(target, selectorName, error); if (error && *error) return nil;
        return @{@"result":APNativeEventValue(value)};
    }
    if (![signature isEqual:@"v"] || ![self canMutate:target] || ![@[@"setNeedsLayout", @"setNeedsDisplay", @"layoutIfNeeded"] containsObject:selectorName]) return APFail(error, 4, @"方法不在封闭视觉调用表内");
    ((void (*)(id, SEL))method_getImplementation(method))(target, NSSelectorFromString(selectorName));
    return @{@"result":NSNull.null};
}
- (id)hook:(NSDictionary *)payload error:(NSError **)error {
    NSString *identifier = APString(payload[@"id"]) ?: NSUUID.UUID.UUIDString;
    NSString *selector = APString(payload[@"selector"]); NSString *className = APString(payload[@"class"]);
    if (!selector || !className) return APFail(error, 1, @"方法 hook 缺少类或方法名");
    __weak APPluginNativeSession *weakSelf = self; NSString *property = APNativeHookProperty(selector);
    BOOL success = [_hooks installID:identifier className:className selector:selector mode:APString(payload[@"mode"]) ?: @"after" signature:APString(payload[@"signature"]) ?: @"v" filter:^BOOL(id target) {
        APPluginNativeSession *session = weakSelf;
        return session && [session authorized] && [session canMutate:target] && APNativePropertyAvailable(target, property, session->_owner);
    } emit:^(NSString *eventID, NSArray *arguments) { [weakSelf enqueue:eventID payload:@{@"args":arguments}]; } error:error];
    return success ? @{@"id":identifier} : nil;
}
@end
