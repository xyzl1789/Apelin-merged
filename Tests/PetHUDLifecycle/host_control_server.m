// 真实跨 UID 异步控制与镜像回归：只运行项目内签名夹具，不启动或访问生产服务。
#import "LPControl.h"
#define main APPetPeerIdentityFixtureMain
#include "host_peer_identity.c"
#undef main

bool APPetTestEndpointOpen(APPetEndpoint *endpoint, const char *directory, bool create) {
    Require(directory && [[NSString stringWithUTF8String:directory] hasSuffix:@"/var/mobile/.apln.501"], "只替换生产端点发现路径");
    return APPetEndpointOpen(endpoint, "server-endpoint", create);
}
static NSString *const SessionID = @"B1989EDD-237D-4CD8-B4A2-4F6FD804FF87";
static NSString *const FirstEpoch = @"043AA9E3-D491-4730-A84D-A6F357EACFB4";
static NSString *const NextEpoch = @"9DC88C01-F61E-45D4-8FB1-431AC4BF496F";
static NSData *Document(NSString *epoch, NSUInteger sequence, BOOL connected, double age) {
    NSDictionary *item = @{ @"sessionID": SessionID, @"title": @"跨 UID 后台测试", @"status": @"approval", @"working": @YES,
        @"approval": @{ @"id": @"本轮审批", @"root": @YES, @"question": @NO } };
    NSDictionary *document = @{ @"version": @1, @"epoch": epoch, @"sequence": @(sequence),
        @"observedAt": @(NSProcessInfo.processInfo.systemUptime - age), @"connected": @(connected),
        @"activeWorkCount": @(connected ? 1 : 0), @"sessions": connected ? @[item] : @[] };
    return [NSJSONSerialization dataWithJSONObject:document options:0 error:nil];
}
static NSData *ActionDocument(NSUInteger sequence, double observationAge, double actionDelay) {
    NSMutableDictionary *document = [[NSJSONSerialization JSONObjectWithData:Document(NextEpoch, sequence, YES, observationAge)
        options:NSJSONReadingMutableContainers error:nil] mutableCopy];
    double observedAt = [document[@"observedAt"] doubleValue];
    document[@"configurationGeneration"] = @"3468FA68-3490-47C3-924B-234510F5B13F";
    document[@"actions"] = @[@{ @"id": @"7565C28E-1EB5-44E1-AEF6-A7F6637BB1E5", @"kind": @"passThrough",
        @"title": @"切换为触摸穿透", @"expiresAt": @(observedAt + actionDelay + 3.5) }];
    return [NSJSONSerialization dataWithJSONObject:document options:0 error:nil];
}
static BOOL Exchange(uint32_t operation, NSData *body, BOOL *ready) {
    APPetEndpoint endpoint;
    BOOL opened = getuid() == 0 ? APPetEndpointOpenMobile(&endpoint, "server-endpoint")
                               : APPetEndpointOpen(&endpoint, "server-endpoint", false);
    Require(opened, "只连接本项目的 mobile 测试端点");
    int fd = APPetEndpointConnect(&endpoint); APPetEndpointClose(&endpoint);
    APProcessSnapshot *peer = calloc(1, sizeof(*peer));
    Require(fd >= 0 && peer && APProcessPeerRead(fd, peer) && APProcessSnapshotIsMobile(peer), "发送前核验真实 mobile 对端");
    BOOL result;
    if (operation == AP_PET_MIRROR) result = APPetMirrorRequest(fd, peer, body.bytes, body.length);
    else if (operation == AP_PET_HEARTBEAT) result = APPetHeartbeatRequest(fd, peer);
    else result = APPetControlRequest(fd, peer, operation, ready);
    close(fd); free(peer); return result;
}
static pid_t SpawnFixture(const char *path, const char *role, BOOL mobile, int readyFD) {
    posix_spawnattr_t attributes; posix_spawn_file_actions_t actions;
    Require(!posix_spawnattr_init(&attributes) && !posix_spawn_file_actions_init(&actions), "建立测试子角色启动参数");
    if (mobile) {
        gid_t group = 501;
        Require(!posix_spawnattr_set_groups_np(&attributes, 1, &group, 501) &&
            !posix_spawnattr_set_gid_np(&attributes, 501) && !posix_spawnattr_set_uid_np(&attributes, 501), "exec 前设置全部 mobile 凭据");
    }
    Require(!posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT) &&
        !posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDOUT_FILENO) &&
        !posix_spawn_file_actions_adddup2(&actions, STDERR_FILENO, STDERR_FILENO), "不传生产通道或任意环境");
    if (readyFD >= 0) Require(!posix_spawn_file_actions_adddup2(&actions, readyFD, 3), "只传夹具就绪 FD");
    char *argv[] = {(char *)path, (char *)role, NULL}; char *env[] = {"PATH=/usr/bin:/bin", NULL};
    pid_t pid = -1;
    Require(!posix_spawn(&pid, path, &actions, &attributes, argv, env), "仅创建本次签名测试程序的子角色");
    posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes); return pid;
}
static void WaitChild(pid_t pid) {
    int status = 0;
    Require(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && !WEXITSTATUS(status), "回收精确测试子进程并检查结果");
}
static void AsyncServer(const char *root, const char *executable) {
    Require(getuid() == 501 && geteuid() == 501 && !APDaemonProcessIsSessionHost(executable), "HUD 夹具只作为 mobile 显示端");
    LPStateMirror *mirror = [LPStateMirror new];
    LPPetControlServer *server = [[LPPetControlServer alloc] initWithDaemonInstallRoot:@(root) mirror:mirror];
    Require(server && [server start], "启动生产后台认证分支和单例异步监听");
    [server setWindowReady:YES];
    Require(write(3, "R", 1) == 1, "通知 root 测试源就绪"); close(3);
    while ([server shouldKeepRunning]) usleep(10000);
    Require([mirror containsApproval:@"本轮审批" session:SessionID], "新后台源接管后仍保留原会话和审批配对");
    LPHUDResolvedSnapshot *snapshot = [mirror snapshotWithPinned:nil focus:nil];
    Require(snapshot.pendingApproval.requiresRoot && !snapshot.pendingApproval.allowsSessionScope &&
        !snapshot.pendingApproval.questionOptions.count && !snapshot.pluginActions.count, "root 标记只展示，不授予审批、答案或插件能力");
    APProcessSnapshot *own = calloc(1, sizeof(*own));
    Require(own && APProcessSnapshotRead(getpid(), own), "读取显示端的完整内核身份");
    Require(![mirror acceptData:Document(NextEpoch, 99, YES, 0) peerSnapshot:own] && ![mirror renewLeaseForPeerSnapshot:own],
        "绑定后台后绝不降级到同 UID 或主应用状态源");
    free(own);
    [server setWindowReady:YES];
    Require(![server shouldKeepRunning], "迟到窗口就绪回调不得覆盖已认证停止");
    [server finish];
    printf("mobile 生产后台服务器：%u 项断言通过。\n", checks);
}
int main(int argc, char **argv) {
    @autoreleasepool {
        alarm(60);
        char executable[4096], root[4096];
        Require(realpath(argv[0], executable) != NULL, "规范化本次签名程序路径"); InstallRoot(executable, root);
        if (argc == 2 && !strcmp(argv[1], "--fixture-server")) { AsyncServer(root, executable); return 0; }
        if (argc == 2 && !strcmp(argv[1], "--fixture-client")) {
            BOOL ready = NO;
            Require(getuid() == 501 && !Exchange(AP_PET_QUERY, nil, &ready), "同 UID 客户端不能走后台认证或退回应用授权");
            return 0;
        }
        if (argc == 2 && !strcmp(argv[1], "--session")) {
            Require(APDaemonProcessIsSessionHost(executable), "真实 root 完整凭据与唯一 session 角色通过自身份检查");
            Require(!APDaemonProcessIsSessionHost("/does-not-exist-pet-fixture"), "错误执行路径不能成为启动来源");
            Require(Exchange(AP_PET_MIRROR, Document(FirstEpoch, 1, YES, 0), NULL), "首个后台源经真实服务器发布");
            return 0;
        }
        Require(argc == 1 && getuid() == 0 && geteuid() == 0, "只以 root 运行项目内隔离回归");
        ProtectFixture(root);
        Require(!APDaemonProcessIsSessionHost(executable) && !APDaemonProcessIsSessionHost(NULL), "代理角色和空来源不得调用后台宿主启动边界");
        int readyPipe[2]; Require(!pipe(readyPipe), "显示端就绪管道");
        pid_t server = SpawnFixture(executable, "--fixture-server", YES, readyPipe[1]); close(readyPipe[1]);
        char readyByte = 0; Require(read(readyPipe[0], &readyByte, 1) == 1 && readyByte == 'R', "生产异步服务器已就绪"); close(readyPipe[0]);
        BOOL ready = NO;
        Require(Exchange(AP_PET_QUERY, nil, &ready) && ready, "root 查询经过双向内核身份复核");
        Require(!Exchange(AP_PET_HEARTBEAT, nil, NULL), "空镜像不允许仅靠心跳续租");
        WaitChild(SpawnFixture(executable, "--fixture-client", YES, -1));
        WaitChild(SpawnFixture(executable, "--session", NO, -1));
        // 第一来源的审计代次已经由内核确认消失；新来源只从完整新轮次快照接管。
        Require(!Exchange(AP_PET_HEARTBEAT, nil, NULL), "新来源心跳不能继承已退出后台的旧审批");
        Require(Exchange(AP_PET_MIRROR, Document(NextEpoch, 1, YES, 0), NULL), "后台真实重启交接只接纳完整新轮次快照");
        Require(!Exchange(AP_PET_MIRROR, Document(FirstEpoch, 2, YES, 0), NULL), "同一来源不能更换轮次规避序号门禁");
        Require(!Exchange(AP_PET_MIRROR, Document(NextEpoch, 1, YES, 0), NULL), "重复序号不得刷新租约");
        double began = NSProcessInfo.processInfo.systemUptime;
        for (unsigned i = 0; i < 10; ++i) {
            usleep(1000000);
            Require(Exchange(AP_PET_HEARTBEAT, nil, NULL), "跨 UID 生产服务器持续续租");
        }
        Require(NSProcessInfo.processInfo.systemUptime - began > 8, "真实续租跨过原八秒期限但未放宽租约");
        Require(Exchange(AP_PET_MIRROR, Document(NextEpoch, 2, YES, 7.8), NULL), "临近到期的快照保持原观察时刻");
        usleep(300000);
        Require(!Exchange(AP_PET_HEARTBEAT, nil, NULL), "迟到心跳不能恢复过期审批");
        Require(Exchange(AP_PET_MIRROR, Document(NextEpoch, 3, YES, 0), NULL), "过期后由新完整快照恢复");
        Require(Exchange(AP_PET_MIRROR, Document(NextEpoch, 4, NO, 0), NULL) &&
            !Exchange(AP_PET_HEARTBEAT, nil, NULL), "明确断线撤下状态且心跳不能复活");
        Require(!Exchange(AP_PET_MIRROR, ActionDocument(5, 0.75, 0.75), NULL), "独立时钟晚取四分之三秒导致动作超界时仍整体拒绝镜像");
        Require(Exchange(AP_PET_MIRROR, ActionDocument(5, 0.75, 0), NULL), "复用快照观察时刻后异步延迟不再把合法动作推过四秒上界");
        Require(Exchange(AP_PET_HEARTBEAT, nil, NULL), "含合法动作的状态镜像可正常续租");
        Require(Exchange(AP_PET_MIRROR, Document(NextEpoch, 6, YES, 0), NULL), "恢复最后一轮有效审批展示");
        Require(Exchange(AP_PET_STOP, nil, &ready), "只请求精确显示端停止，不执行会话操作");
        WaitChild(server);
        Require(!unlink("server-endpoint/control.sock") && !unlink("server-endpoint/singleton.lock") && !rmdir("server-endpoint"), "只回收本次项目夹具端点");
        printf("root 生产后台控制源：%u 项断言通过；未触碰生产服务。\n", checks);
    }
    return 0;
}
