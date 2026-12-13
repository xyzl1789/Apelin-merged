// 只测试内存镜像，不建立生产 socket，不读取真实会话或偏好，不创建窗口。
#import "LPStateMirror.h"
#include <unistd.h>
#include <mach/mach.h>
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
static void ApprovalChecks(const APProcessSnapshot *own) {
    // 只测试镜像已经接纳取证结果之后的内存逻辑；不是后台认证的证据。
    APDaemonPeerSnapshot daemon = {0};
    audit_token_t audit = {0}; mach_msg_type_number_t count = TASK_AUDIT_TOKEN_COUNT;
    Require(task_info(mach_task_self(), TASK_AUDIT_TOKEN, (task_info_t)&audit, &count) == KERN_SUCCESS,
        "取得测试进程真实审计代次，避免夹具被误判为已退出");
    memcpy(daemon.auditToken, &audit, sizeof(audit));
    strlcpy(daemon.installRoot, "/", sizeof(daemon.installRoot));
    strlcpy(daemon.executable, "/fixture-only", sizeof(daemon.executable));
    Require(APDaemonPeerEqual(&daemon, &daemon), "纯内存身份满足镜像输入结构要求");
    NSString *actionID = @"A448950E-157E-42FB-BB55-FE824B8A7865";
    NSMutableDictionary *session = [Item() mutableCopy];
    session[@"approval"] = @{@"id": @"原始审批-ID", @"root": @NO, @"question": @NO};
    NSMutableDictionary *document = [Document(@[session], 1) mutableCopy];
    document[@"configurationGeneration"] = @"668CB1AE-A871-4769-8334-9A855DDA6E15";
    document[@"actions"] = @[];
    NSMutableDictionary *card = [@{@"actionID": actionID, @"sessionID": Session, @"approvalID": @"原始审批-ID",
        @"tool": @"file_edit", @"title": @"修改项目文件", @"detail": @"确认本轮已冻结的修改", @"requiresRoot": @NO,
        @"allowsSessionScope": @YES, @"multiple": @NO, @"options": @[],
        @"expiresAt": @([document[@"observedAt"] doubleValue] + 3.5)} mutableCopy];
    document[@"approvalCards"] = @[card];
    NSData *(^bytes)(id) = ^NSData *(id value) { return [NSJSONSerialization dataWithJSONObject:value options:0 error:nil]; };
    LPStateMirror *(^accepted)(NSDictionary *) = ^LPStateMirror *(NSDictionary *value) {
        LPStateMirror *candidate = [LPStateMirror new];
        Require([candidate acceptData:bytes(value) daemonSnapshot:&daemon], "合法审批卡接入真实生产镜像模型");
        return candidate;
    };
    Require(!Accept([LPStateMirror new], document, own), "主应用来源不能发布可操作审批卡");
    LPStateMirror *mirror = accepted(document);
    LPHUDPendingApproval *pending = [mirror snapshotWithPinned:nil focus:nil].pendingApproval;
    Require(!pending.reviewOnly && [pending.approvalActionID isEqual:actionID] && pending.allowsSessionScope,
        "卡片保留原配对及一次性动作票据");
    Require(![mirror queueApproval:actionID decision:AP_PET_APPROVAL_ANSWER optionMask:1] &&
        ![mirror queueApproval:actionID decision:AP_PET_APPROVAL_ONCE optionMask:1] &&
        ![mirror queueApproval:actionID decision:99 optionMask:0], "审批卡拒绝答案、额外位及未知决定");
    Require([mirror queueApproval:actionID decision:AP_PET_APPROVAL_SESSION optionMask:0], "仅显式范围卡片可排队会话许可");
    Require(![mirror queueApproval:actionID decision:AP_PET_APPROVAL_DENY optionMask:0], "排队后不能改为第二个决定");
    APPetHUDApprovalResponse response; APPetHUDClick click;
    Require(![mirror takeAction:&click daemonSnapshot:&daemon], "审批回复不能从通用动作领取");
    Require([mirror takeApproval:&response daemonSnapshot:&daemon] && response.decision == AP_PET_APPROVAL_SESSION &&
        response.optionMask == 0 && response.click.sequence == 1, "后台只领取冻结决定及票据");
    Require(![mirror takeApproval:&response daemonSnapshot:&daemon], "响应先消费，不能二次领取");
    // takeApproval 的失败路径清零输出，重新保留第一次领取的点击用于回执。
    NSUUID *identifier = [[NSUUID alloc] initWithUUIDString:actionID];
    [identifier getUUIDBytes:click.identifier]; click.sequence = 1;
    APDaemonPeerSnapshot other = daemon; other.auditToken[7]++;
    Require(![mirror acceptActionAck:&click outcome:AP_PET_ACTION_CONFIRMED daemonSnapshot:&other], "不同审计代次不能确认回复");
    Require([mirror acceptActionAck:&click outcome:AP_PET_ACTION_UNCONFIRMED daemonSnapshot:&daemon], "未知结果只结束在途状态");
    Require(![mirror queueApproval:actionID decision:AP_PET_APPROVAL_ONCE optionMask:0], "未知结果也不能重放相同票据");
    Require([mirror snapshotWithPinned:nil focus:nil].pendingApproval.reviewOnly, "已使用卡片只保留原会话回跳");

    for (NSDictionary *change in @[
        @{@"requiresRoot": @YES}, @{@"allowsSessionScope": @1}, @{@"multiple": @YES},
        @{@"expiresAt": @([document[@"observedAt"] doubleValue] + 4.1)},
        @{@"approvalID": @"别的请求"}, @{@"sessionID": NSUUID.UUID.UUIDString},
        @{@"ownerVerified": @YES}, @{@"options": @[@{@"label": @"伪造答案"}]}]) {
        NSMutableDictionary *badCard = [card mutableCopy]; [badCard addEntriesFromDictionary:change];
        NSMutableDictionary *badDocument = [document mutableCopy]; badDocument[@"approvalCards"] = @[badCard];
        Require(![[LPStateMirror new] acceptData:bytes(badDocument) daemonSnapshot:&daemon], "畸形或跨请求卡片整体拒绝");
    }
    NSMutableDictionary *duplicate = [document mutableCopy]; duplicate[@"approvalCards"] = @[card, card];
    Require(![[LPStateMirror new] acceptData:bytes(duplicate) daemonSnapshot:&daemon], "重复动作或所属会话整体拒绝");
    duplicate = [document mutableCopy]; duplicate[@"actions"] = @[@{@"id": actionID, @"kind": @"plugin", @"title": @"插件动作",
        @"expiresAt": card[@"expiresAt"]}];
    Require(![[LPStateMirror new] acceptData:bytes(duplicate) daemonSnapshot:&daemon], "审批与普通动作不能复用票据");

    mirror = accepted(document);
    Require([mirror queueApproval:actionID decision:AP_PET_APPROVAL_ONCE optionMask:0], "排队一次许可等待撤销");
    NSMutableDictionary *revoked = [document mutableCopy]; revoked[@"sequence"] = @2;
    revoked[@"configurationGeneration"] = NSUUID.UUID.UUIDString;
    Require([mirror acceptData:bytes(revoked) daemonSnapshot:&daemon] &&
        ![mirror takeApproval:&response daemonSnapshot:&daemon], "配置换代后撤销未领取回复");
    mirror = accepted(document);
    Require([mirror queueApproval:actionID decision:AP_PET_APPROVAL_DENY optionMask:0], "拒绝也走相同票据");
    revoked = [document mutableCopy]; revoked[@"sequence"] = @2; revoked[@"suppressed"] = @YES;
    Require([mirror acceptData:bytes(revoked) daemonSnapshot:&daemon] &&
        ![mirror takeApproval:&response daemonSnapshot:&daemon], "隐私隐藏时不能领取旧回复");
    mirror = accepted(document);
    Require([mirror queueApproval:actionID decision:AP_PET_APPROVAL_ONCE optionMask:0], "原请求消失前排队");
    revoked = [document mutableCopy]; revoked[@"sequence"] = @2; revoked[@"sessions"] = @[];
    revoked[@"activeWorkCount"] = @0; revoked[@"approvalCards"] = @[];
    Require([mirror acceptData:bytes(revoked) daemonSnapshot:&daemon] &&
        ![mirror takeApproval:&response daemonSnapshot:&daemon], "原审批解决后撤销未领取回复");

    session[@"status"] = @"question";
    session[@"approval"] = @{@"id": @"原始审批-ID", @"root": @NO, @"question": @YES};
    document[@"sessions"] = @[session];
    card[@"allowsSessionScope"] = @NO; card[@"questionText"] = @"选哪一项？";
    card[@"options"] = @[@{@"label": @"甲"}, @{@"label": @"乙", @"detail": @"第二项"}];
    for (NSNumber *multiple in @[@NO, @YES]) {
        card[@"multiple"] = multiple;
        for (uint32_t mask = 0; mask <= 16; ++mask) {
            mirror = accepted(document);
            BOOL expected = mask > 0 && mask < 4 && (multiple.boolValue || !(mask & (mask - 1)));
            Require([mirror queueApproval:actionID decision:AP_PET_APPROVAL_ANSWER optionMask:mask] == expected,
                "单选多选只能使用原问题范围的非空掩码");
            if (expected) Require([mirror takeApproval:&response daemonSnapshot:&daemon] && response.optionMask == mask,
                "领取时保持原始选项位序");
        }
    }
    mirror = accepted(document);
    Require(![mirror queueApproval:actionID decision:AP_PET_APPROVAL_ONCE optionMask:0] &&
        ![mirror queueApproval:actionID decision:AP_PET_APPROVAL_SESSION optionMask:0] &&
        [mirror queueApproval:actionID decision:AP_PET_APPROVAL_DENY optionMask:0], "问题可跳过，不能转换成工具授权");
    card[@"options"] = @[@{@"label": @"甲"}, @{@"label": @"甲"}];
    Require(![[LPStateMirror new] acceptData:bytes(document) daemonSnapshot:&daemon], "重复选项拒绝，避免回答歧义");
    [card removeObjectForKey:@"questionText"]; card[@"options"] = @[]; card[@"multiple"] = @NO;
    session[@"status"] = @"approval";
    session[@"approval"] = @{@"id": @"原始审批-ID", @"root": @YES, @"question": @NO};
    card[@"requiresRoot"] = @YES;
    mirror = accepted(document);
    Require(![mirror queueApproval:actionID decision:AP_PET_APPROVAL_ONCE optionMask:0] &&
        ![mirror queueApproval:actionID decision:AP_PET_APPROVAL_SESSION optionMask:0] &&
        [mirror queueApproval:actionID decision:AP_PET_APPROVAL_DENY optionMask:0], "root 只能拒绝，放行须到原会话验证");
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
        ApprovalChecks(&own);
        printf("桌宠只读镜像原生回归通过：%u 项断言；未启动真实桌宠。\n", checks);
    }
    return 0;
}
