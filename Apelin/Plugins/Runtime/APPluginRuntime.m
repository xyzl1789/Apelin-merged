// SPDX-License-Identifier: MIT
#import "APPluginInternal.h"
#import "APPluginBootstrap.h"
#import <JavaScriptCore/JavaScript.h>
#import <dlfcn.h>
#import <stdatomic.h>
#import <time.h>

static uint64_t ThreadCPU(void) {
    struct timespec value;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value)) return 0;
    return (uint64_t)value.tv_sec * NSEC_PER_SEC + (uint64_t)value.tv_nsec;
}

// 系统导出但公开 SDK 无声明的 JSC 预算接口；两符号均缺失时绝不退回无预算执行。
typedef bool (*APShouldTerminate)(JSContextRef, void *);
typedef void (*APSetLimit)(JSContextGroupRef, double, APShouldTerminate, void *);
typedef void (*APClearLimit)(JSContextGroupRef);
static APSetLimit SetLimit;
static APClearLimit ClearLimit;
static BOOL BudgetAvailable(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SetLimit = (APSetLimit)dlsym(RTLD_DEFAULT, "JSContextGroupSetExecutionTimeLimit");
        ClearLimit = (APClearLimit)dlsym(RTLD_DEFAULT, "JSContextGroupClearExecutionTimeLimit");
    });
    return SetLimit && ClearLimit;
}
static JSStringRef JSString(NSString *text) {
    NSUInteger length = text.length;
    unichar *buffer = length ? malloc(length * sizeof(unichar)) : NULL;
    if (length && !buffer) return NULL;
    if (length) [text getCharacters:buffer range:NSMakeRange(0, length)];
    JSStringRef result = JSStringCreateWithCharacters(buffer, length);
    free(buffer); return result;
}
static NSString *StringFromJS(JSContextRef ctx, JSValueRef value, NSUInteger limit) {
    if (!value || !JSValueIsString(ctx, value)) return nil; // 不调用不可信的 toString。
    JSStringRef string = JSValueToStringCopy(ctx, value, NULL);
    if (!string) return nil;
    size_t length = JSStringGetLength(string), capacity = JSStringGetMaximumUTF8CStringSize(string);
    if (length > limit || capacity > limit * 3 + 1) { JSStringRelease(string); return nil; }
    char *bytes = malloc(capacity);
    size_t count = bytes ? JSStringGetUTF8CString(string, bytes, capacity) : 0;
    JSStringRelease(string);
    NSString *result = count && count - 1 <= limit ? [[NSString alloc] initWithBytes:bytes length:count - 1 encoding:NSUTF8StringEncoding] : nil;
    free(bytes); return result;
}
static JSValueRef MakeString(JSContextRef ctx, NSString *value) {
    JSStringRef string = JSString(value);
    if (!string) return JSValueMakeNull(ctx);
    JSValueRef result = JSValueMakeString(ctx, string); JSStringRelease(string); return result;
}
static JSObjectRef Function(JSContextRef ctx, JSObjectRef owner, const char *name, JSValueRef *error) {
    JSStringRef key = JSStringCreateWithUTF8CString(name);
    JSValueRef value = JSObjectGetProperty(ctx, owner, key, error); JSStringRelease(key);
    if (!value || (error && *error) || !JSValueIsObject(ctx, value)) return NULL;
    JSObjectRef function = JSValueToObject(ctx, value, error);
    return function && JSObjectIsFunction(ctx, function) ? function : NULL;
}
static BOOL LocalToolName(NSString *name) {
    if (!APPluginText(name, 32, NO) || [name containsString:@"__"] || [name hasSuffix:@"_"]) return NO;
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        if (!((c >= 'a' && c <= 'z') || (i && c >= '0' && c <= '9') || (i && c == '_'))) return NO;
    }
    return YES;
}
static void JSReject(JSContextRef ctx, JSValueRef *exception) {
    if (exception) *exception = MakeString(ctx, @"插件注册被拒绝");
}
@interface APPluginRuntime ()
- (BOOL)ap_registerTool:(NSString *)name detail:(NSString *)detail schema:(NSString *)schema handler:(JSObjectRef)handler;
- (BOOL)ap_registerHook:(NSString *)event handler:(JSObjectRef)handler;
- (BOOL)ap_registerPanelMessage:(JSObjectRef)handler;
- (BOOL)ap_mutateUI:(NSString *)operation surface:(NSString *)surface spec:(NSString *)spec tap:(JSObjectRef)tap toggle:(JSObjectRef)toggle;
- (NSDictionary *)ap_uiSnapshot;
- (NSDictionary *)ap_quotaRefresh:(NSDictionary *)options;
- (void)ap_registrationFailed;
- (void)ap_destroy;
@end
static JSValueRef MutateUI(JSContextRef ctx, JSObjectRef function, JSObjectRef thisObject,
                           size_t count, const JSValueRef values[], JSValueRef *exception) {
    (void)function; (void)thisObject;
    APPluginRuntime *runtime = (__bridge APPluginRuntime *)JSObjectGetPrivate(JSContextGetGlobalObject(ctx));
    NSString *operation = count == 5 ? StringFromJS(ctx, values[0], 8) : nil;
    NSString *surface = count == 5 ? StringFromJS(ctx, values[1], 32) : nil;
    NSString *spec = count == 5 ? StringFromJS(ctx, values[2], APPluginJSONLimit) : nil;
    JSObjectRef tap = NULL, toggle = NULL;
    BOOL valid = count == 5;
    for (NSUInteger index = 3; valid && index < 5; index++) {
        if (JSValueIsNull(ctx, values[index]) || JSValueIsUndefined(ctx, values[index])) continue;
        JSObjectRef handler = JSValueIsObject(ctx, values[index]) ? JSValueToObject(ctx, values[index], NULL) : NULL;
        valid = handler && JSObjectIsFunction(ctx, handler);
        if (index == 3) tap = handler; else toggle = handler;
    }
    if (!valid || !runtime || !operation || !surface || !spec ||
        ![runtime ap_mutateUI:operation surface:surface spec:spec tap:tap toggle:toggle]) {
        [runtime ap_registrationFailed]; JSReject(ctx, exception);
    }
    return JSValueMakeUndefined(ctx);
}
static JSValueRef RegisterTool(JSContextRef ctx, JSObjectRef function, JSObjectRef thisObject,
                               size_t count, const JSValueRef values[], JSValueRef *exception) {
    (void)function; (void)thisObject;
    APPluginRuntime *runtime = (__bridge APPluginRuntime *)JSObjectGetPrivate(JSContextGetGlobalObject(ctx));
    NSString *name = count == 4 ? StringFromJS(ctx, values[0], 48) : nil;
    NSString *detail = count == 4 ? StringFromJS(ctx, values[1], 2048) : nil;
    NSString *schema = count == 4 ? StringFromJS(ctx, values[2], APPluginJSONLimit) : nil;
    JSObjectRef handler = count == 4 && JSValueIsObject(ctx, values[3]) ? JSValueToObject(ctx, values[3], NULL) : NULL;
    if (!runtime || !name || !detail || !schema || !handler || !JSObjectIsFunction(ctx, handler) ||
        ![runtime ap_registerTool:name detail:detail schema:schema handler:handler]) {
        [runtime ap_registrationFailed]; JSReject(ctx, exception);
    }
    return JSValueMakeUndefined(ctx);
}
static JSValueRef RegisterHook(JSContextRef ctx, JSObjectRef function, JSObjectRef thisObject,
                               size_t count, const JSValueRef values[], JSValueRef *exception) {
    (void)function; (void)thisObject;
    APPluginRuntime *runtime = (__bridge APPluginRuntime *)JSObjectGetPrivate(JSContextGetGlobalObject(ctx));
    NSString *event = count == 2 ? StringFromJS(ctx, values[0], 32) : nil;
    JSObjectRef handler = count == 2 && JSValueIsObject(ctx, values[1]) ? JSValueToObject(ctx, values[1], NULL) : NULL;
    if (!runtime || !event || !handler || !JSObjectIsFunction(ctx, handler) || ![runtime ap_registerHook:event handler:handler]) {
        [runtime ap_registrationFailed]; JSReject(ctx, exception);
    }
    return JSValueMakeUndefined(ctx);
}
static JSValueRef RegisterPanelMessage(JSContextRef ctx, JSObjectRef function, JSObjectRef thisObject,
                                        size_t count, const JSValueRef values[], JSValueRef *exception) {
    (void)function; (void)thisObject;
    APPluginRuntime *runtime = (__bridge APPluginRuntime *)JSObjectGetPrivate(JSContextGetGlobalObject(ctx));
    JSObjectRef handler = count == 1 && JSValueIsObject(ctx, values[0]) ? JSValueToObject(ctx, values[0], NULL) : NULL;
    if (!runtime || !handler || !JSObjectIsFunction(ctx, handler) || ![runtime ap_registerPanelMessage:handler]) {
        [runtime ap_registrationFailed]; JSReject(ctx, exception);
    }
    return JSValueMakeUndefined(ctx);
}
static JSValueRef QuotaRefresh(JSContextRef ctx, JSObjectRef function, JSObjectRef thisObject,
                                size_t count, const JSValueRef values[], JSValueRef *exception) {
    (void)function; (void)thisObject;
    APPluginRuntime *runtime = (__bridge APPluginRuntime *)JSObjectGetPrivate(JSContextGetGlobalObject(ctx));
    NSString *json = count == 1 ? StringFromJS(ctx, values[0], APPluginJSONLimit) : nil;
    NSDictionary *options = json ? APPluginParseJSON(json, NULL) : nil;
    NSDictionary *result = options ? [runtime ap_quotaRefresh:options] : nil;
    if (!result) { [runtime ap_registrationFailed]; JSReject(ctx, exception); return JSValueMakeUndefined(ctx); }
    NSData *bytes = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingFragmentsAllowed error:nil];
    NSString *encoded = bytes && bytes.length <= APPluginJSONLimit ? [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding] : nil;
    JSStringRef text = encoded ? JSString(encoded) : NULL;
    JSValueRef value = text ? JSValueMakeFromJSONString(ctx, text) : NULL;
    if (text) JSStringRelease(text);
    if (!value) { [runtime ap_registrationFailed]; JSReject(ctx, exception); return JSValueMakeUndefined(ctx); }
    return value;
}

static JSValueRef RegistrationDenied(JSContextRef ctx, JSObjectRef function, JSObjectRef thisObject,
                                      size_t count, const JSValueRef values[], JSValueRef *exception) {
    (void)function; (void)thisObject; (void)count; (void)values; (void)exception;
    APPluginRuntime *runtime = (__bridge APPluginRuntime *)JSObjectGetPrivate(JSContextGetGlobalObject(ctx));
    [runtime ap_registrationFailed];
    return JSValueMakeUndefined(ctx);
}
@implementation APPluginRuntime {
    APPreparedPlugin *_prepared;
    NSMutableDictionary<NSString *, NSDictionary *> *_tools;
    NSMutableDictionary<NSString *, NSMutableArray<NSValue *> *> *_hooks;
    NSMutableDictionary<NSString *, NSDictionary *> *_uiSlots;
    JSObjectRef _uiMessageHandler;
    APPluginQuotaRefreshHandler _quotaRefreshHandler;
    uint64_t _uiRevision;
    BOOL _uiExecuting, _uiCallback;
    JSGlobalContextRef _context;
    JSObjectRef _runner;
    BOOL _running, _attempted, _registering, _registrationFailed;
    uint64_t _cpuDeadline;
    _Atomic(bool) _revoked, _budgetTripped;
}
static bool Terminate(JSContextRef ctx, void *pointer) {
    (void)ctx;
    APPluginRuntime *runtime = (__bridge APPluginRuntime *)pointer;
    // 不分配、不执行 JS、不争锁；同一操作超时后永不延长预算。
    atomic_store(&runtime->_budgetTripped, true);
    return true;
}
- (instancetype)initWithPreparedPlugin:(APPreparedPlugin *)prepared {
    if ((self = [super init])) {
        if (prepared.class != APPreparedPlugin.class) return nil;
        _prepared = prepared; _tools = [NSMutableDictionary new]; _hooks = [NSMutableDictionary new];
        _uiSlots = [NSMutableDictionary new];
        atomic_init(&_revoked, false); atomic_init(&_budgetTripped, false);
    }
    return self;
}
- (BOOL)isRunning { @synchronized (self) { return _running && !atomic_load(&_revoked); } }
- (void)setQuotaRefreshHandler:(APPluginQuotaRefreshHandler)handler {
    @synchronized (self) { _quotaRefreshHandler = [handler copy]; }
}
- (NSDictionary *)ap_quotaRefresh:(NSDictionary *)options {
    APPluginQuotaRefreshHandler handler;
    @synchronized (self) { handler = _quotaRefreshHandler; }
    if (!_uiExecuting || !_running || atomic_load(&_revoked) || !handler ||
        ![_prepared.requestedCapabilities containsObject:@"quota.refresh"] || ![options isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *result = handler(options.copy);
    return [result isKindOfClass:NSDictionary.class] ? result : nil;
}
- (NSArray *)toolDescriptors {
    @synchronized (self) {
        if (!_running || atomic_load(&_revoked)) return @[];
        NSMutableArray *result = [NSMutableArray new];
        for (NSString *name in [_tools.allKeys sortedArrayUsingSelector:@selector(compare:)]) [result addObject:_tools[name][@"descriptor"]];
        return result.copy;
    }
}
- (NSArray *)hookEvents { @synchronized (self) { return _running && !atomic_load(&_revoked) ? [_hooks.allKeys sortedArrayUsingSelector:@selector(compare:)] : @[]; } }
- (BOOL)ap_registerTool:(NSString *)name detail:(NSString *)detail schema:(NSString *)schema handler:(JSObjectRef)handler {
    if (!_registering || atomic_load(&_revoked) || ![_prepared.requestedCapabilities containsObject:@"tools.register"] ||
        !LocalToolName(name) || !APPluginText(detail, 2048, YES) || _tools[name] || _tools.count >= APPluginToolLimit) return NO;
    NSDictionary *parameters = APPluginParseJSON(schema, NULL);
    if (!APPluginSchema(parameters, 0) || ![parameters[@"type"] isEqual:@"object"]) return NO;
    NSDictionary *descriptor = @{@"name": [[_prepared ap_toolPrefix] stringByAppendingString:name], @"localName": name,
        @"pluginID": _prepared.identifier, @"reviewDigest": _prepared.reviewDigest, @"description": detail,
        @"parameters": parameters, @"isReadOnly": @NO};
    JSValueProtect(_context, handler);
    _tools[name] = @{@"descriptor": descriptor, @"handler": [NSValue valueWithPointer:handler]};
    return YES;
}
- (BOOL)ap_registerHook:(NSString *)event handler:(JSObjectRef)handler {
    if (!_registering || atomic_load(&_revoked) || ![_prepared.requestedCapabilities containsObject:[@"hooks." stringByAppendingString:event]] ||
        _hooks[event].count >= APPluginHooksPerEvent) return NO;
    JSValueProtect(_context, handler);
    if (!_hooks[event]) _hooks[event] = [NSMutableArray new];
    [_hooks[event] addObject:[NSValue valueWithPointer:handler]];
    return YES;
}
- (BOOL)ap_registerPanelMessage:(JSObjectRef)handler {
    if (!_registering || atomic_load(&_revoked) || _uiMessageHandler ||
        ![_prepared.requestedCapabilities containsObject:@"ui.register"]) return NO;
    JSValueProtect(_context, handler); _uiMessageHandler = handler;
    return YES;
}
- (NSDictionary *)ap_uiSnapshot {
    NSMutableArray *items = [NSMutableArray new];
    for (NSString *key in [_uiSlots.allKeys sortedArrayUsingSelector:@selector(compare:)]) [items addObject:_uiSlots[key][@"descriptor"]];
    return @{@"pluginID": _prepared.identifier, @"reviewDigest": _prepared.reviewDigest,
             @"revision": @(_uiRevision), @"slots": items.copy};
}
- (BOOL)ap_mutateUI:(NSString *)operation surface:(NSString *)surface spec:(NSString *)spec tap:(JSObjectRef)tap toggle:(JSObjectRef)toggle {
    if ((!_registering && !_uiExecuting) || atomic_load(&_revoked) || _uiRevision >= 1000000000 ||
        ![_prepared.requestedCapabilities containsObject:@"ui.register"]) return NO;
    NSDictionary *parsed = APPluginParseJSON(spec, nil);
    if (![parsed isKindOfClass:NSDictionary.class] || !APPluginText(parsed[@"id"], 64, NO) ||
        ![@[@"composer", @"banner", @"menu", @"settings", @"sidebar", @"navbar", @"overlay"] containsObject:surface]) return NO;
    NSString *key = [NSString stringWithFormat:@"%@:%@", surface, parsed[@"id"]];
    NSDictionary *old = _uiSlots[key];
    if ([operation isEqual:@"remove"]) {
        if (parsed.count != 1 || tap || toggle) return NO;
        for (NSString *name in @[@"tap", @"toggle"]) if ([old[name] pointerValue]) JSValueUnprotect(_context, [old[name] pointerValue]);
        [_uiSlots removeObjectForKey:key]; _uiRevision++; return YES;
    }
    if (![operation isEqual:@"set"] || (!old && _uiSlots.count >= 32) || (toggle && ![surface isEqual:@"settings"])) return NO;
    NSMutableDictionary *plain = parsed.mutableCopy;
    if (!plain[@"title"]) plain[@"title"] = _prepared.displayName;
    if (!APPluginUISpec(plain, surface)) return NO;
    JSObjectRef effectiveTap = tap ?: [old[@"tap"] pointerValue];
    JSObjectRef effectiveToggle = toggle ?: [old[@"toggle"] pointerValue];
    plain[@"surface"] = surface; plain[@"hasTap"] = effectiveTap ? @YES : @NO; plain[@"hasToggle"] = effectiveToggle ? @YES : @NO;
    NSDictionary *entry = @{@"descriptor": plain.copy, @"tap": [NSValue valueWithPointer:effectiveTap], @"toggle": [NSValue valueWithPointer:effectiveToggle]};
    // 先验证候选快照整体大小，失败不能留下半个新状态或消耗旧回调引用。
    NSMutableDictionary *candidate = _uiSlots.mutableCopy; candidate[key] = entry;
    NSMutableArray *items = [NSMutableArray new];
    for (NSDictionary *value in candidate.allValues) [items addObject:value[@"descriptor"]];
    NSDictionary *snapshot = @{@"pluginID": _prepared.identifier, @"reviewDigest": _prepared.reviewDigest,
        @"revision": @(_uiRevision + 1), @"slots": items};
    NSData *bytes = [NSJSONSerialization dataWithJSONObject:snapshot options:0 error:nil];
    if (!bytes || bytes.length > 48 * 1024 || !APPluginUISnapshotObject(snapshot, _prepared.identifier, _prepared.reviewDigest)) return NO;
    if (effectiveTap) JSValueProtect(_context, effectiveTap);
    if (effectiveToggle) JSValueProtect(_context, effectiveToggle);
    for (NSString *name in @[@"tap", @"toggle"]) if ([old[name] pointerValue]) JSValueUnprotect(_context, [old[name] pointerValue]);
    _uiSlots[key] = entry; _uiRevision++;
    return YES;
}
- (void)ap_registrationFailed { _registrationFailed = YES; }
- (void)ap_destroy {
    _running = _registering = _uiExecuting = _uiCallback = NO;
    if (_context) {
        JSContextGroupRef group = JSContextGetGroup(_context);
        if (ClearLimit) ClearLimit(group);
        for (NSDictionary *entry in _tools.allValues) JSValueUnprotect(_context, [entry[@"handler"] pointerValue]);
        for (NSArray *list in _hooks.allValues) for (NSValue *entry in list) JSValueUnprotect(_context, entry.pointerValue);
        for (NSDictionary *entry in _uiSlots.allValues) {
            for (NSString *name in @[@"tap", @"toggle"]) if ([entry[name] pointerValue]) JSValueUnprotect(_context, [entry[name] pointerValue]);
        }
        if (_uiMessageHandler) JSValueUnprotect(_context, _uiMessageHandler);
        _uiMessageHandler = NULL;
        if (_runner) JSValueUnprotect(_context, _runner);
        JSObjectSetPrivate(JSContextGetGlobalObject(_context), NULL);
        JSGlobalContextRelease(_context); _context = NULL; _runner = NULL;
    }
    [_tools removeAllObjects]; [_hooks removeAllObjects]; [_uiSlots removeAllObjects];
}
- (BOOL)ap_finish:(JSValueRef)exception error:(NSError **)error {
    if (_context) ClearLimit(JSContextGetGroup(_context));
    uint64_t cpu = ThreadCPU();
    if (!cpu || cpu >= _cpuDeadline) atomic_store(&_budgetTripped, true);
    APPluginError failure = atomic_load(&_revoked) ? APPluginRevoked : atomic_load(&_budgetTripped) ? APPluginTimedOut :
        _registrationFailed ? APPluginRegistrationRejected : exception ? APPluginScriptFailed : 0;
    if (!failure) return YES;
    [self ap_destroy]; return APPluginReject(error, failure);
}
- (BOOL)ap_armRemainingBudget {
    uint64_t cpu = ThreadCPU();
    if (!cpu || cpu >= _cpuDeadline || atomic_load(&_revoked)) {
        atomic_store(&_budgetTripped, true); return NO;
    }
    SetLimit(JSContextGetGroup(_context), (double)(_cpuDeadline - cpu) / NSEC_PER_SEC, Terminate, (__bridge void *)self);
    return YES;
}
- (void)ap_beginBudget {
    atomic_store(&_budgetTripped, false);
    // JSC 会在每次 C API 重入时重启内部计时，不能单靠 context group 属性累计多钩子。
    // 每次实际 JS 调用前按同一线程 CPU 截止时间重设剩余预算，返回后再复核。
    // 50 ms 是执行预算，不是堆内存隔离；后者仍须由独立宿主进程解决。
    _cpuDeadline = ThreadCPU() + 50 * NSEC_PER_MSEC;
    (void)[self ap_armRemainingBudget];
}
- (BOOL)activateEnabled:(BOOL)enabled approvedDigest:(NSString *)digest capabilities:(NSArray<NSString *> *)capabilities error:(NSError **)error {
    @synchronized (self) {
        if (error) *error = nil;
        if (atomic_load(&_revoked)) return APPluginReject(error, APPluginRevoked);
        if (_attempted) return APPluginReject(error, APPluginNotRunning);
        if (!enabled || ![digest isKindOfClass:NSString.class] || ![digest isEqualToString:_prepared.reviewDigest] ||
            ![capabilities isKindOfClass:NSArray.class] || capabilities.count != _prepared.requestedCapabilities.count ||
            ![[NSSet setWithArray:capabilities] isEqualToSet:[NSSet setWithArray:_prepared.requestedCapabilities]]) return APPluginReject(error, APPluginAuthorizationRequired);
        if (!BudgetAvailable() || !ThreadCPU()) return APPluginReject(error, APPluginUnavailable);
        _attempted = YES;
        JSClassDefinition definition = kJSClassDefinitionEmpty;
        definition.className = "APClosedPluginGlobal";
        JSClassRef globalClass = JSClassCreate(&definition);
        _context = JSGlobalContextCreate(globalClass); JSClassRelease(globalClass);
        if (!_context) return APPluginReject(error, APPluginUnavailable);
        JSObjectSetPrivate(JSContextGetGlobalObject(_context), (__bridge void *)self);
        _registering = YES;
        [self ap_beginBudget];
        JSValueRef exception = NULL;
        JSStringRef bootstrap = JSStringCreateWithUTF8CString(APPluginBootstrap);
        JSValueRef factoryValue = JSEvaluateScript(_context, bootstrap, NULL, NULL, 1, &exception); JSStringRelease(bootstrap);
        JSObjectRef factory = factoryValue && !exception ? JSValueToObject(_context, factoryValue, &exception) : NULL;
        if (factory) JSValueProtect(_context, factory);
        JSValueRef args[] = {JSObjectMakeFunctionWithCallback(_context, NULL, RegisterTool),
                            JSObjectMakeFunctionWithCallback(_context, NULL, RegisterHook),
                            JSObjectMakeFunctionWithCallback(_context, NULL, RegistrationDenied), MakeString(_context, _prepared.identifier),
                            JSObjectMakeFunctionWithCallback(_context, NULL, MutateUI),
                            JSObjectMakeFunctionWithCallback(_context, NULL, RegisterPanelMessage),
                            JSValueMakeBoolean(_context, [_prepared.requestedCapabilities containsObject:@"ui.register"]),
                            JSObjectMakeFunctionWithCallback(_context, NULL, QuotaRefresh),
                            JSValueMakeBoolean(_context, [_prepared.requestedCapabilities containsObject:@"quota.refresh"])};
        JSValueRef runnerValue = factory && !exception ? JSObjectCallAsFunction(_context, factory, NULL, 9, args, &exception) : NULL;
        _runner = runnerValue && !exception ? JSValueToObject(_context, runnerValue, &exception) : NULL;
        if (_runner) JSValueProtect(_context, _runner);
        if (factory) JSValueUnprotect(_context, factory);
        JSStringRef body = JSString([@"'use strict';\n" stringByAppendingString:[_prepared ap_entrySource]]);
        JSStringRef params[] = {JSStringCreateWithUTF8CString("module"), JSStringCreateWithUTF8CString("exports"), JSStringCreateWithUTF8CString("ctx")};
        JSObjectRef program = body && !exception ? JSObjectMakeFunction(_context, NULL, 3, params, body, NULL, 1, &exception) : NULL;
        if (program) JSValueProtect(_context, program);
        if (body) JSStringRelease(body);
        for (unsigned i = 0; i < 3; i++) JSStringRelease(params[i]);
        JSObjectRef start = _runner && !exception ? Function(_context, _runner, "start", &exception) : NULL;
        if (start && program && !exception && [self ap_armRemainingBudget]) {
            JSValueRef argument = program;
            JSObjectCallAsFunction(_context, start, _runner, 1, &argument, &exception);
        }
        if (program) JSValueUnprotect(_context, program);
        _registering = NO;
        if (![self ap_finish:exception error:error]) return NO;
        if (!start || !program) { [self ap_destroy]; return APPluginReject(error, APPluginScriptFailed); }
        _running = YES; return YES;
    }
}
- (BOOL)ap_requireRunning:(NSError **)error {
    if (error) *error = nil;
    if (atomic_load(&_revoked)) { [self ap_destroy]; return APPluginReject(error, APPluginRevoked); }
    return _running || APPluginReject(error, APPluginNotRunning);
}
- (id)ap_invoke:(JSObjectRef)handler payload:(NSString *)payload error:(NSError **)error {
    if (![self ap_armRemainingBudget]) { [self ap_finish:NULL error:error]; return nil; }
    JSValueRef exception = NULL;
    JSObjectRef invoke = Function(_context, _runner, _uiCallback ? "invokeUI" : "invoke", &exception);
    JSStringRef input = JSString(payload);
    JSValueRef value = input ? JSValueMakeFromJSONString(_context, input) : NULL;
    if (input) JSStringRelease(input);
    JSValueRef args[] = {handler, value ?: JSValueMakeNull(_context)};
    _uiExecuting = YES;
    JSValueRef output = invoke && value && !exception && [self ap_armRemainingBudget] ? JSObjectCallAsFunction(_context, invoke, _runner, 2, args, &exception) : NULL;
    _uiExecuting = NO;
    NSString *json = !exception ? StringFromJS(_context, output, APPluginJSONLimit) : nil;
    if ((exception || _registrationFailed || atomic_load(&_revoked) || atomic_load(&_budgetTripped)) && ![self ap_finish:exception error:error]) return nil;
    id result = json ? APPluginParseJSON(json, error) : nil;
    if (!result) { [self ap_destroy]; if (!error || !*error) APPluginReject(error, APPluginInvalidJSON); }
    return result;
}
- (id)ap_invokePanelMessage:(JSObjectRef)handler method:(NSString *)method payload:(NSString *)payload error:(NSError **)error {
    if (![self ap_armRemainingBudget]) { [self ap_finish:NULL error:error]; return nil; }
    JSValueRef exception = NULL;
    JSObjectRef invoke = Function(_context, _runner, "invokePanelMessage", &exception);
    JSStringRef input = JSString(payload);
    JSValueRef value = input ? JSValueMakeFromJSONString(_context, input) : NULL;
    if (input) JSStringRelease(input);
    JSValueRef arguments[] = {handler, MakeString(_context, method), value ?: JSValueMakeNull(_context)};
    _uiExecuting = YES; _uiCallback = YES;
    JSValueRef output = invoke && value && !exception && [self ap_armRemainingBudget] ? JSObjectCallAsFunction(_context, invoke, _runner, 3, arguments, &exception) : NULL;
    _uiCallback = NO; _uiExecuting = NO;
    NSString *json = !exception ? StringFromJS(_context, output, APPluginJSONLimit) : nil;
    if ((exception || _registrationFailed || atomic_load(&_revoked) || atomic_load(&_budgetTripped)) && ![self ap_finish:exception error:error]) return nil;
    id result = json ? APPluginParseJSON(json, error) : nil;
    if (!result) { [self ap_destroy]; if (!error || !*error) APPluginReject(error, APPluginInvalidJSON); }
    return result;
}
- (id)ap_invokeAsync:(JSObjectRef)handler payload:(NSString *)payload error:(NSError **)error {
    if (![self ap_armRemainingBudget]) { [self ap_finish:NULL error:error]; return nil; }
    JSValueRef exception = NULL;
    JSObjectRef invoke = Function(_context, _runner, "invokeAsync", &exception);
    JSStringRef input = JSString(payload);
    JSValueRef value = input ? JSValueMakeFromJSONString(_context, input) : NULL;
    if (input) JSStringRelease(input);
    JSValueRef arguments[] = {handler, value ?: JSValueMakeNull(_context)};
    _uiExecuting = YES;
    JSValueRef rawTicket = invoke && value && !exception && [self ap_armRemainingBudget]
        ? JSObjectCallAsFunction(_context, invoke, _runner, 2, arguments, &exception) : NULL;
    JSObjectRef ticket = rawTicket && !exception && JSValueIsObject(_context, rawTicket)
        ? JSValueToObject(_context, rawTicket, &exception) : NULL;
    if (ticket) JSValueProtect(_context, ticket);
    JSObjectRef poll = ticket && !exception ? Function(_context, _runner, "pollAsync", &exception) : NULL;
    id result = nil;
    while (poll && !exception && !atomic_load(&_revoked) && [self ap_armRemainingBudget]) {
        JSValueRef pollArgument = ticket;
        JSValueRef state = JSObjectCallAsFunction(_context, poll, _runner, 1, &pollArgument, &exception);
        if (exception || !state) break;
        // null 表示本轮已交付一项配额答复；返回 C 后由 JSC 运行对应的微任务。
        if (JSValueIsNull(_context, state)) continue;
        NSString *encoded = StringFromJS(_context, state, APPluginJSONLimit);
        if (!encoded || [encoded isEqualToString:@"!"]) break;
        result = APPluginParseJSON(encoded, error);
        break;
    }
    if (ticket) JSValueUnprotect(_context, ticket);
    _uiExecuting = NO;
    if (![self ap_finish:exception error:error]) return nil;
    if (!result) {
        [self ap_destroy];
        if (!error || !*error) APPluginReject(error, APPluginInvalidJSON);
    }
    return result;
}

- (NSDictionary *)callTool:(NSString *)toolName argumentsJSON:(NSString *)arguments error:(NSError **)error {
    @synchronized (self) {
        if (![self ap_requireRunning:error]) return nil;
        NSDictionary *entry = nil;
        for (NSDictionary *candidate in _tools.allValues) if ([candidate[@"descriptor"][@"name"] isEqual:toolName]) { entry = candidate; break; }
        if (!entry) { APPluginReject(error, APPluginUnknownHandler); return nil; }
        NSString *frozenArguments = [arguments copy];
        id input = APPluginParseJSON(frozenArguments, error);
        if (!input) return nil;
        if (!APPluginMatchesSchema(input, entry[@"descriptor"][@"parameters"], 0)) { APPluginReject(error, APPluginInvalidJSON); return nil; }
        [self ap_beginBudget];
        id result = [self ap_invokeAsync:[entry[@"handler"] pointerValue] payload:frozenArguments error:error];
        if (!result) return nil;
        NSDictionary *outcome = [result isKindOfClass:NSString.class] ? @{@"text": result, @"isError": @NO} : result;
        if (!APPluginOnlyKeys(outcome, @[@"text", @"isError"]) || ![outcome[@"text"] isKindOfClass:NSString.class] ||
            (outcome[@"isError"] && CFGetTypeID((__bridge CFTypeRef)outcome[@"isError"]) != CFBooleanGetTypeID())) {
            [self ap_destroy]; APPluginReject(error, APPluginInvalidJSON); return nil;
        }
        NSDictionary *answer = @{@"pluginID": _prepared.identifier, @"reviewDigest": _prepared.reviewDigest,
            @"text": outcome[@"text"], @"isError": outcome[@"isError"] ?: @NO};
        NSData *encoded = [NSJSONSerialization dataWithJSONObject:answer options:0 error:nil];
        if (!encoded || encoded.length > APPluginJSONLimit) { [self ap_destroy]; APPluginReject(error, APPluginLimitExceeded); return nil; }
        return [self ap_finish:NULL error:error] ? answer : nil;
    }
}
- (NSDictionary *)runHook:(NSString *)event payloadJSON:(NSString *)payload error:(NSError **)error {
    @synchronized (self) {
        if (![self ap_requireRunning:error]) return nil;
        if (![@[@"PreToolUse", @"PostToolUse", @"BeforePrompt", @"AfterTurn"] containsObject:event] || !_hooks[event]) { APPluginReject(error, APPluginUnknownHandler); return nil; }
        NSString *frozenPayload = [payload copy];
        id input = APPluginParseJSON(frozenPayload, error);
        if (!input) return nil;
        if (![input isKindOfClass:NSDictionary.class]) { APPluginReject(error, APPluginInvalidJSON); return nil; }
        NSArray<NSValue *> *handlers = _hooks[event].copy;
        NSMutableArray *annotations = [NSMutableArray new];
        BOOL blocked = NO;
        [self ap_beginBudget];
        for (NSValue *handler in handlers) {
            id value = [self ap_invoke:handler.pointerValue payload:frozenPayload error:error];
            if (!value) return nil;
            if (value == NSNull.null) continue;
            BOOL pre = [event isEqualToString:@"PreToolUse"], prompt = [event isEqualToString:@"BeforePrompt"];
            if (prompt && [value isKindOfClass:NSString.class]) value = @{@"prompt": value};
            BOOL valid = APPluginOnlyKeys(value, pre ? @[@"block", @"reason"] : prompt ? @[@"prompt"] : @[@"note"]);
            if (valid) {
                for (NSString *key in value) {
                    id field = value[key];
                    if ([key isEqualToString:@"block"]) valid = CFGetTypeID((__bridge CFTypeRef)field) == CFBooleanGetTypeID();
                    else valid = [field isKindOfClass:NSString.class] && [field lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 16 * 1024;
                    if (!valid) break;
                }
            }
            if (!valid) { [self ap_destroy]; APPluginReject(error, APPluginInvalidJSON); return nil; }
            [annotations addObject:@{@"pluginID": _prepared.identifier, @"reviewDigest": _prepared.reviewDigest, @"event": event, @"value": value}];
            if (pre && [value[@"block"] boolValue]) { blocked = YES; break; }
        }
        // 只返回数据；false 不等于已获准运行工具。调用方始终还须走原会话的完整审批。
        NSDictionary *answer = @{@"blocked": @(blocked), @"annotations": annotations.copy};
        NSData *encoded = [NSJSONSerialization dataWithJSONObject:answer options:0 error:nil];
        if (!encoded || encoded.length > APPluginJSONLimit) { [self ap_destroy]; APPluginReject(error, APPluginLimitExceeded); return nil; }
        return [self ap_finish:NULL error:error] ? answer : nil;
    }
}
- (NSDictionary *)uiSnapshot:(NSError **)error {
    @synchronized (self) {
        if (![self ap_requireRunning:error]) return nil;
        return [self ap_uiSnapshot];
    }
}
- (NSDictionary *)runUIAction:(NSString *)surface requestJSON:(NSString *)request error:(NSError **)error {
    @synchronized (self) {
        if (![self ap_requireRunning:error]) return nil;
        NSDictionary *value = APPluginParseJSON(request, error);
        if (!APPluginOnlyKeys(value, @[@"target", @"revision", @"input"]) || value.count != 3 ||
            !APPluginText(value[@"target"], 64, NO) || ![value[@"revision"] isKindOfClass:NSNumber.class] ||
            CFGetTypeID((__bridge CFTypeRef)value[@"revision"]) == CFBooleanGetTypeID() ||
            [value[@"revision"] doubleValue] != (double)_uiRevision || _uiRevision >= 1000000000 ||
            ![_prepared.requestedCapabilities containsObject:@"ui.register"]) {
            APPluginReject(error, APPluginInvalidJSON); return nil;
        }
        BOOL toggle = [surface isEqual:@"settingsToggle"];
        NSString *baseSurface = toggle ? @"settings" : surface;
        if (![@[@"composer", @"banner", @"menu", @"settings", @"sidebar", @"navbar", @"overlay"] containsObject:baseSurface]) {
            APPluginReject(error, APPluginUnknownHandler); return nil;
        }
        NSDictionary *input = value[@"input"];
        if (!APPluginOnlyKeys(input, toggle ? @[@"value"] : @[]) ||
            (toggle && (input.count != 1 || CFGetTypeID((__bridge CFTypeRef)input[@"value"]) != CFBooleanGetTypeID()))) {
            APPluginReject(error, APPluginInvalidJSON); return nil;
        }
        NSString *key = [NSString stringWithFormat:@"%@:%@", baseSurface, value[@"target"]];
        NSDictionary *entry = _uiSlots[key];
        JSObjectRef handler = [entry[toggle ? @"toggle" : @"tap"] pointerValue];
        if (!handler || (toggle && !entry[@"descriptor"][@"toggleValue"])) { APPluginReject(error, APPluginUnknownHandler); return nil; }
        // 每次真实点击先消费快照修订；同一旧控件不会被重复派发。
        _uiRevision++;
        if (toggle) {
            NSMutableDictionary *descriptor = [entry[@"descriptor"] mutableCopy]; descriptor[@"toggleValue"] = input[@"value"];
            NSMutableDictionary *next = entry.mutableCopy; next[@"descriptor"] = descriptor.copy; _uiSlots[key] = next.copy;
        }
        NSData *inputBytes = [NSJSONSerialization dataWithJSONObject:input options:0 error:nil];
        NSString *payload = [[NSString alloc] initWithData:inputBytes encoding:NSUTF8StringEncoding];
        [self ap_beginBudget]; _uiCallback = YES;
        id response = [self ap_invoke:handler payload:payload error:error];
        _uiCallback = NO;
        if (!response) return nil;
        if (response == NSNull.null) response = @{};
        if ([response isKindOfClass:NSString.class]) response = @{@"message": response};
        if (!APPluginUIResponse(response)) { [self ap_destroy]; APPluginReject(error, APPluginInvalidJSON); return nil; }
        NSDictionary *answer = @{@"snapshot": [self ap_uiSnapshot], @"response": response};
        NSData *bytes = [NSJSONSerialization dataWithJSONObject:answer options:0 error:nil];
        if (!bytes || bytes.length > APPluginJSONLimit) { [self ap_destroy]; APPluginReject(error, APPluginLimitExceeded); return nil; }
        return [self ap_finish:NULL error:error] ? answer : nil;
    }
}
- (NSDictionary *)runUIPanelMessage:(NSString *)method payloadJSON:(NSString *)payload error:(NSError **)error {
    @synchronized (self) {
        if (![self ap_requireRunning:error]) return nil;
        if (![_prepared.requestedCapabilities containsObject:@"ui.register"] || !_uiMessageHandler) {
            APPluginReject(error, APPluginUnknownHandler); return nil;
        }
        id input = APPluginParseJSON(payload, error);
        if (!APPluginText(method, 64, NO) || !input) {
            if (!error || !*error) APPluginReject(error, APPluginInvalidJSON);
            return nil;
        }
        [self ap_beginBudget];
        id result = [self ap_invokePanelMessage:_uiMessageHandler method:[method copy] payload:[payload copy] error:error];
        if (!result) return nil;
        NSDictionary *answer = @{ @"pluginID": _prepared.identifier, @"reviewDigest": _prepared.reviewDigest, @"result": result };
        NSData *encoded = [NSJSONSerialization dataWithJSONObject:answer options:0 error:nil];
        if (!encoded || encoded.length > APPluginJSONLimit) { [self ap_destroy]; APPluginReject(error, APPluginLimitExceeded); return nil; }
        return [self ap_finish:NULL error:error] ? answer : nil;
    }
}
- (void)revoke { atomic_store(&_revoked, true); }
- (void)stop { [self revoke]; @synchronized (self) { [self ap_destroy]; } }
- (void)dealloc { [self stop]; }
@end
