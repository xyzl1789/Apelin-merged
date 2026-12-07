// 只测试内存镜像，不建立生产 socket，不读取真实会话或偏好，不创建窗口。
#import "LPStateMirror.h"
#include <unistd.h>
static unsigned checks;
static void Require(BOOL ok, const char *why) {
    ++checks;
    if (!ok) { fprintf(stderr, "桌宠镜像回归失败：%s\n", why); exit(1); }
}
static NSString *const Session = @"B1989EDD-237D-4CD8-B4A2-4F6FD804FF87";
static NSDictionary *Item(void) {
    return @{ @"sessionID": Session, @"title": @"测试会话", @"working": @YES, @"status": @"approval",
              @"approval": @{ @"id": @"原始审批-ID", @"root": @YES, @"question": @NO } };
}
static NSDictionary *Document(NSArray *items, NSUInteger sequence) {
    return @{ @"version": @1, @"epoch": @"043AA9E3-D491-4730-A84D-A6F357EACFB4", @"sequence": @(sequence),
              @"observedAt": @(NSProcessInfo.processInfo.systemUptime), @"connected": @YES,
              @"activeWorkCount": @(items.count), @"sessions": items };
}
static BOOL Accept(LPStateMirror *mirror, id document, const APProcessSnapshot *peer) {
    NSData *bytes = [NSJSONSerialization dataWithJSONObject:document options:0 error:nil];
    return [mirror acceptData:bytes peerSnapshot:peer];
}
static void Reject(LPStateMirror *mirror, NSDictionary *document, const APProcessSnapshot *peer) {
    Require(!Accept(mirror, document, peer), "畸形镜像必须整体拒绝，不能变成部分成功");
}
int main(void) {
    @autoreleasepool {
        APProcessSnapshot own;
        Require(APProcessSnapshotRead(getpid(), &own), "读取临时程序的真实内核身份");
        LPStateMirror *mirror = [LPStateMirror new];
        Require([mirror snapshotWithPinned:nil focus:nil].pendingApproval == nil, "未连接不假定空闲成功或等待审批");
        NSDictionary *first = Document(@[Item()], 1);
        Require(Accept(mirror, first, &own), "合法有界镜像被接纳");
        Require([mirror renewLeaseForPeerSnapshot:&own], "同一真实来源可为未过期连接镜像续租");
        LPHUDResolvedSnapshot *snapshot = [mirror snapshotWithPinned:nil focus:nil];
        Require(snapshot.activeSessions.count == 1 && snapshot.mood == LPMoodNeedsInput, "显示真实等待状态");
        Require([snapshot.pendingApproval.sessionID isEqualToString:Session] &&
            [snapshot.pendingApproval.approvalID isEqualToString:@"原始审批-ID"], "原会话和审批 ID 完整保留");
        Require(snapshot.pendingApproval.requiresRoot && !snapshot.pendingApproval.allowsSessionScope, "镜像不能授予会话审批范围");
        Require(snapshot.pendingApproval.questionOptions.count == 0 && snapshot.pluginActions.count == 0, "不构造可执行答案或插件动作");
        Require([mirror containsApproval:@"原始审批-ID" session:Session], "回跳前检查仍存在的原始配对");
        Require(![mirror containsApproval:@"其他请求" session:Session] && ![mirror containsSession:@"不存在的会话"], "不跨请求或会话借用审批");
        Require(!Accept(mirror, first, &own), "重复序号不能刷新租约");
        NSMutableDictionary *next = [Document(@[], 2) mutableCopy];
        Require(Accept(mirror, next, &own), "收到新的空镜像撤销等待请求");
        Require(![mirror containsApproval:@"原始审批-ID" session:Session], "旧回调不能使用已经消失的审批");
        Require(!Accept(mirror, first, &own) && ![mirror containsSession:Session], "迟到旧包不能复活旧审批");
        next[@"sequence"] = @3; next[@"epoch"] = NSUUID.UUID.UUIDString;
        Reject(mirror, next, &own);
        next = [Document(@[Item()], 3) mutableCopy];
        APProcessSnapshot other = own; other.startedAtSeconds++;
        Reject(mirror, next, &other);
        Require(![mirror renewLeaseForPeerSnapshot:&other], "不同启动身份不能续租现有镜像");
        for (NSDictionary *change in @[
            @{@"version": @2}, @{@"version": @YES}, @{@"sequence": @YES}, @{@"sequence": @0}, @{@"sequence": @3.5},
            @{@"connected": @1}, @{@"sessions": @{}}, @{@"sessions": NSNull.null}, @{@"epoch": @"bad"},
            @{@"activeWorkCount": @(-1)}, @{@"activeWorkCount": @0}, @{@"observedAt": @0},
            @{@"observedAt": @(NSProcessInfo.processInfo.systemUptime + 100)}, @{@"extraCommand": @"禁止命令"},
            @{@"connected": @NO}, @{@"sessions": @[Item(), Item()]}]) {
            NSMutableDictionary *bad = [Document(@[Item()], 3) mutableCopy];
            [bad addEntriesFromDictionary:change]; Reject(mirror, bad, &own);
        }
        for (NSDictionary *change in @[
            @{@"sessionID": @"bad"}, @{@"title": @2}, @{@"title": @""}, @{@"status": @"run-command"},
            @{@"working": @1}, @{@"working": @NO}, @{@"approval": NSNull.null}, @{@"ownerVerified": @YES},
            @{@"approval": @{@"id": @"x", @"root": @1, @"question": @NO}},
            @{@"approval": @{@"id": @"x", @"root": @YES, @"question": @YES}},
            @{@"approval": @{@"id": @"", @"root": @YES, @"question": @NO}}]) {
            NSMutableDictionary *badItem = [Item() mutableCopy]; [badItem addEntriesFromDictionary:change];
            Reject(mirror, Document(@[badItem], 3), &own);
        }
        NSMutableArray *tooMany = [NSMutableArray new];
        for (NSUInteger i = 0; i < 25; ++i) {
            NSMutableDictionary *item = [Item() mutableCopy]; item[@"sessionID"] = NSUUID.UUID.UUIDString;
            [tooMany addObject:item];
        }
        Reject(mirror, Document(tooMany, 3), &own);
        Require(![mirror acceptData:[NSMutableData dataWithLength:65537] peerSnapshot:&own], "超长字节先于 JSON 解析拒绝");
        Require(![mirror acceptData:[@"{" dataUsingEncoding:NSUTF8StringEncoding] peerSnapshot:&own], "截断 JSON 不改变镜像");
        NSMutableDictionary *offline = [Document(@[], 3) mutableCopy]; offline[@"connected"] = @NO;
        Require(Accept(mirror, offline, &own) && [mirror snapshotWithPinned:nil focus:nil].activeSessions.count == 0, "明确断线立即清除展示");
        Require(![mirror renewLeaseForPeerSnapshot:&own], "断线镜像不能通过心跳恢复内容");
        next = [Document(@[Item()], 4) mutableCopy];
        next[@"observedAt"] = @(NSProcessInfo.processInfo.systemUptime - 7.7);
        Require(Accept(mirror, next, &own), "临近到期的有效镜像可被接纳但不重算时刻");
        usleep(400000);
        Require(![mirror containsSession:Session] && [mirror snapshotWithPinned:nil focus:nil].pendingApproval == nil,
                "实际单调时钟到期后隐藏旧审批并拒绝旧回调");
        Require(![mirror renewLeaseForPeerSnapshot:&own], "过期镜像不能由迟到心跳复活");
        next = [Document(@[Item()], 5) mutableCopy];
        Require(Accept(mirror, next, &own) && [mirror containsSession:Session], "过期后只能由本源更大序号的完整新快照恢复");
        Require([mirror renewLeaseForPeerSnapshot:&own], "完整恢复成功后可继续正常续租");
        Require(!Accept(mirror, next, &own), "恢复不能绕过重复序号门禁");
        Require(![mirror renewLeaseForPeerSnapshot:&other], "恢复不能绕过内核来源身份校验");
        printf("桌宠只读镜像原生回归通过：%u 项断言；未启动真实桌宠。\n", checks);
    }
    return 0;
}
