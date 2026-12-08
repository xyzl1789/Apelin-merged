// 合成目录、测试身份信任与资源限额替身不代表生产 OS 沙箱；内核 peer 与资源采样仍用真实接口。
#import "host_dependencies.h"
#undef APProcessSnapshotHasTrustedExecutable
#undef mkdtemp
#undef dlsym
#undef posix_spawn
#undef kill
#undef recv
#undef waitpid
#undef stat
#import "../../Apelin/Plugins/Host/APPluginHost.h"
#include <sys/socket.h>
#include <sysexits.h>

static unsigned checks, spawns, signals, samples;
static pid_t lastChild = -1;
static const char *mode = "happy";
static BOOL excessMemory, missingUsage, waitFailure;
pid_t APPluginTestWait(pid_t pid, int *status, int options) {
    if (waitFailure && pid == lastChild) { errno = EACCES; return -1; }
    return waitpid(pid, status, options);
}
static NSString *diagnosticFile;
static BOOL childMode;
static APPluginStore *mutationStore;
static APPluginRecord *mutationRecord;
static BOOL mutationApplied;
ssize_t APPluginTestReceive(int fd, void *bytes, size_t length, int flags) {
    ssize_t count = recv(fd, bytes, length, flags);
    if (!childMode && mutationStore && count == APPluginFrameHeaderSize && !memcmp(bytes, "APLG", 4) && ((uint8_t *)bytes)[5] == APPluginResult) {
        NSError *error = nil;
        mutationApplied = [mutationStore disableRecord:mutationRecord error:&error] && !error;
        mutationStore = nil; mutationRecord = nil;
    }
    return count;
}
static void Require(BOOL value, NSString *message) {
    checks++;
    if (!value) { fprintf(stderr, "插件宿主回归失败：%s\n", message.UTF8String); exit(1); }
}
bool APPluginTestTrusted(const APProcessSnapshot *p) {
    // 临时二进制是 mobile 所有；仅测试对象用此替身，生产对象已另行严格编译。
    return p && p->executableOwner == getuid() && S_ISREG(p->executableMode) && !(p->executableMode & 022);
}
static unsigned hostMetadataFault;
int APPluginTestHostStat(const char *path, struct stat *metadata) {
    int result = stat(path, metadata);
    if (result) return result;
    APProcessSnapshot own;
    Require(APProcessSnapshotRead(getpid(), &own) && APProcessExecutable(&own) &&
            !strcmp(path, APProcessExecutable(&own)), @"元数据替身只覆盖当前测试宿主文件");
    // 仅替换读取结果，不修改磁盘权限；生产 root 所有权门禁仍用原始 stat。
    metadata->st_uid = hostMetadataFault == 1 ? getuid() : 0;
    if (hostMetadataFault == 2) metadata->st_mode |= S_IWGRP;
    if (hostMetadataFault == 3) metadata->st_mode &= ~S_IXUSR;
    if (hostMetadataFault == 4) metadata->st_mode = (metadata->st_mode & ~S_IFMT) | S_IFDIR;
    return 0;
}
bool APPluginTestResourceLimits(const APProcessSnapshot *snapshot) {
    if (!snapshot || snapshot->pid != getpid() || !APPluginChildRole(snapshot)) return false;
    const char *value = getenv("XYZL_PLUGIN_TEST_MODE");
    if (!value || !strcmp(value, "deny")) return false;
    if (!strcmp(value, "exit")) _exit(42);
    if (!strcmp(value, "slow")) usleep(6000000);
    if (!strcmp(value, "cancel")) usleep(6000000);
    return true;
}
char *APPluginTestTemporary(char *path) {
    Require(!strcmp(path, "/private/var/tmp/xyzl-plugin-XXXXXX"), @"生产临时路径只在测试包装器替换");
    strcpy(path, ".build/ph-XXXXXX");
    return mkdtemp(path);
}
static int TestUsage(pid_t pid, int flavor, rusage_info_t *buffer) {
    typedef int (*Usage)(pid_t, int, rusage_info_t *);
    Usage original = dlsym(RTLD_DEFAULT, "proc_pid_rusage");
    samples++;
    int result = original ? original(pid, flavor, buffer) : -1;
    if (!result && excessMemory) ((struct rusage_info_v2 *)buffer)->ri_phys_footprint = 300ull * 1024 * 1024;
    return result;
}
void *APPluginTestSymbol(void *handle, const char *name) {
    if (!strcmp(name, "proc_pid_rusage")) return missingUsage ? NULL : (void *)TestUsage;
    return dlsym(handle, name);
}
int APPluginTestSpawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                       const posix_spawnattr_t *attributes, char *const arguments[], char *const environment[]) {
    Require(arguments[0] && !strcmp(path, arguments[0]) && arguments[1] && !strcmp(arguments[1], "--plugin-host") && !arguments[2], @"可执行文件与角色参数固定");
    NSMutableArray<NSString *> *values = [NSMutableArray new];
    for (unsigned i = 0; environment[i]; ++i) [values addObject:@(environment[i])];
    Require([values isEqual:@[@"PATH=/usr/bin:/bin", @"TMPDIR=/private/var/tmp", @"JSC_useJIT=false"]], @"无 HOME、插入库或凭据继承");
    NSString *setting = [@"XYZL_PLUGIN_TEST_MODE=" stringByAppendingString:@(mode)];
    char *env[] = {environment[0], environment[1], environment[2], (char *)setting.UTF8String, NULL};
    if (diagnosticFile) posix_spawn_file_actions_addopen((posix_spawn_file_actions_t *)actions, 2, diagnosticFile.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0600);
    int result = posix_spawn(pid, path, actions, attributes, arguments, env);
    if (!result) { spawns++; lastChild = *pid; }
    return result;
}
int APPluginTestKill(pid_t pid, int signal) {
    if (!(pid > 1 && pid == lastChild && signal == SIGKILL)) Require(NO, @"只向本次直接子进程发送固定终止信号");
    signals++;
    return kill(pid, signal);
}
static NSString *Text(id value) {
    NSData *bytes = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingSortedKeys error:nil];
    Require(bytes != nil, @"合成 JSON 可编码");
    return [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
}
static APPluginRecord *Authorize(APPluginStore *store) {
    NSError *error = nil;
    APPluginRecord *record = [store snapshotForIdentifier:@"com.xyzl.fixture" error:&error];
    Require(record != nil && !error, @"读取原生记录");
    Require([store authorizeRecord:record reviewedDigest:record.reviewDigest capabilities:record.requestedCapabilities error:&error] && !error, @"明确授权冻结摘要和完整能力");
    record = [store snapshotForIdentifier:record.identifier error:&error];
    Require(record.isEnabled && !error, @"回读新启用修订");
    return record;
}
static void Reaped(void) {
    int status; errno = 0;
    Require(waitpid(lastChild, &status, WNOHANG) == -1 && errno == ECHILD, @"停止后真实 waitpid 证明自有子进程已经回收");
}
static void Headers(void) {
    uint8_t bytes[APPluginFrameHeaderSize] = {'A','P','L','G',1,APPluginReady,0,0}; bytes[15] = 1;
    uint32_t length = 99;
    Require(APPluginDecodeHeader(bytes, APPluginReady, 1, 0, &length) && length == 0, @"显式大端固定头可解码");
    for (size_t i = 0; i < sizeof(bytes); ++i) for (uint8_t change = 1; change <= 8; change <<= 1) {
        bytes[i] ^= change;
        Require(!APPluginDecodeHeader(bytes, APPluginReady, 1, 0, &length) && !length, @"魔数、版本、操作、代次、长度和保留位逐位拒绝");
        bytes[i] ^= change;
    }
    Require(!APPluginDecodeHeader(bytes, APPluginLoaded, 1, 0, &length), @"跨操作响应不能当成当前响应");
    Require(!APPluginDecodeHeader(bytes, APPluginReady, 2, 0, &length), @"旧序号响应拒绝");
    Require(!APPluginDecodeJSON([@"{\"a\":1,\"a\":2}" dataUsingEncoding:NSUTF8StringEncoding]), @"传输 JSON 保留重复键门禁");
    Require(!APPluginDecodeJSON([@"[]" dataUsingEncoding:NSUTF8StringEncoding]), @"非对象请求拒绝");
    Require(!APPluginDecodeJSON([@"{\"x\":1e999}" dataUsingEncoding:NSUTF8StringEncoding]), @"非有限数拒绝");
}
static bool Allow(void *context) { return context != NULL; }
static void Authentication(void) {
    APProcessSnapshot own;
    Require(APProcessSnapshotRead(getpid(), &own), @"认证夹具取真实内核快照");
    int sockets[2];
    Require(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0, @"仅测试进程本地 socketpair");
    uint8_t bytes[APPluginFrameHeaderSize + 1] = {'A','P','L','G',1,APPluginReady,0,0}; bytes[15] = 1; bytes[19] = 1; bytes[24] = 1;
    Require(send(sockets[1], bytes, sizeof(bytes), 0) == sizeof(bytes), @"放入有界合成帧");
    APProcessSnapshot wrong = own; wrong.startedAtSeconds++;
    Require(!APPluginReceive(sockets[0], &wrong, APPluginReady, 1, 1, APPluginMonotonicNS() + 1000000000ull, Allow, &own), @"错误 PID 代次在读取报文前拒绝");
    uint8_t peek[sizeof(bytes)];
    Require(recv(sockets[0], peek, sizeof(peek), MSG_PEEK | MSG_DONTWAIT) == sizeof(peek) && !memcmp(peek, bytes, sizeof(peek)), @"错误对端未消费任何原始字节");
    NSData *body = APPluginReceive(sockets[0], &own, APPluginReady, 1, 1, APPluginMonotonicNS() + 1000000000ull, Allow, &own);
    Require(body.length == 1 && ((uint8_t *)body.bytes)[0] == 1, @"真实当前对端可读取同一帧；生产不用 socketpair 代替子进程证据");
    Require(send(sockets[1], bytes, 1, 0) == 1, @"放入慢速分片的首字节");
    uint64_t began = APPluginMonotonicNS();
    Require(!APPluginReceive(sockets[0], &own, APPluginReady, 1, 1, began + 40000000ull, Allow, &own), @"不完整分片服从整轮截止而不等待新时限");
    uint64_t duration = APPluginMonotonicNS() - began;
    Require(duration >= 40000000ull && duration < 300000000ull, @"总接收时限实际命中");
    close(sockets[0]); close(sockets[1]);
}
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "--plugin-host")) {
            childMode = YES;
            int status = APPluginHostMain();
            fprintf(stderr, "合成子宿主返回 %d；测试场景 %s\n", status, getenv("XYZL_PLUGIN_TEST_MODE"));
            return status;
        }
        Require(argc == 2, @"只接本次项目内合成根");
        Headers();
        Authentication();
        Require(APPluginHostMain() == EX_NOPERM, @"主角色不能直接进入插件计算入口");
        APProcessSnapshot own;
        Require(APProcessSnapshotRead(getpid(), &own) && APPluginMainRole(&own) && !APPluginChildRole(&own), @"真实主测试进程按内核 argv 分角色");
        APProcessSnapshot impostor = own;
        impostor.arguments.count = 2; impostor.arguments.offsets[1] = impostor.arguments.used;
        strcpy(impostor.arguments.bytes + impostor.arguments.used, "--plugin-host"); impostor.arguments.used += 14;
        Require(APPluginChildRole(&impostor) && !APPluginMainRole(&impostor), @"插件角色不能嵌套主应用");
        Require(!APPluginDistinctExecutables(&own, &own), @"同 PID 不构成父子对端");
        NSURL *root = [NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        Require([NSFileManager.defaultManager createDirectoryAtURL:root withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions: @0700} error:nil], @"只在项目临时夹具创建根");
        diagnosticFile = [root.path stringByAppendingPathComponent:@"child.log"];
        NSError *error = nil;
        APPluginStore *store = [[APPluginStore alloc] initWithDataRootURL:root createIfMissing:YES error:&error];
        Require(store != nil && !error, @"插件存储准备");
        NSDictionary *manifest = @{@"schemaVersion": @1, @"id": @"com.xyzl.fixture", @"name": @"宿主隔离夹具", @"version": @"1.0",
            @"ui": @{@"entry": @"ui/index.html"}, @"contributes": @{@"tools": @YES, @"hooks": @[@"PreToolUse"], @"ui": @YES, @"quota": @YES}, @"permissions": @[@"tools.register", @"hooks.PreToolUse", @"ui.register", @"quota.refresh"]};
        NSString *source = @"module.exports=function(ctx){ctx.tools.register({name:'echo',description:'回显',parameters:{type:'object',properties:{text:{type:'string'}},required:['text']},handler:async a=>{if(a.text==='额度'){const p=ctx.quota.refresh({provider:'fixture'});const q=await p;return q.outcome;}if(a.text==='忙循环'){while(true){}}return {text:a.text,isError:false};}});ctx.hooks.on('PreToolUse',()=>({block:true,reason:'夹具阻断'}));ctx.ui.onMessage((method,payload)=>method==='echo'?{echo:payload}:null);ctx.ui.commands.register({name:'echo-args',description:'回显参数',handler:function(x){return {message:x.args};}});let n=0;ctx.ui.sidebar.setItem({id:'counter',title:'计数',onTap:function(){n++;ctx.ui.sidebar.setItem({id:'counter',title:'计数',subtitle:''+n});return '点击成功';}});ctx.ui.settings.addRow({id:'toggle',title:'开关',toggleValue:false,onToggle:function(){}});};";
        APPreparedPlugin *prepared = APPreparePluginWithPanelFiles(Text(manifest), source,
            @{@"ui/index.html": [@"<!doctype html><title>测试</title>" dataUsingEncoding:NSUTF8StringEncoding]}, &error);
        Require(prepared != nil && !error, @"准备固定字节插件");
        Require([store installPreparedPlugin:prepared replacing:nil error:&error] && !error, @"安装合成插件不执行");
        APPluginRecord *disabled = [store snapshotForIdentifier:prepared.identifier error:&error];
        APPluginHostClient *client = [[APPluginHostClient alloc] initWithStore:store record:disabled];
        Require(![client start:&error] && error.code == APPluginAuthorizationRequired && !spawns, @"未人工授权不启动任何进程");
        Require([client stop:nil], @"未启动的停止幂等");
        APPluginRecord *record = Authorize(store);
        for (hostMetadataFault = 1; hostMetadataFault <= 4; ++hostMetadataFault) {
            unsigned before = spawns;
            client = [[APPluginHostClient alloc] initWithStore:store record:record];
            error = nil;
            Require(![client start:&error] && error.code == APPluginHostIdentity && spawns == before,
                    @"非 root 所有、组可写、不可执行或非普通文件在 spawn 前拒绝");
            Require([client stop:nil], @"元数据拒绝没有遗留子进程");
        }
        hostMetadataFault = 0;
        client = [[APPluginHostClient alloc] initWithStore:store record:record];
        Require(!client.toolDescriptors.count && !client.hookEvents.count, @"构造器不启动也不出现工具");
        error = nil;
        BOOL started = [client start:&error];
        if (!started) fprintf(stderr, "启动诊断：%s\n", error.localizedDescription.UTF8String);
        Require(started && !error && client.toolDescriptors.count == 1 && client.hookEvents.count == 1, @"真实子进程认证后运行 JSC 并发布工具（隔离为替身）");
        Require([client.toolDescriptorsJSON containsString:@"xyzl_plugin_"], @"工具文本快照保留派生命名空间");
        NSString *name = client.toolDescriptors.firstObject[@"name"];
        NSDictionary *answer = APPluginDecodeJSON([[client callTool:name argumentsJSON:@"{\"text\":\"中文回显\"}" error:&error] dataUsingEncoding:NSUTF8StringEncoding]);
        Require([answer[@"text"] isEqual:@"中文回显"] && [answer[@"pluginID"] isEqual:record.identifier] && !error, @"真实认证帧上的工具结果保留中文和原生来源");
        __block NSUInteger refreshes = 0;
        [client setQuotaRefreshHandler:^NSDictionary *(NSDictionary *options) {
            if (![options isEqual:@{@"provider": @"fixture"}]) return nil;
            refreshes++;
            return @{@"outcome": @"updated"};
        }];
        NSDictionary *quota = APPluginDecodeJSON([[client callTool:name argumentsJSON:@"{\"text\":\"额度\"}" error:&error] dataUsingEncoding:NSUTF8StringEncoding]);
        Require([quota[@"text"] isEqual:@"updated"] && refreshes == 1 && !error, @"独立子宿主在同一授权调用中取得一次配额回包");
        NSDictionary *hook = APPluginDecodeJSON([[client runHook:@"PreToolUse" payloadJSON:@"{}" error:&error] dataUsingEncoding:NSUTF8StringEncoding]);
        Require([hook[@"blocked"] isEqual:@YES] && [hook[@"annotations"] count] == 1 && !error, @"钩子仅返回有来源的阻断数据");
        Require([client validateRunning:&error] && !error, @"真实资源与内核身份可采样");
        NSDictionary *ui = APPluginDecodeJSON([[client readUISnapshot:&error] dataUsingEncoding:NSUTF8StringEncoding]);
        Require(ui && !error && [ui[@"slots"] count] == 3 && APPluginUISnapshotObject(ui, record.identifier, record.reviewDigest), @"真实认证通道查询界面快照，不靠未认证磁盘文件");
        NSDictionary *uiCommand = APPluginDecodeJSON([[client invokeUI:@"command" target:@"echo-args" revision:[ui[@"revision"] unsignedLongLongValue] payloadJSON:@"{\"args\":\"真实命令参数\"}" error:&error] dataUsingEncoding:NSUTF8StringEncoding]);
        Require(uiCommand && !error && [uiCommand[@"response"][@"message"] isEqual:@"真实命令参数"], @"真实客户端至隔离子宿主命令参数往返");
        ui = uiCommand[@"snapshot"];
        Require(![client invokeUI:@"command" target:@"echo-args" revision:[ui[@"revision"] unsignedLongLongValue] payloadJSON:@"{\"args\":\"参数\",\"sessionID\":\"伪造\"}" error:&error] && error, @"父端发送帧前拒绝命令附带会话身份");
        Require([client validateRunning:&error] && !error, @"非法命令输入没有破坏已认证实例");
        error = nil;
        Require(![client invokeUIPanelMessage:@"echo" payloadJSON:@"{" error:&error] && error, @"父端拒绝无效面板 JSON 且不发送帧");
        error = nil;
        NSDictionary *panelMessage = APPluginDecodeJSON([[client invokeUIPanelMessage:@"echo" payloadJSON:@"{\"text\":\"固定面板\"}" error:&error] dataUsingEncoding:NSUTF8StringEncoding]);
        Require(panelMessage && !error && [panelMessage[@"pluginID"] isEqual:record.identifier] &&
                [panelMessage[@"reviewDigest"] isEqual:record.reviewDigest] && [panelMessage[@"result"][@"echo"][@"text"] isEqual:@"固定面板"],
                @"面板消息经真实认证帧只回到插件自己的同步 handler");
        NSDictionary *clicked = APPluginDecodeJSON([[client invokeUI:@"sidebar" target:@"counter" revision:[ui[@"revision"] unsignedLongLongValue] payloadJSON:@"{}" error:&error] dataUsingEncoding:NSUTF8StringEncoding]);
        Require(clicked && !error && [clicked[@"response"][@"message"] isEqual:@"点击成功"], @"真实子进程 UI 回调与纯数据响应往返");
        Require([clicked[@"snapshot"][@"revision"] unsignedLongLongValue] > [ui[@"revision"] unsignedLongLongValue], @"父端收到更新的本实例界面修订");
        Require(![client invokeUI:@"settingsToggle" target:@"toggle" revision:[clicked[@"snapshot"][@"revision"] unsignedLongLongValue] payloadJSON:@"{\"value\":1}" error:&error], @"父端在传输前拒绝整数冒充开关");
        clicked = APPluginDecodeJSON([[client invokeUI:@"settingsToggle" target:@"toggle" revision:[clicked[@"snapshot"][@"revision"] unsignedLongLongValue] payloadJSON:@"{\"value\":true}" error:&error] dataUsingEncoding:NSUTF8StringEncoding]);
        Require(clicked && !error, @"真实开关回调跨认证通道成功");
        ui = APPluginDecodeJSON([[client readUISnapshot:&error] dataUsingEncoding:NSUTF8StringEncoding]);
        Require(ui && !error && [ui[@"revision"] isEqual:clicked[@"snapshot"][@"revision"]], @"只读查询不重复执行开关");
        Require(![client invokeUI:@"sidebar" target:@"counter" revision:0 payloadJSON:@"{}" error:&error] && error, @"子端拒绝旧修订重放，父端撤销本实例");
        Require(![client readUISnapshot:&error] && error, @"通道失效后不回退执行或复活界面");
        Require(![client start:&error] && error.code == APPluginHostStopped, @"同一对象不重复启动");
        Require([client stop:&error] && !error && !client.toolDescriptors.count, @"停止撤下工具并回收子进程"); Reaped();
        Require([client stop:nil], @"重复停止不再发信号");
        client = [[APPluginHostClient alloc] initWithStore:store record:record];
        Require([client start:&error], @"忙循环工具夹具启动");
        name = client.toolDescriptors.firstObject[@"name"];
        uint64_t beganCall = APPluginMonotonicNS();
        Require(![client callTool:name argumentsJSON:@"{\"text\":\"忙循环\"}" error:&error] && error != nil, @"子宿主忙循环不能返回假成功结果");
        Require(APPluginMonotonicNS() - beganCall < 2000000000ull && [client stop:nil], @"子宿主执行预算或主监督终止忙循环并回收"); Reaped();
        client = [[APPluginHostClient alloc] initWithStore:store record:record];
        Require([client start:&error], @"请求中撤销夹具启动");
        name = client.toolDescriptors.firstObject[@"name"];
        APPluginHostClient *revoking = client;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5000000), dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ [revoking revoke]; });
        Require(![client callTool:name argumentsJSON:@"{\"text\":\"忙循环\"}" error:&error] && error != nil, @"执行中的原子撤销不会等运行锁且结果不流出");
        Require([client stop:nil], @"执行中撤销后真实子进程已回收"); Reaped();
        unsigned before = spawns;
        Require([store disableRecord:record error:&error], @"持久化新停用修订");
        client = [[APPluginHostClient alloc] initWithStore:store record:record];
        Require(![client start:&error] && spawns == before, @"旧授权快照不触发 spawn");
        record = Authorize(store);
        client = [[APPluginHostClient alloc] initWithStore:store record:record];
        Require([client start:&error], @"新的明确授权可另建实例");
        Require([store disableRecord:record error:&error], @"运行期间换授权修订");
        Require(![client callTool:client.toolDescriptors.firstObject[@"name"] argumentsJSON:@"{\"text\":\"不得返回\"}" error:&error], @"派发前复核授权变化并撤销");
        Reaped();
        record = Authorize(store);
        client = [[APPluginHostClient alloc] initWithStore:store record:record];
        Require([client start:&error], @"结果后撤销夹具先真实启动");
        mutationStore = store; mutationRecord = record; mutationApplied = NO;
        NSString *late = [client callTool:client.toolDescriptors.firstObject[@"name"] argumentsJSON:@"{\"text\":\"执行后撤销\"}" error:&error];
        Require(mutationApplied && !late && error != nil, @"收到执行结果期间授权已变化，结果被丢弃而不是返回旧权限数据");
        Require([client stop:nil], @"结果后撤销仍确认回收"); Reaped();
        for (NSString *scenario in @[@"deny", @"exit", @"slow", @"cancel"]) {
            mode = scenario.UTF8String; record = Authorize(store);
            client = [[APPluginHostClient alloc] initWithStore:store record:record];
            if ([scenario isEqual:@"cancel"]) {
                APPluginHostClient *target = client;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100000000), dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ [target revoke]; });
            }
            uint64_t began = APPluginMonotonicNS(); error = nil;
            Require(![client start:&error] && error != nil && !client.toolDescriptors.count, @"隔离拒绝、提前退出、慢启动和取消均失败关闭");
            Require(APPluginMonotonicNS() - began < 5500000000ull, @"整轮总时限不因 poll 或分片重置");
            Require([client stop:nil], @"失败后自有子进程仍可确认回收"); Reaped();
        }
        mode = "happy";
        for (unsigned i = 0; i < 2; ++i) {
            record = Authorize(store); client = [[APPluginHostClient alloc] initWithStore:store record:record];
            Require([client start:&error], @"资源故障前实例真实启动");
            excessMemory = i == 0; missingUsage = i == 1; error = nil;
            Require(![client validateRunning:&error] && error.code == APPluginHostResourceLimit, @"超内存或资源接口消失不能当作运行健康");
            excessMemory = missingUsage = NO;
            Require([client stop:nil], @"资源拒绝后确认停止"); Reaped();
        }
        record = Authorize(store); client = [[APPluginHostClient alloc] initWithStore:store record:record];
        Require([client start:&error], @"回收未知夹具先真实启动");
        before = signals; waitFailure = YES;
        Require(![client validateRunning:&error] && ![client stop:nil] && signals == before, @"回收状态未知不能发信号、不能报告已经停止");
        waitFailure = NO;
        Require([client stop:nil], @"证据恢复后仍持有旧子进程句柄并可回收"); Reaped();
        Require(samples > 0 && signals > 0 && spawns >= 12, @"真实采样和自有子进程回收路径确有命中");
        printf("插件宿主：%u 项断言通过；验证独立宿主角色和认证通道，不代表 OS 沙箱。\n", checks);
        return 0;
    }
}
