// 合成脚本只在本次临时签名探针内执行；不打开用户插件、会话、偏好或系统服务。
#import "APPluginInternal.h"
#import <unistd.h>
#import <dlfcn.h>

static BOOL missingBudget;
void *APPluginTestSymbol(void *handle, const char *name) {
    return missingBudget ? NULL : dlsym(handle, name);
}

static unsigned checks;
static void Require(BOOL value, NSString *message) {
    checks++;
    if (!value) { fprintf(stderr, "JS 核心回归失败：%s\n", message.UTF8String); exit(1); }
}
static NSString *JSON(id value) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingFragmentsAllowed error:nil];
    Require(data != nil, @"合成 JSON 夹具编码");
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}
static NSMutableDictionary *Manifest(BOOL tools, NSArray *hooks) {
    NSMutableArray *permissions = [NSMutableArray new];
    if (tools) [permissions addObject:@"tools.register"];
    for (NSString *hook in hooks) [permissions addObject:[@"hooks." stringByAppendingString:hook]];
    return [@{@"schemaVersion": @1, @"id": @"com.xyzl.fixture", @"name": @"隔离插件", @"version": @"1.0",
        @"contributes": @{@"tools": @(tools), @"hooks": hooks}, @"permissions": permissions} mutableCopy];
}
static APPreparedPlugin *Prepare(NSString *source, BOOL tools, NSArray *hooks) {
    NSError *error = nil;
    APPreparedPlugin *prepared = APPreparePlugin(JSON(Manifest(tools, hooks)), source, &error);
    Require(prepared != nil && error == nil, @"严格清单与固定脚本准备");
    return prepared;
}
static APPluginRuntime *Active(NSString *source, BOOL tools, NSArray *hooks) {
    APPreparedPlugin *prepared = Prepare(source, tools, hooks);
    APPluginRuntime *runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
    NSError *error = nil;
    Require(!runtime.isRunning && runtime.toolDescriptors.count == 0, @"构造器从不执行或启用");
    Require([runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:prepared.requestedCapabilities error:&error] && error == nil, @"明确启用且摘要与能力完全一致可执行");
    return runtime;
}
static NSString *Tool(APPluginRuntime *runtime) {
    Require(runtime.toolDescriptors.count == 1, @"只注册一项测试工具");
    return runtime.toolDescriptors.firstObject[@"name"];
}
static void Error(NSError *error, APPluginError code, NSString *message) {
    Require([error.domain isEqualToString:APPluginErrorDomain] && error.code == code && error.localizedDescription.length, message);
}
static void RejectedManifest(id manifest, NSString *message) {
    NSError *error = nil;
    Require(APPreparePlugin(JSON(manifest), @"module.exports=function(){};", &error) == nil && error != nil, message);
}
static void CheckManifestAndDigest(void) {
    NSDictionary *base = Manifest(YES, @[@"PreToolUse"]);
    for (NSString *key in @[@"schemaVersion", @"id", @"name", @"version", @"contributes", @"permissions"]) {
        NSMutableDictionary *value = base.mutableCopy; value[key] = NSNull.null; RejectedManifest(value, @"关键字段 null 不产生默认授权");
    }
    for (id wrong in @[@YES, @0, @2, @"1"]) {
        NSMutableDictionary *value = base.mutableCopy; value[@"schemaVersion"] = wrong; RejectedManifest(value, @"版本必须是真实数字 1");
    }
    for (NSString *identifier in @[@"", @"../escape", @"BUILTIN.cat", @"builtin.cat", @"_hidden", @"Com.XYZL", @"a/b", @"a..b", @"a.", @"中文"]) {
        NSMutableDictionary *value = base.mutableCopy; value[@"id"] = identifier; RejectedManifest(value, @"危险、保留或别名 ID 拒绝");
    }
    for (NSString *key in @[@"ui", @"settings", @"enabled", @"ownerVerified", @"sourceURL"]) {
        NSMutableDictionary *value = base.mutableCopy; value[key] = @YES; RejectedManifest(value, @"未知字段不静默赋权");
    }
    for (id permissions in @[@[], @[@"tools.register"], @[@"fs.read"], @[@"tools.register", @"hooks.PreToolUse", @"exec"], @[@"tools.register", @"hooks.PreToolUse", @"tools.register"]]) {
        NSMutableDictionary *value = base.mutableCopy; value[@"permissions"] = permissions; RejectedManifest(value, @"权限不可缺失、多余或重复");
    }
    for (NSDictionary *contributes in @[@{@"tools": @1}, @{@"backgroundService": @YES}, @{@"petActions": @YES}, @{@"hooks": @[@"BeforePrompt", @"BeforePrompt"]}, @{@"hooks": @[@"Approve"]}]) {
        NSMutableDictionary *value = base.mutableCopy; value[@"contributes"] = contributes; RejectedManifest(value, @"未支持贡献与非布尔工具声明拒绝");
    }
    NSMutableDictionary *badPath = base.mutableCopy; badPath[@"main"] = @"../backend.js"; RejectedManifest(badPath, @"本批入口不接受路径穿越");
    NSError *error = nil;
    NSString *text = JSON(base);
    NSString *duplicate = [@"{\"id\":\"other\"," stringByAppendingString:[text substringFromIndex:1]];
    Require(APPreparePlugin(duplicate, @"module.exports=function(){};", &error) == nil, @"重复清单键拒绝");
    duplicate = [@"{\"\\u0069d\":\"other\"," stringByAppendingString:[text substringFromIndex:1]];
    Require(APPreparePlugin(duplicate, @"module.exports=function(){};", &error) == nil, @"转义后的重复清单键拒绝");
    NSMutableString *source = [@"module.exports=function(){};" mutableCopy];
    NSMutableString *manifest = [text mutableCopy];
    APPreparedPlugin *frozen = APPreparePlugin(manifest, source, &error);
    NSString *digest = frozen.reviewDigest;
    [source appendString:@"throw 1;"]; [manifest setString:@"{}"];
    Require([frozen.reviewDigest isEqualToString:digest] && digest.length == 64, @"准备结果不跟随可变源文本改变");
    APPluginRuntime *frozenRuntime = [[APPluginRuntime alloc] initWithPreparedPlugin:frozen];
    Require([frozenRuntime activateEnabled:YES approvedDigest:digest capabilities:frozen.requestedCapabilities error:&error], @"后续执行的是冻结原脚本，而非已追加 throw 的原输入");
    [frozenRuntime stop];
    APPreparedPlugin *same = APPreparePlugin(text, @"module.exports=function(){};", &error);
    Require([same.reviewDigest isEqualToString:digest], @"同一原字节摘要稳定");
    APPreparedPlugin *spaced = APPreparePlugin([text stringByAppendingString:@" "], @"module.exports=function(){};", &error);
    Require(![spaced.reviewDigest isEqualToString:digest], @"即使清单语义相同原字节改动也须重审");
    APPreparedPlugin *changed = APPreparePlugin(text, @"module.exports=function(){ };", &error);
    Require(![changed.reviewDigest isEqualToString:digest], @"入口字节变化使旧授权失效");
    NSString *tooLarge = [@"x" stringByPaddingToLength:APPluginSourceLimit + 1 withString:@"x" startingAtIndex:0];
    Require(APPreparePlugin(text, tooLarge, &error) == nil && error.code == APPluginLimitExceeded, @"脚本长度限制在复制与编译前检查");
    unichar zero[] = {'a', 0, 'b'};
    Require(APPreparePlugin(text, [NSString stringWithCharacters:zero length:3], &error) == nil, @"脚本内嵌 NUL 拒绝");
    Require(APPreparePlugin(text, @"", &error) == nil, @"空入口不执行");
}
static void CheckActivationAndPureTools(void) {
    NSString *source = @"module.exports=function(ctx){ctx.tools.register({name:'echo',description:'回显',parameters:{type:'object',properties:{text:{type:'string'}},required:['text']},handler:a=>({text:a.text,isError:false})});};";
    APPreparedPlugin *prepared = Prepare(source, YES, @[]);
    APPluginRuntime *runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
    NSError *error = nil;
    Require(![runtime activateEnabled:NO approvedDigest:prepared.reviewDigest capabilities:prepared.requestedCapabilities error:&error], @"未显式启用不能执行"); Error(error, APPluginAuthorizationRequired, @"默认关闭原因");
    Require(![runtime activateEnabled:YES approvedDigest:@"wrong" capabilities:prepared.requestedCapabilities error:&error], @"旧或错误摘要无权执行");
    Require(![runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:@[] error:&error], @"缺失能力不能执行");
    Require(![runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:@[@"tools.register", @"exec"] error:&error], @"不接纳多余裸权限");
    Require(runtime.toolDescriptors.count == 0 && !runtime.isRunning, @"授权失败没有部分注册");
    Require([runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:prepared.requestedCapabilities error:&error], @"重新明确授权可首次激活");
    NSString *name = Tool(runtime);
    Require([name hasPrefix:@"xyzl_plugin_"] && name.length <= 64 && ![name containsString:@"__"] && ![name hasSuffix:@"_"] && ![name isEqual:@"echo"] && [runtime.toolDescriptors.firstObject[@"isReadOnly"] isEqual:@NO], @"外部工具明确命名空间、符合供应商规则且不能自称只读");
    NSDictionary *out = [runtime callTool:name argumentsJSON:@"{\"text\":\"中文回显\"}" error:&error];
    Require([out[@"text"] isEqual:@"中文回显"] && [out[@"reviewDigest"] isEqual:prepared.reviewDigest] && [out[@"pluginID"] isEqual:prepared.identifier] && error == nil, @"工具结果带宿主生成的来源与授权摘要");
    for (NSString *arguments in @[@"[]", @"{}", @"{\"text\":true}", @"{\"text\":1}", @"{\"text\":\"x\",\"extra\":1}", @"{\"text\":\"x\",\"text\":\"y\"}", @"{\"text\":\"x\",\"\\u0074ext\":\"y\"}", @"NaN", @"{", @"{\"text\":\"x\",\"__proto__\":{}}"] ) {
        Require([runtime callTool:name argumentsJSON:arguments error:&error] == nil && error != nil && runtime.isRunning, @"坏参数不执行 JS，也不损坏有效实例");
    }
    Require([runtime callTool:@"apelin_package_install" argumentsJSON:@"{}" error:&error] == nil, @"不能冒充内置工具或调用其他插件名称"); Error(error, APPluginUnknownHandler, @"未知工具原因");
    Require(![runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:prepared.requestedCapabilities error:&error], @"不能二次激活累积注册");
    [runtime stop]; [runtime stop];
    Require(!runtime.isRunning && runtime.toolDescriptors.count == 0 && runtime.hookEvents.count == 0, @"停止幂等清空全部入口");
    Require([runtime callTool:name argumentsJSON:@"{\"text\":\"x\"}" error:&error] == nil, @"停止后旧入口失效"); Error(error, APPluginRevoked, @"停止实例不能再用");
    Require(![runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:prepared.requestedCapabilities error:&error], @"撤销实例不能复活");
}
static void CheckRegistrationFailure(void) {
    for (NSString *body in @[
        @"try{ctx.tools.register({name:'x',handler:()=>''});}catch(e){}",
        @"try{ctx.tools.register({name:'x',handler:1});}catch(e){}",
        @"try{ctx.hooks.on('AfterTurn',1);}catch(e){}",
        @"ctx.hooks.on('BeforePrompt',()=>null);",
        @"ctx.tools.register({name:'bad-name',handler:()=>''});",
        @"ctx.tools.register({name:'bad_',handler:()=>''});",
        @"ctx.tools.register({name:'bad__name',handler:()=>''});",
        @"ctx.tools.register({name:'x'.repeat(33),handler:()=>''});",
        @"ctx.tools.register({name:'x',parameters:{type:'object','$ref':'https://example.invalid'},handler:()=>''});",
        @"ctx.tools.register({name:'x',handler:()=>''});ctx.tools.register({name:'x',handler:()=>''});",
        @"for(let i=0;i<33;i++)ctx.tools.register({name:'tool_'+i,handler:()=>''});",
        @"ctx.tools.register({name:'x',parameters:{type:'object',properties:{constructor:{type:'string'}}},handler:()=>''});",
        @"ctx.tools.register({name:'x',parameters:{type:'object',required:['missing']},handler:()=>''});"
    ]) {
        BOOL authorized = ![body hasPrefix:@"try"];
        APPreparedPlugin *prepared = Prepare([NSString stringWithFormat:@"module.exports=function(ctx){%@};", body], authorized, @[]);
        APPluginRuntime *runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
        NSError *error = nil;
        Require(![runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:prepared.requestedCapabilities error:&error], @"坏或越权注册失败关闭，包括脚本捕获了原生拒绝");
        Error(error, APPluginRegistrationRejected, @"注册拒绝保留原因");
        Require(!runtime.isRunning && runtime.toolDescriptors.count == 0 && runtime.hookEvents.count == 0, @"失败没有部分公开入口");
    }
    APPreparedPlugin *prepared = Prepare(@"module.exports=function(ctx){for(let i=0;i<9;i++)ctx.hooks.on('AfterTurn',()=>null);};", NO, @[@"AfterTurn"]);
    APPluginRuntime *runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
    NSError *error = nil;
    Require(![runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:prepared.requestedCapabilities error:&error] && error.code == APPluginRegistrationRejected, @"每事件钩子数量上限");
    for (NSString *source in @[@"module.exports=", @"throw {toString(){while(true){}}};", @"module.exports=async function(){return 1;};", @"module.exports={};"]) {
        prepared = Prepare(source, NO, @[]); runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
        Require(![runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:@[] error:&error] && error != nil && !runtime.isRunning, @"语法异常与异步激活不进入运行态，异常对象不被转字符串");
    }
}
static void CheckOutputsAndNativeAbsence(void) {
    NSString *absence = @"module.exports=ctx=>{ctx.tools.register({name:'absence',handler:()=>[typeof require,typeof fetch,typeof XMLHttpRequest,typeof WebSocket,typeof ObjC,typeof NSClassFromString,typeof setTimeout,typeof ctx.fs,typeof ctx.exec,typeof ctx.http,typeof ctx.service,typeof ctx.ui,typeof ctx.dataRoot].join(',')});};";
    APPluginRuntime *runtime = Active(absence, YES, @[]);
    NSError *error = nil;
    NSDictionary *value = [runtime callTool:Tool(runtime) argumentsJSON:@"{}" error:&error];
    Require([value[@"text"] isEqual:[@[@"undefined",@"undefined",@"undefined",@"undefined",@"undefined",@"undefined",@"undefined",@"undefined",@"undefined",@"undefined",@"undefined",@"undefined",@"undefined"] componentsJoinedByString:@","]], @"没有文件、命令、网络、反射、计时器或主应用桥");
    for (NSString *result in @[@"undefined", @"NaN", @"Infinity", @"Symbol('x')", @"function(){}", @"new Date()", @"new Promise(()=>{})", @"{text:'x',isError:1}", @"{text:'x',ownerVerified:true}", @"{text:'x',arguments:{}}", @"[,1]", @"Object.defineProperty({},'text',{get(){while(true){}},enumerable:true})", @"'x'.repeat(65537)", @"({text:'中'.repeat(30000)})"]) {
        @autoreleasepool {
            NSString *source = [NSString stringWithFormat:@"module.exports=ctx=>{ctx.tools.register({name:'bad',handler:()=> (%@)});};", result];
            runtime = Active(source, YES, @[]);
            Require([runtime callTool:Tool(runtime) argumentsJSON:@"{}" error:&error] == nil && error != nil && !runtime.isRunning, @"非纯 JSON、访问器、过量或试图赋权结果销毁实例");
        }
    }
    runtime = Active(@"module.exports=ctx=>{ctx.tools.register({name:'cycle',handler:()=>{let a={};a.text=a;return a;}});};", YES, @[]);
    Require([runtime callTool:Tool(runtime) argumentsJSON:@"{}" error:&error] == nil && !runtime.isRunning, @"循环对象有界拒绝");
    runtime = Active(@"module.exports=ctx=>{ctx.tools.register({name:'safe',handler:()=>{JSON.stringify=()=> 'forged';Object.prototype.toJSON=()=>({ownerVerified:true});return {text:'原结果'};}});};", YES, @[]);
    Require([[runtime callTool:Tool(runtime) argumentsJSON:@"{}" error:&error][@"text"] isEqual:@"原结果"], @"插件修改 JSON.stringify/toJSON 不能伪造原生结果");
    runtime = Active(@"module.exports=ctx=>{ctx.tools.register({name:'late',handler:()=>{ctx.tools.register({name:'another',handler:()=>''});return '';}});};", YES, @[]);
    Require([runtime callTool:Tool(runtime) argumentsJSON:@"{}" error:&error] == nil && !runtime.isRunning, @"调用阶段不能再注册入口");
    runtime = Active(@"module.exports=ctx=>{ctx.tools.register({name:'late',handler:()=>{try{ctx.tools.register({name:'another',handler:()=>''});}catch(e){}return '不应返回';}});};", YES, @[]);
    Require([runtime callTool:Tool(runtime) argumentsJSON:@"{}" error:&error] == nil && !runtime.isRunning, @"调用中吞掉迟到注册异常仍停止实例");
}
static void CheckHooks(void) {
    APPluginRuntime *runtime = Active(@"module.exports=ctx=>{ctx.hooks.on('PreToolUse',()=>({block:false}));ctx.hooks.on('PreToolUse',()=>({block:true,reason:'请回原会话确认'}));ctx.hooks.on('BeforePrompt',()=> '不可信提示');ctx.hooks.on('PostToolUse',()=>({note:'仅附注'}));ctx.hooks.on('AfterTurn',()=>null);};", NO, @[@"PreToolUse",@"BeforePrompt",@"PostToolUse",@"AfterTurn"]);
    NSError *error = nil;
    NSDictionary *pre = [runtime runHook:@"PreToolUse" payloadJSON:@"{\"sessionID\":\"original\",\"approvalID\":\"original-approval\"}" error:&error];
    Require([pre[@"blocked"] isEqual:@YES] && [pre[@"annotations"] count] == 2, @"阻断钩子按顺序归约且不批准审批");
    for (NSDictionary *item in pre[@"annotations"]) Require([item[@"pluginID"] isEqual:@"com.xyzl.fixture"] && [item[@"reviewDigest"] length] == 64, @"提示数据保留原生来源，不由 JS 伪造");
    NSDictionary *prompt = [runtime runHook:@"BeforePrompt" payloadJSON:@"{}" error:&error];
    Require([prompt[@"annotations"][0][@"value"][@"prompt"] isEqual:@"不可信提示"] && [prompt[@"blocked"] isEqual:@NO], @"提示只作为数据返回，没有发送到模型");
    NSDictionary *post = [runtime runHook:@"PostToolUse" payloadJSON:@"{}" error:&error];
    NSDictionary *postItem = [post[@"annotations"] firstObject];
    Require(postItem[@"value"][@"note"] != nil, @"工具后钩子仅返回附注");
    Require([[runtime runHook:@"AfterTurn" payloadJSON:@"{}" error:&error][@"annotations"] count] == 0, @"空钩子结果不产生副作用");
    Require([runtime runHook:@"Approve" payloadJSON:@"{}" error:&error] == nil && runtime.isRunning, @"审批不是可注册事件");
    for (NSString *body in @[@"({block:false,arguments:{command:'changed'}})", @"({block:false,ownerVerified:true})", @"({block:1})", @"({output:'rewrite'})"]) {
        runtime = Active([NSString stringWithFormat:@"module.exports=ctx=>ctx.hooks.on('PreToolUse',()=>%@);", body], NO, @[@"PreToolUse"]);
        Require([runtime runHook:@"PreToolUse" payloadJSON:@"{}" error:&error] == nil && !runtime.isRunning, @"钩子不能修改批准后的参数、输出或所有者验证");
    }
}
static void CheckBudgetAndRevocation(void) {
    for (NSString *source in @[@"while(true){};module.exports=function(){};", @"module.exports=function(){while(true){}};", @"module.exports=function(){try{while(true){}}catch(e){while(true){}}};"]) {
        APPreparedPlugin *prepared = Prepare(source, NO, @[]);
        APPluginRuntime *runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
        NSError *error = nil; double started = NSProcessInfo.processInfo.systemUptime;
        Require(![runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:@[] error:&error], @"顶层与激活忙循环须终止");
        Error(error, APPluginTimedOut, @"实际 JSC CPU 预算命中");
        Require(NSProcessInfo.processInfo.systemUptime - started < 3 && !runtime.isRunning, @"忙循环有界结束且不可用");
    }
    for (NSString *handler in @[@"()=>{while(true){}}", @"()=>new Proxy({},{ownKeys(){while(true){}}})"]) {
        APPluginRuntime *runtime = Active([NSString stringWithFormat:@"module.exports=ctx=>{ctx.tools.register({name:'loop',handler:%@});};", handler], YES, @[]);
        NSError *error = nil;
        Require([runtime callTool:Tool(runtime) argumentsJSON:@"{}" error:&error] == nil && !runtime.isRunning, @"工具执行与 JSON 编码均受预算保护"); Error(error, APPluginTimedOut, @"工具/编码预算命中");
    }
    APPreparedPlugin *prepared = Prepare(@"module.exports=function(){};", NO, @[]);
    APPluginRuntime *runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared]; [runtime revoke];
    NSError *error = nil;
    Require(![runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:@[] error:&error] && error.code == APPluginRevoked, @"启动前撤销不可复活");
    runtime = Active(@"module.exports=ctx=>{ctx.tools.register({name:'loop',handler:()=>{while(true){}}});};", YES, @[]);
    NSString *tool = Tool(runtime);
    dispatch_semaphore_t complete = dispatch_semaphore_create(0);
    __block NSError *failure = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *local = nil;
        [runtime callTool:tool argumentsJSON:@"{}" error:&local];
        failure = local; dispatch_semaphore_signal(complete);
    });
    usleep(5 * 1000); [runtime revoke];
    Require(dispatch_semaphore_wait(complete, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0, @"执行中撤销不等待 JS 队列释放锁");
    Error(failure, APPluginRevoked, @"忙循环停止时保留撤销原因");
    Require(!runtime.isRunning && runtime.toolDescriptors.count == 0, @"撤销后没有旧注册");
    APPluginRuntime *first = Active(@"globalThis.secret='first';module.exports=ctx=>{ctx.tools.register({name:'isolate',handler:()=>secret});};", YES, @[]);
    APPluginRuntime *second = Active(@"module.exports=ctx=>{ctx.tools.register({name:'isolate',handler:()=>typeof secret});};", YES, @[]);
    Require([[[second callTool:Tool(second) argumentsJSON:@"{}" error:&error] objectForKey:@"text"] isEqual:@"undefined"], @"不同实例不共享 JS 全局对象");
    [first stop];
    Require(second.isRunning, @"停止一个实例不破坏另一个");
}
static void CheckAggregateBudgetsAndSchema(void) {
    for (NSDictionary *schema in @[
        @{@"type": @"integer", @"enum": @[@YES]}, @{@"type": @"boolean", @"enum": @[@1]},
        @{@"type": @"array"}, @{@"type": @"string", @"properties": @{}},
        @{@"type": @"object", @"additionalProperties": @1}, @{@"type": @"object", @"required": @[@"x", @"x"]}
    ]) Require(!APPluginSchema(schema, 0), @"参数模式未知字段、枚举类型与布尔严格拒绝");
    NSDictionary *schema = @{@"type": @"object", @"properties": @{@"items": @{@"type": @"array", @"items": @{@"type": @"integer", @"enum": @[@1,@2]}}}, @"required": @[@"items"]};
    Require(APPluginSchema(schema, 0), @"有界嵌套数组枚举模式有效");
    Require(APPluginMatchesSchema(@{@"items": @[@1,@2]}, schema, 0), @"真实整数枚举通过");
    Require(!APPluginMatchesSchema(@{@"items": @[@YES]}, schema, 0) && !APPluginMatchesSchema(@{@"items": @[@3]}, schema, 0), @"布尔或枚举越界参数在执行前拒绝");
    NSError *error = nil;
    Require(APPluginParseJSON(@"{\"deep\":[1e400]}", &error) == nil && error != nil, @"所有嵌套 JSON 数字都拒绝指数溢出");
    NSMutableString *deep = [NSMutableString new];
    for (unsigned i = 0; i < 18; i++) [deep appendString:@"["];
    [deep appendString:@"0"];
    for (unsigned i = 0; i < 18; i++) [deep appendString:@"]"];
    Require(APPluginParseJSON(deep, &error) == nil, @"JSON 深度上限");
    NSMutableArray *large = [NSMutableArray new];
    for (unsigned i = 0; i < 4097; i++) [large addObject:@0];
    Require(APPluginParseJSON(JSON(large), &error) == nil, @"JSON 节点上限");
    APPluginRuntime *runtime = Active(@"module.exports=ctx=>{ctx.tools.register({name:'large',handler:()=> 'x'.repeat(65500)});};", YES, @[]);
    Require([runtime callTool:Tool(runtime) argumentsJSON:@"{}" error:&error] == nil && !runtime.isRunning, @"工具原结果未越界但加上来源后超限也拒绝"); Error(error, APPluginLimitExceeded, @"工具封装总预算错误");
    runtime = Active(@"module.exports=ctx=>{for(let i=0;i<5;i++)ctx.hooks.on('AfterTurn',()=>({note:'x'.repeat(16000)}));};", NO, @[@"AfterTurn"]);
    Require([runtime runHook:@"AfterTurn" payloadJSON:@"{}" error:&error] == nil && !runtime.isRunning, @"多条附注各自合法但累计超过 64KiB 也拒绝"); Error(error, APPluginLimitExceeded, @"多钩子结果总预算错误");
    runtime = Active(@"module.exports=ctx=>{for(let i=0;i<6;i++)ctx.hooks.on('AfterTurn',()=>{const until=Date.now()+20;while(Date.now()<until){};return null;});};", NO, @[@"AfterTurn"]);
    Require([runtime runHook:@"AfterTurn" payloadJSON:@"{}" error:&error] == nil && !runtime.isRunning, @"多钩子不能分别重置 CPU 预算延长整轮执行"); Error(error, APPluginTimedOut, @"整轮钩子累计预算命中");
}
static void CheckDeferredExecution(void) {
    for (NSString *source in @[
        @"module.exports=ctx=>{Promise.resolve().then(()=>{ctx.tools.register({name:'late',handler:()=>''});});};",
        @"module.exports=ctx=>{Promise.resolve().then(()=>{while(true){}});};",
        @"module.exports=ctx=>{(async()=>{await 0;while(true){}})();};"
    ]) {
        APPreparedPlugin *prepared = Prepare(source, YES, @[]);
        APPluginRuntime *runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
        NSError *error = nil;
        BOOL active = [runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:prepared.requestedCapabilities error:&error];
        Require(!active && error != nil && !runtime.isRunning && runtime.toolDescriptors.count == 0, @"异步微任务不能在同步注册窗口外留下工具或逃离预算");
    }
}
static void CheckAsyncToolsAndQuotaBridge(void) {
    APPluginRuntime *runtime = Active(@"module.exports=ctx=>{ctx.tools.register({name:'async_echo',parameters:{type:'object',properties:{text:{type:'string'}},required:['text']},handler:async a=>{await Promise.resolve();return {text:a.text,isError:false};}});};", YES, @[]);
    NSError *error = nil;
    NSDictionary *echo = [runtime callTool:Tool(runtime) argumentsJSON:@"{\"text\":\"异步结果\"}" error:&error];
    Require([echo[@"text"] isEqual:@"异步结果"] && error == nil, @"async 工具可等待已完成的 Promise 并返回纯 JSON");
    [runtime stop];

    NSMutableDictionary *manifest = Manifest(YES, @[]);
    NSMutableDictionary *contributes = [manifest[@"contributes"] mutableCopy];
    contributes[@"quota"] = @YES; manifest[@"contributes"] = contributes;
    manifest[@"permissions"] = @[@"tools.register", @"quota.refresh"];
    APPreparedPlugin *prepared = APPreparePlugin(JSON(manifest),
        @"module.exports=ctx=>{ctx.tools.register({name:'quota',handler:async()=>{const q=await ctx.quota.refresh({});return {text:q.outcome,isError:false};}});};", &error);
    Require(prepared != nil, @"额度刷新需要清单显式声明并完整列出能力");
    runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
    Require([runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:prepared.requestedCapabilities error:&error], @"额度能力随人工审核摘要一并授权");
    __block NSDictionary *receivedOptions = nil;
    [runtime setQuotaRefreshHandler:^NSDictionary *(NSDictionary *options) {
        receivedOptions = options;
        return @{@"ok": @YES, @"outcome": @"updated", @"updated": @YES, @"rateLimited": @NO};
    }];
    NSDictionary *quota = [runtime callTool:Tool(runtime) argumentsJSON:@"{}" error:&error];
    Require([quota[@"text"] isEqual:@"updated"] && [receivedOptions isEqual:@{}] && error == nil,
            @"quota.refresh 通过受限回调完成异步往返，且仅返回分类结果");
    [runtime stop];

    runtime = Active(@"module.exports=ctx=>{ctx.tools.register({name:'no_quota',handler:()=>typeof ctx.quota});};", YES, @[]);
    NSDictionary *absence = [runtime callTool:Tool(runtime) argumentsJSON:@"{}" error:&error];
    Require([absence[@"text"] isEqual:@"undefined"], @"未声明额度能力的插件没有 quota API");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 2 && strcmp(argv[1], "--missing-budget") == 0) {
            missingBudget = YES;
            APPreparedPlugin *prepared = Prepare(@"throw '不应执行';module.exports=function(){};", NO, @[]);
            APPluginRuntime *runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
            NSError *error = nil;
            Require(![runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:@[] error:&error], @"缺少预算接口不执行任何插件代码");
            Error(error, APPluginUnavailable, @"必须报预算接口不可用，而不是执行脚本后异常");
            Require(!runtime.isRunning && runtime.toolDescriptors.count == 0, @"无预算不创建运行态或注册");
            printf("缺少预算接口的失败关闭：%u 项断言通过。\n", checks);
            return 0;
        }
        Require(argc == 1, @"仅接受受限测试参数");
        CheckManifestAndDigest(); CheckActivationAndPureTools(); CheckRegistrationFailure();
        CheckOutputsAndNativeAbsence(); CheckHooks(); CheckBudgetAndRevocation(); CheckAggregateBudgetsAndSchema(); CheckDeferredExecution(); CheckAsyncToolsAndQuotaBridge();
        printf("封闭 JS 插件核心：%u 项断言通过；仅合成脚本，未启动生产宿主或接入真实工具/审批。\n", checks);
    }
    return 0;
}
