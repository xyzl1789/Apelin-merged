// 复用现有身份、spawn 与资源限额替身，新增认证反向服务与长寿命场景；不代表 OS 沙箱验收。
#define main APPluginBaselineHostMain
#import "host_core.m"
#undef main
#import <objc/runtime.h>
@interface APPluginRuntime (Host108Diagnostics)
- (BOOL)ap_fixtureActivate:(BOOL)enabled digest:(NSString *)digest capabilities:(NSArray<NSString *> *)capabilities error:(NSError **)error;
@end
@implementation APPluginRuntime (Host108Diagnostics)
- (BOOL)ap_fixtureActivate:(BOOL)enabled digest:(NSString *)digest capabilities:(NSArray<NSString *> *)capabilities error:(NSError **)error {
    NSError *failure = nil;
    BOOL result = [self ap_fixtureActivate:enabled digest:digest capabilities:capabilities error:&failure];
    if (error) *error = failure;
    if (!result) fprintf(stderr, "合成激活失败：%ld；%s\n", (long)failure.code, failure.localizedDescription.UTF8String);
    return result;
}
@end
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "--plugin-host")) {
            method_exchangeImplementations(class_getInstanceMethod(APPluginRuntime.class, @selector(activateEnabled:approvedDigest:capabilities:error:)),
                                           class_getInstanceMethod(APPluginRuntime.class, @selector(ap_fixtureActivate:digest:capabilities:error:)));
            return APPluginBaselineHostMain(argc, argv);
        }
        Require(argc == 2, @"只接项目内本次合成目录");
        NSURL *root = [NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        Require([NSFileManager.defaultManager createDirectoryAtURL:root withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:nil], @"创建合成存储根");
        diagnosticFile = [root.path stringByAppendingPathComponent:@"child.log"];
        NSError *error = nil;
        APPluginStore *store = [[APPluginStore alloc] initWithDataRootURL:root createIfMissing:YES error:&error];
        Require(store && !error, @"构造合成存储");
        NSDictionary *manifest = @{@"schemaVersion":@1,@"id":@"com.xyzl.fixture",@"name":@"持续宿主",@"version":@"1.0.8",
            @"capabilities":@[@"native"], @"settings":@[@{@"key":@"title",@"type":@"string",@"title":@"标题",@"default":@"默认"}],
            @"contributes":@{@"tools":@YES,@"backgroundService":@YES}};
        NSString *source = @"module.exports=async ctx=>{let n=0,e=0,title=ctx.config.get('title');ctx.config.onChange(c=>title=c.title);ctx.tools.register({name:'state',handler:async()=>{await new Promise(r=>setTimeout(r,12));return JSON.stringify({count:n,event:e,title:title});}});if(!(await ctx.native.requestGrant()))throw 1;await ctx.native.tree({depth:1});await ctx.native.subscribe({id:'native-event',kind:'notification',name:'fixture'},p=>e+=p.count);setInterval(()=>n++,10);console.info('已激活');};";
        APPreparedPlugin *prepared = APPreparePlugin(Text(manifest), source, &error);
        Require(prepared && [store installPreparedPlugin:prepared replacing:nil error:&error], @"固定上游原字节安装合成插件");
        APPluginRecord *record = Authorize(store);
        APPluginHostClient *client = [[APPluginHostClient alloc] initWithStore:store record:record];
        __block NSUInteger nativeCalls = 0, logCalls = 0; __block BOOL deliver = NO;
        [client setNativeRequestHandler:^id(NSString *operation, NSDictionary *payload) {
            nativeCalls++; Require(!payload[@"pluginID"] && !payload[@"instanceID"] && !payload[@"reviewDigest"], @"反向帧没有自述身份");
            if ([operation isEqual:@"requestGrant"]) return @YES;
            if ([operation isEqual:@"events"]) { if (!deliver) return @{@"events":@[]}; deliver=NO; return @{@"events":@[@{@"id":@"native-event",@"payload":@{@"count":@7}}]}; }
            return @{@"ok":@YES};
        }];
        [client setConfigurationRequestHandler:^id(NSString *operation, NSDictionary *payload) { return [operation isEqual:@"all"] && [payload isEqual:@{}] ? @{@"title":@"父配置"} : nil; }];
        [client setLogHandler:^BOOL(NSString *level, NSString *message) { logCalls++; return [level isEqual:@"info"] && message.length > 0; }];
        uint64_t start = APPluginMonotonicNS();
        BOOL started = [client start:&error];
        if (!started) fprintf(stderr, "激活诊断：%s；原生%lu；日志%lu\n", error.localizedDescription.UTF8String, (unsigned long)nativeCalls, (unsigned long)logCalls);
        Require(started && !error && nativeCalls >= 3 && logCalls == 1, @"等待Loaded期间处理真实父子认证native/config/log服务无死锁");
        Require(!client.isRevoked, @"启动成功永久撤销位为false");
        // 故意不发请求超过旧十秒空闲；随后持续跨过旧三十秒总寿命。
        usleep(11000000);
        Require([client validateRunning:&error] && !error, @"无条件十秒闲置寿命已去掉");
        deliver=YES;
        NSDictionary *tick = APPluginDecodeJSON([[client tick:&error] dataUsingEncoding:NSUTF8StringEncoding]);
        Require([tick[@"events"] isEqual:@1] && [tick[@"timers"] unsignedIntegerValue] >= 1, @"认证tick实际投递父native事件和到期计时");
        while (APPluginMonotonicNS() - start < 31000000000ull) { usleep(400000); Require([client tick:&error] && !error, @"每个有界心跳持续推进而不重启宿主"); }
        Require([client validateRunning:&error] && !error && spawns == 1, @"超过旧三十秒总寿命仍为原始子实例");
        Require([client configurationChangedJSON:@"{\"title\":\"新父配置\"}" error:&error] && !error, @"配置更新经认证帧进入原实例");
        NSDictionary *result = APPluginDecodeJSON([[client callTool:client.toolDescriptors.firstObject[@"name"] argumentsJSON:@"{}" error:&error] dataUsingEncoding:NSUTF8StringEncoding]);
        NSDictionary *state = APPluginParseJSON(result[@"text"], &error);
        Require([state[@"event"] isEqual:@7] && [state[@"title"] isEqual:@"新父配置"] && [state[@"count"] unsignedIntegerValue] > 1, @"持续计时事件和配置实际改变同一JS实例");
        [client revoke]; Require(client.isRevoked && ![client tick:&error], @"永久原子撤销立即挡住心跳");
        Require([client stop:nil], @"持续实例可回收"); Reaped();
        client = [[APPluginHostClient alloc] initWithStore:store record:record];
        Require(![client start:&error] && client.isRevoked, @"无native处理器在activate失败关闭不公开部分工具"); Require([client stop:nil], @"无处理器失败回收"); Reaped();
        client = [[APPluginHostClient alloc] initWithStore:store record:record];
        __weak APPluginHostClient *weakClient = client; __block BOOL lateMutation = NO;
        [client setNativeRequestHandler:^id(NSString *operation, NSDictionary *payload) {
            (void)payload; if ([operation isEqual:@"requestGrant"]) return @YES;
            usleep(3000000); if (!weakClient.isRevoked) lateMutation=YES; return @{};
        }];
        uint64_t began = APPluginMonotonicNS();
        Require(![client start:&error] && client.isRevoked && APPluginMonotonicNS()-began < 3000000000ull, @"单次父服务有硬墙钟上限不等慢闭包");
        usleep(1200000); Require(!lateMutation, @"迟到闭包可凭无锁永久位拒绝变更"); Require([client stop:nil], @"超时宿主确认回收"); Reaped();
        client = [[APPluginHostClient alloc] initWithStore:store record:record];
        [client setNativeRequestHandler:^id(NSString *operation, NSDictionary *payload) {
            (void)payload; if ([operation isEqual:@"requestGrant"]) return @YES;
            Require([store disableRecord:record error:nil], @"反向服务期间撤销真实授权修订"); return @{};
        }];
        Require(![client start:&error] && client.isRevoked, @"服务后再次validateRecord丢弃已撤销回包和Loaded"); Require([client stop:nil], @"撤销场景回收"); Reaped();
        printf("上游认证持续宿主：%u 项断言通过；真实 peer/帧，资源限额使用显式测试替身。\n", checks);
        return 0;
    }
}
