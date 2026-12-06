// 仅在签名合成夹具执行；不访问真实插件、屏幕或用户配置。
#import "../../Apelin/Plugins/Runtime/APPluginInternal.h"
#import <unistd.h>
#import <time.h>
static void SpendTrustedCPU(uint64_t nanoseconds) {
    struct timespec now; clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now);
    uint64_t started = (uint64_t)now.tv_sec * NSEC_PER_SEC + (uint64_t)now.tv_nsec;
    do { clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now); }
    while ((uint64_t)now.tv_sec * NSEC_PER_SEC + (uint64_t)now.tv_nsec - started < nanoseconds);
}
static unsigned checks;
static void Check(BOOL value, NSString *message) { checks++; if (!value) { fprintf(stderr, "上游运行时回归失败：%s\n", message.UTF8String); exit(1); } }
static NSString *JSON(id value) { NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingFragmentsAllowed error:nil]; return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil; }
static NSDictionary *Manifest(void) {
    return @{@"schemaVersion": @1, @"id": @"com.xyzl.runtime108", @"name": @"运行时夹具", @"version": @"1.0.8", @"icon": @"pawprint",
        @"settings": @[@{@"key": @"title", @"type": @"string", @"title": @"标题", @"default": @"默认"},
                        @{@"key": @"enabled", @"type": @"boolean", @"title": @"开关", @"default": @NO},
                        @{@"key": @"amount", @"type": @"number", @"title": @"数值", @"default": @1},
                        @{@"key": @"mode", @"type": @"select", @"title": @"模式", @"default": @"one", @"options": @[@{@"value": @"one", @"label": @"一"}]}],
        @"capabilities": @[@"native"], @"contributes": @{@"tools": @YES, @"hooks": @[@"BeforePrompt"], @"backgroundService": @YES, @"petActions": @YES, @"ui": @YES}};
}
static APPreparedPlugin *Prepared(NSDictionary *manifest, NSString *source) { NSError *error = nil; APPreparedPlugin *p = APPreparePlugin(JSON(manifest), source, &error); Check(p && !error, @"固定上游字段清单可准备"); return p; }
static BOOL Activate(APPluginRuntime *runtime, APPreparedPlugin *prepared, NSError **error) { return [runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:prepared.requestedCapabilities error:error]; }
int main(void) { @autoreleasepool {
    NSError *error = nil;
    NSDictionary *manifest = Manifest();
    NSString *source = @"module.exports=async function(ctx){let count=0,event=0,title=ctx.config.get('title');ctx.config.onChange(c=>{title=c.title;});ctx.tools.register({name:'state',handler:async()=>{await new Promise(r=>setTimeout(r,12));return JSON.stringify({count:count,event:event,title:title});}});ctx.tools.register({name:'eventwait',handler:()=>new Promise(r=>ctx.native.subscribe({id:'awaited',kind:'notification',name:'fixture'},p=>r({text:p.text}))) });ctx.hooks.on('BeforePrompt',async()=>{await new Promise(r=>ctx.service.setTimeout(r,12));return '异步钩子';});ctx.ui.onMessage(async(m,p)=>{await new Promise(r=>setTimeout(r,12));return {method:m,payload:p};});ctx.ui.sidebar.setItem({id:'counter',title:'计时',onTap:async()=>{await new Promise(r=>setTimeout(r,12));return '异步控件';}});ctx.pet.registerAction({id:'hello',title:'问好',handler:async()=>{await new Promise(r=>setTimeout(r,12));ctx.pet.showBubble('气泡',2);return {bubble:'动作'};}});ctx.service.setInterval(()=>count++,10);ctx.log.info('启动日志');console.warn('配置',ctx.config.all());if(!(await ctx.native.requestGrant()))throw 1;await ctx.native.subscribe({id:'counter',kind:'notification',name:'fixture'},p=>{event+=p.value;});};";
    APPreparedPlugin *prepared = Prepared(manifest, source);
    Check([prepared.requestedCapabilities containsObject:@"native"] && [prepared.requestedCapabilities containsObject:@"background.service"] && [prepared.requestedCapabilities containsObject:@"pet.actions"], @"上游能力规范为待审核集合");
    APPluginRuntime *runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
    Check(![runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:@[@"tools.register"] error:&error], @"旧能力集合不得取得新增能力");
    __block NSMutableArray *events = [NSMutableArray new]; __block NSUInteger natives = 0, logs = 0, pets = 0;
    [runtime setNativeRequestHandler:^id(NSString *operation, NSDictionary *payload) {
        natives++; Check(!payload[@"pluginID"] && !payload[@"reviewDigest"] && !payload[@"instanceID"], @"回调没有子进程提供的身份字段");
        if ([operation isEqual:@"requestGrant"]) return @YES;
        if ([operation isEqual:@"events"]) { NSArray *copy = events.copy; [events removeAllObjects]; return @{@"events":copy}; }
        if ([operation isEqual:@"subscribe"] && [payload[@"id"] isEqual:@"awaited"]) [events addObject:@{@"id":@"awaited",@"payload":@{@"text":@"事件解开等待"}}];
        return @{@"ok":@YES};
    }];
    [runtime setConfigurationRequestHandler:^id(NSString *operation, NSDictionary *payload) { Check([operation isEqual:@"all"] && [payload isEqual:@{}], @"配置读取只发 all 空对象"); return @{@"title":@"初值"}; }];
    [runtime setLogHandler:^BOOL(NSString *level, NSString *message) { logs++; return level.length && message.length; }];
    [runtime setPetRequestHandler:^id(NSString *operation, NSDictionary *payload) { pets++; Check([@[@"registerAction",@"showBubble"] containsObject:operation] && !payload[@"pluginID"], @"桌宠只接闭合操作无身份"); return @{@"ok":@YES}; }];
    Check(Activate(runtime, prepared, &error) && !error && logs == 2 && pets == 1 && natives > 0, @"异步激活期间可原生服务且日志配置桌宠独立往返");
    [events addObject:@{@"id":@"counter",@"payload":@{@"value":@3}}]; usleep(20000);
    NSDictionary *tick = [runtime tick:&error]; Check(tick && !error && [tick[@"events"] unsignedIntegerValue] == 1 && [tick[@"timers"] unsignedIntegerValue] >= 1, @"心跳驱动到期计时与订阅事件");
    NSString *name = nil, *waitName = nil; for (NSDictionary *d in runtime.toolDescriptors) { if ([d[@"localName"] isEqual:@"state"]) name=d[@"name"]; else waitName=d[@"name"]; }
    NSDictionary *tool = [runtime callTool:name argumentsJSON:@"{}" error:&error];
    NSDictionary *state = APPluginParseJSON(tool[@"text"], &error); Check([state[@"event"] isEqual:@3] && [state[@"title"] isEqual:@"初值"] && [state[@"count"] unsignedIntegerValue] >= 1, @"工具等待计时 Promise 并保留实例状态");
    NSDictionary *wait = [runtime callTool:waitName argumentsJSON:@"{}" error:&error]; Check([wait[@"text"] isEqual:@"事件解开等待"], @"异步等待也泵原生事件不死锁");
    Check([runtime configurationChangedJSON:@"{\"title\":\"新值\"}" error:&error] && !error, @"完整配置更新驱动同实例 onChange");
    Check(![runtime configurationChangedJSON:@"{\"enabled\":1}" error:&error] && runtime.isRunning, @"整数不得冒充布尔配置且不执行 JS");
    Check(![runtime configurationChangedJSON:@"{\"unknown\":1}" error:&error] && runtime.isRunning, @"未声明配置键拒绝");
    Check(![runtime configurationChangedJSON:@"{\"mode\":\"two\"}" error:&error] && runtime.isRunning, @"选择项越界拒绝");
    Check([runtime runHook:@"BeforePrompt" payloadJSON:@"{}" error:&error][@"annotations"] != nil && !error, @"钩子支持计时异步而不改变审批输出规则");
    Check([runtime runUIPanelMessage:@"echo" payloadJSON:@"{\"x\":1}" error:&error][@"result"] && !error, @"面板同预算等待异步结果");
    NSDictionary *snapshot = [runtime uiSnapshot:&error];
    NSDictionary *ui = [runtime runUIAction:@"sidebar" requestJSON:JSON(@{@"target":@"counter",@"revision":snapshot[@"revision"],@"input":@{}}) error:&error];
    Check([ui[@"response"][@"message"] isEqual:@"异步控件"] && !error, @"控件同预算等待计时结果");
    Check([[runtime invokePetAction:@"hello" error:&error][@"text"] isEqual:@"动作"] && pets == 2, @"桌宠动作异步气泡仍经独立父处理器");
    [runtime revoke]; Check(![runtime tick:&error] && !runtime.isRunning, @"撤销清理全部计时订阅 Promise 不可恢复"); [runtime stop];
    for (NSString *body in @[@"await ctx.native.tree({});", @"ctx.service.setTimeout(()=>{while(true){}},10);", @"ctx.service.setTimeout(async()=>{await Promise.resolve();while(true){}},10);"]) {
        NSString *script = [NSString stringWithFormat:@"module.exports=async ctx=>{%@};", body];
        prepared = Prepared(manifest, script); runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
        BOOL active = Activate(runtime, prepared, &error);
        if ([body hasPrefix:@"await"]) Check(!active && !runtime.isRunning, @"没有native handler时激活失败关闭");
        else { Check(active, @"计时忙循环在到期前可激活"); usleep(20000); Check(![runtime tick:&error] && error.code == APPluginTimedOut && !runtime.isRunning, @"计时及其微任务忙循环受JSC硬预算终止"); }
    }
    prepared = Prepared(manifest, @"module.exports=async ctx=>{await ctx.native.tree({pluginID:'forged'});};");
    runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared]; __block BOOL reached = NO;
    [runtime setNativeRequestHandler:^id(NSString *o, NSDictionary *p) { (void)o;(void)p;reached=YES;return @{}; }];
    Check(!Activate(runtime, prepared, &error) && !reached, @"子进程身份伪造在调用父闭包前拒绝");
    prepared = Prepared(manifest, @"module.exports=async ctx=>{await ctx.native.requestGrant();await ctx.quota.refresh({});console.info('父服务');ctx.pet.showBubble('父服务',2);};");
    runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared]; __block NSUInteger trustedCalls = 0;
    [runtime setConfigurationRequestHandler:^id(NSString *o, NSDictionary *p) { (void)o;(void)p; trustedCalls++; SpendTrustedCPU(70000000); return @{}; }];
    [runtime setNativeRequestHandler:^id(NSString *o, NSDictionary *p) { (void)o;(void)p; trustedCalls++; SpendTrustedCPU(70000000); return @YES; }];
    [runtime setQuotaRefreshHandler:^NSDictionary *(NSDictionary *p) { (void)p; trustedCalls++; SpendTrustedCPU(70000000); return @{}; }];
    [runtime setLogHandler:^BOOL(NSString *level, NSString *message) { (void)level;(void)message; trustedCalls++; SpendTrustedCPU(70000000); return YES; }];
    [runtime setPetRequestHandler:^id(NSString *o, NSDictionary *p) { (void)o;(void)p; trustedCalls++; SpendTrustedCPU(70000000); return @{}; }];
    Check(Activate(runtime, prepared, &error) && !error && trustedCalls == 5, @"五类受信父服务各耗70毫秒CPU不误计为JS预算");
    [runtime stop];
    prepared = Prepared(manifest, @"module.exports=async ctx=>{for(let i=0;i<10;i++){const end=Date.now()+20;while(Date.now()<end){}await ctx.native.tree({});}};");
    runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared]; __block NSUInteger budgetServices = 0;
    [runtime setNativeRequestHandler:^id(NSString *o, NSDictionary *p) { (void)o;(void)p; budgetServices++; return @{}; }];
    Check(!Activate(runtime, prepared, &error) && error.code == APPluginTimedOut && budgetServices > 0 && budgetServices < 10,
          @"跨父服务的JS消耗仍累计50毫秒而不是每次补满预算");
    NSDictionary *petManifest = @{@"schemaVersion":@1,@"id":@"com.xyzl.pet108",@"name":@"气泡边界",@"version":@"1.0.8",@"contributes":@{@"petActions":@YES}};
    NSArray *bubbles = @[@{@"count":@80,@"duration":@8,@"accepted":@YES}, @{@"count":@81,@"duration":@8,@"accepted":@NO},
                         @{@"count":@80,@"duration":@8.001,@"accepted":@NO}, @{@"count":@80,@"duration":@1.5,@"accepted":@YES}];
    for (NSDictionary *bubble in bubbles) {
        NSString *script = [NSString stringWithFormat:@"module.exports=ctx=>{ctx.pet.showBubble('🐈'.repeat(%@),%@);};", bubble[@"count"], bubble[@"duration"]];
        prepared = Prepared(petManifest, script); runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
        Check(![prepared.requestedCapabilities containsObject:@"native"], @"仅pet.actions气泡不隐式取得UIKit原生权限");
        [runtime setPetRequestHandler:^id(NSString *o, NSDictionary *p) {
            NSString *text = p[@"text"]; NSNumber *duration = p[@"duration"];
            return [o isEqual:@"showBubble"] && text.length <= 160 && CFGetTypeID((__bridge CFTypeRef)duration) != CFBooleanGetTypeID() &&
                duration.doubleValue >= 1.5 && duration.doubleValue <= 8 ? @{@"ok":@YES} : nil;
        }];
        BOOL accepted = Activate(runtime, prepared, &error);
        Check(accepted == [bubble[@"accepted"] boolValue] && (accepted ? error == nil : error.code == APPluginRegistrationRejected),
              @"emoji按UTF16及八秒边界经真实JS父拒绝不截断不假报成功");
        [runtime stop];
    }
    printf("上游 1.0.8 运行时：%u 项断言通过；仅签名合成夹具。\n", checks);
    return 0;
} }
