// 无窗口真实服务器回归：只连接项目临时端点，不启动主应用、HUD 或系统服务。
#import "LPControl.h"
#include "PetControl.h"
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>
static unsigned checks;
static void Require(BOOL ok, const char *why) {
    ++checks;
    if (!ok) { fprintf(stderr, "桌宠控制服务器回归失败：%s（errno=%d）\n", why, errno); exit(1); }
}
bool APPetTestEndpointOpen(APPetEndpoint *endpoint, const char *directory, bool create) {
    Require(directory && [[NSString stringWithUTF8String:directory] hasSuffix:@"/var/mobile/.apln.501"], "仅替换生产端点的发现位置");
    return APPetEndpointOpen(endpoint, "server-endpoint", create);
}
static NSString *const Session = @"B1989EDD-237D-4CD8-B4A2-4F6FD804FF87";
static NSData *Document(NSUInteger sequence, BOOL connected, double age) {
    NSDictionary *item = @{ @"sessionID": Session, @"title": @"服务器续租测试", @"status": @"tool", @"working": @YES };
    NSDictionary *doc = @{ @"version": @1, @"epoch": @"043AA9E3-D491-4730-A84D-A6F357EACFB4",
        @"sequence": @(sequence), @"observedAt": @(NSProcessInfo.processInfo.systemUptime - age),
        @"connected": @(connected), @"activeWorkCount": @(connected ? 1 : 0), @"sessions": connected ? @[item] : @[] };
    return [NSJSONSerialization dataWithJSONObject:doc options:0 error:nil];
}
static BOOL Exchange(uint32_t op, NSData *data, BOOL *ready) {
    int fd = LPPetControlConnect();
    Require(fd >= 0, "客户端连接真实生产服务器");
    APProcessSnapshot *peer = calloc(1, sizeof(*peer));
    Require(peer && APProcessPeerRead(fd, peer), "发送前核对实际内核对端");
    BOOL ok;
    if (op == AP_PET_MIRROR) ok = APPetMirrorRequest(fd, peer, data.bytes, data.length);
    else if (op == AP_PET_HEARTBEAT) ok = APPetHeartbeatRequest(fd, peer);
    else ok = APPetControlRequest(fd, peer, op, ready);
    close(fd); free(peer); return ok;
}
int main(void) {
    @autoreleasepool {
        alarm(35);
        APProcessSnapshot *expected = calloc(1, sizeof(*expected));
        atomic_bool *permit = calloc(1, sizeof(*permit));
        Require(expected && permit && APProcessSnapshotRead(getpid(), expected), "读取测试进程的真实内核身份");
        atomic_init(permit, true);
        LPStateMirror *mirror = [LPStateMirror new];
        LPPetControlServer *server = [[LPPetControlServer alloc] initWithAuthorization:^BOOL(int fd) {
            if (!atomic_load(permit)) return NO;
            APProcessSnapshot *peer = calloc(1, sizeof(*peer));
            BOOL authorized = peer && APProcessPeerRead(fd, peer) && APProcessSnapshotEqual(peer, expected) &&
                APProcessPeerMatches(fd, expected);
            free(peer); return authorized;
        } mirror:mirror];
        // 测试授权策略只接纳本夹具完整内核身份；Swift 主应用/HUD 角色绑定另由既有回归覆盖。
        Require(server && [server start], "启动生产 LPPetControlServer 的异步监听分支");
        BOOL ready = YES;
        Require(Exchange(AP_PET_QUERY, nil, &ready) && !ready, "未建窗口不虚报就绪");
        [server setWindowReady:YES];
        Require(Exchange(AP_PET_QUERY, nil, &ready) && ready, "窗口就绪的查询完整往返");
        Require(!Exchange(AP_PET_HEARTBEAT, nil, NULL), "空镜像不能仅凭心跳成为连接状态");
        NSData *first = Document(1, YES, 0);
        Require(Exchange(AP_PET_MIRROR, first, NULL) && [mirror containsSession:Session], "经过生产分支发布首个有效快照");
        double began = NSProcessInfo.processInfo.systemUptime;
        for (unsigned i = 0; i < 10; ++i) {
            usleep(1000000);
            Require(Exchange(AP_PET_QUERY, nil, &ready) && ready, "连续探活仍回应就绪");
            Require(Exchange(AP_PET_HEARTBEAT, nil, NULL), "相同状态通过真实服务器心跳续租");
            Require([mirror containsSession:Session], "持续展示未过期的会话");
        }
        Require(NSProcessInfo.processInfo.systemUptime - began > 8 && [mirror containsSession:Session], "跨越原始八秒期限仍由心跳维持，不延长租约");
        Require(!Exchange(AP_PET_MIRROR, first, NULL), "旧序号回放不能替代续租");
        atomic_store(permit, false);
        Require(!Exchange(AP_PET_HEARTBEAT, nil, NULL), "授权拒绝时不能续租");
        Require(!Exchange(AP_PET_MIRROR, Document(2, YES, 0), NULL), "授权拒绝时不能接纳完整快照");
        atomic_store(permit, true);
        Require(Exchange(AP_PET_QUERY, nil, &ready) && ready, "被拒连接不破坏后续探活");
        Require(Exchange(AP_PET_MIRROR, Document(2, YES, 7.8), NULL), "接纳即将到期的真实快照");
        usleep(300000);
        Require(!Exchange(AP_PET_HEARTBEAT, nil, NULL) && ![mirror containsSession:Session], "迟到心跳不能复活过期内容");
        Require(Exchange(AP_PET_MIRROR, Document(3, YES, 0), NULL) && [mirror containsSession:Session], "过期后重新发布完整新序号可恢复连接");
        Require(Exchange(AP_PET_MIRROR, Document(4, NO, 0), NULL) && ![mirror containsSession:Session], "明确断线撤下展示");
        Require(!Exchange(AP_PET_HEARTBEAT, nil, NULL), "断线文档不能靠心跳恢复");
        Require(Exchange(AP_PET_MIRROR, Document(5, YES, 0), NULL) && [mirror containsSession:Session], "状态重连通过完整快照恢复");
        [server setWindowReady:NO];
        Require(Exchange(AP_PET_QUERY, nil, &ready) && !ready, "窗口尚未就绪不等于控制通道断连");
        Require(Exchange(AP_PET_HEARTBEAT, nil, NULL), "窗口就绪标记不取代镜像身份与租约验证");
        [server finish];
        Require(![server shouldKeepRunning], "finish 保留停止优先级");
        free(expected); free(permit);
        printf("桌宠真实控制服务器回归通过：%u 项断言；未启动真实主应用或桌宠。\n", checks);
    }
    return 0;
}
