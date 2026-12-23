// SPDX-License-Identifier: MIT
#import "LPStateMirror.h"
#import "LPSettings.h"
#include <math.h>

static BOOL Keys(NSDictionary *value, NSArray<NSString *> *required, NSArray<NSString *> *optional) {
    if (![value isKindOfClass:NSDictionary.class]) return NO;
    for (NSString *key in required) if (!value[key]) return NO;
    NSMutableSet *allowed = [NSMutableSet setWithArray:required];
    [allowed addObjectsFromArray:optional];
    for (id key in value) if (![key isKindOfClass:NSString.class] || ![allowed containsObject:key]) return NO;
    return YES;
}
static BOOL Text(id value, NSUInteger maximum) {
    if (![value isKindOfClass:NSString.class] || [value length] > maximum) return NO;
    for (NSUInteger index = 0; index < [value length]; ++index) {
        unichar ch = [value characterAtIndex:index];
        if (ch == 0 || ch == 127 || (ch < 32 && ch != '\n' && ch != '\t')) return NO;
    }
    return YES;
}
static BOOL LPIsBoolean(id value) { return value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID(); }
static BOOL Number(id value, double low, double high, BOOL integer) {
    if (!value || CFGetTypeID((__bridge CFTypeRef)value) != CFNumberGetTypeID()) return NO;
    double n = [value doubleValue];
    return isfinite(n) && n >= low && n <= high && (!integer || floor(n) == n);
}
static BOOL Identifier(id value) { return Text(value, 36) && [[NSUUID alloc] initWithUUIDString:value] != nil; }
static NSString *Status(NSString *state) {
    return @{ @"thinking": @"正在思考", @"typing": @"正在输出", @"tool": @"正在执行工具",
              @"retrying": @"正在重连", @"approval": @"等待确认", @"question": @"等待回答",
              @"idle": @"空闲", @"failed": @"运行中断", @"compacting": @"正在压缩上下文" }[state];
}
static LPMood Mood(NSString *state) {
    if ([state isEqualToString:@"approval"] || [state isEqualToString:@"question"]) return LPMoodNeedsInput;
    if ([state isEqualToString:@"tool"]) return LPMoodToolUse;
    if ([state isEqualToString:@"typing"]) return LPMoodTyping;
    if ([state isEqualToString:@"retrying"]) return LPMoodRetrying;
    if ([state isEqualToString:@"failed"]) return LPMoodSad;
    if ([state isEqualToString:@"idle"]) return LPMoodIdle;
    return LPMoodThinking;
}
static NSString *SafeSummary(NSDictionary *session) {
    NSString *state = session[@"status"];
    if ([state isEqualToString:@"tool"]) {
        NSUInteger count = [session[@"runningTools"] unsignedIntegerValue];
        return count > 1 ? [NSString stringWithFormat:@"正在执行 %lu 个工具", (unsigned long)count] : @"正在执行工具";
    }
    return @{ @"thinking": @"正在思考", @"typing": @"正在整理回复", @"retrying": @"正在恢复连接",
              @"approval": @"请回原会话查看并处理确认", @"question": @"请回原会话查看并回答问题",
              @"idle": @"暂无运行中的会话", @"failed": @"本轮任务失败，请回会话查看原因",
              @"compacting": @"正在压缩上下文" }[state];
}
static BOOL ValidApproval(id approval) {
    if (!Keys(approval, @[@"id", @"root", @"question"], @[])) return NO;
    return Text(approval[@"id"], 128) && [approval[@"id"] length] > 0 &&
        LPIsBoolean(approval[@"root"]) && LPIsBoolean(approval[@"question"]);
}
static BOOL ValidSession(id session, double observedAt) {
    if (!Keys(session, @[@"sessionID", @"title", @"status", @"working"],
              @[@"project", @"approval", @"summary", @"runningTools", @"updatedAt", @"completedAt", @"prop"])) return NO;
    if (!Identifier(session[@"sessionID"]) || !Text(session[@"title"], 160) || ![session[@"title"] length] ||
        !Text(session[@"status"], 16) || !Status(session[@"status"]) || !LPIsBoolean(session[@"working"])) return NO;
    if (session[@"project"] && !Text(session[@"project"], 120)) return NO;
    BOOL working = [session[@"working"] boolValue];
    BOOL pending = [session[@"status"] isEqualToString:@"approval"] || [session[@"status"] isEqualToString:@"question"];
    if (pending != (session[@"approval"] != nil)) return NO;
    if (pending && (!working || !ValidApproval(session[@"approval"]) ||
        [session[@"approval"][@"question"] boolValue] != [session[@"status"] isEqualToString:@"question"])) return NO;
    if (session[@"runningTools"] && !Number(session[@"runningTools"], 0, 32, YES)) return NO;
    if (session[@"prop"] && (!working || ![session[@"status"] isEqual:@"tool"] ||
        [session[@"runningTools"] unsignedIntegerValue] != 1 || !Text(session[@"prop"], 8) ||
        ![@[@"book", @"pencil", @"lens", @"hammer", @"terminal", @"parcel", @"branch", @"globe", @"wrench"] containsObject:session[@"prop"]])) return NO;
    if (session[@"updatedAt"] && !Number(session[@"updatedAt"], 0, observedAt, NO)) return NO;
    if (session[@"completedAt"] && (working || ![session[@"status"] isEqualToString:@"idle"] ||
        !Number(session[@"completedAt"], 0, observedAt, NO) || !session[@"updatedAt"])) return NO;
    if (session[@"summary"]) {
        if (!Text(session[@"summary"], 100)) return NO;
        NSString *text = session[@"summary"];
        BOOL allowed = [text isEqualToString:SafeSummary(session)] ||
            ([session[@"status"] isEqualToString:@"retrying"] && [text isEqualToString:@"正在等待网络"]) ||
            ([session[@"status"] isEqualToString:@"failed"] && [text isEqualToString:@"任务已中断，请回会话检查"]) ||
            ([session[@"status"] isEqualToString:@"idle"] && !working &&
             ((session[@"completedAt"] && [text isEqualToString:@"本轮任务已完成，请回会话查看结果"]) ||
              (!session[@"completedAt"] && [text isEqualToString:@"任务已停止"])));
        if (!allowed) return NO;
    }
    return YES;
}
static BOOL ASCIIName(NSString *value, NSUInteger limit) {
    if (!Text(value, limit) || !value.length) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"];
    return [value rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}
static BOOL ValidPluginBubble(id value, double observedAt) {
    if (!Keys(value, @[@"id", @"pluginID", @"instanceID", @"reviewDigest", @"text", @"duration", @"expiresAt"], @[@"leaseExpiresAt"])) return NO;
    NSString *digest = value[@"reviewDigest"];
    if (!Identifier(value[@"id"]) || !Identifier(value[@"instanceID"]) || !ASCIIName(value[@"pluginID"], 128) ||
        !Text(digest, 64) || digest.length != 64 ||
        [digest rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"].invertedSet].location != NSNotFound ||
        !Text(value[@"text"], 160) || ![value[@"text"] length] ||
        !Number(value[@"duration"], 0.5, 15, NO) || !Number(value[@"expiresAt"], 0, observedAt + [value[@"duration"] doubleValue], NO)) return NO;
    if (value[@"leaseExpiresAt"] && !Number(value[@"leaseExpiresAt"], 0, observedAt + 3, NO)) return NO;
    return YES;
}
static double Age(NSDictionary *entry, double now) { return entry[@"updatedAt"] ? now - [entry[@"updatedAt"] doubleValue] : 0; }
static BOOL Failed(NSDictionary *entry, double now) {
    return ![entry[@"working"] boolValue] && [entry[@"status"] isEqualToString:@"failed"] && Age(entry, now) < 30;
}
static BOOL Completed(NSDictionary *entry, double now) {
    return ![entry[@"working"] boolValue] && entry[@"completedAt"] && now - [entry[@"completedAt"] doubleValue] < 4;
}
static NSDictionary *Match(NSArray *entries, NSString *sessionID) {
    for (NSDictionary *entry in entries) if ([entry[@"sessionID"] isEqualToString:sessionID]) return entry;
    return nil;
}

static BOOL ValidAction(id value, NSArray *sessions, double observedAt) {
    if (!Keys(value, @[@"id", @"kind", @"title", @"expiresAt"], @[@"sessionID"]) ||
        !Identifier(value[@"id"]) || !Text(value[@"title"], 80) || ![value[@"title"] length] ||
        !Number(value[@"expiresAt"], observedAt, observedAt + 4, NO)) return NO;
    NSString *kind = value[@"kind"];
    if ([kind isEqual:@"stop"]) {
        NSDictionary *session = Match(sessions, value[@"sessionID"]);
        return Identifier(value[@"sessionID"]) && [session[@"working"] boolValue] && [value[@"title"] isEqual:@"停止任务"];
    }
    if (value[@"sessionID"]) return NO;
    if ([kind isEqual:@"passThrough"]) return [value[@"title"] isEqual:@"切换为触摸穿透"];
    return [kind isEqual:@"plugin"];
}

static BOOL ValidApprovalCard(id card, NSArray *sessions, double observedAt) {
    if (!Keys(card, @[@"actionID", @"sessionID", @"approvalID", @"tool", @"title", @"detail", @"allowsSessionScope",
                      @"requiresRoot", @"options", @"multiple", @"expiresAt"], @[@"questionText"]) ||
        !Identifier(card[@"actionID"]) || !Identifier(card[@"sessionID"]) ||
        !Text(card[@"approvalID"], 128) || ![card[@"approvalID"] length] || !Text(card[@"tool"], 256) ||
        !Text(card[@"title"], 320) || ![card[@"title"] length] || !Text(card[@"detail"], 440) ||
        !LPIsBoolean(card[@"allowsSessionScope"]) || !LPIsBoolean(card[@"requiresRoot"]) ||
        !LPIsBoolean(card[@"multiple"]) || !Number(card[@"expiresAt"], observedAt, observedAt + 4, NO) ||
        ![card[@"options"] isKindOfClass:NSArray.class] || [card[@"options"] count] > 4) return NO;
    NSDictionary *session = Match(sessions, card[@"sessionID"]), *approval = session[@"approval"];
    if (![session[@"working"] boolValue] || ![approval[@"id"] isEqual:card[@"approvalID"]] ||
        [approval[@"root"] boolValue] != [card[@"requiresRoot"] boolValue]) return NO;
    BOOL question = [approval[@"question"] boolValue], root = [card[@"requiresRoot"] boolValue];
    if (root && [card[@"allowsSessionScope"] boolValue]) return NO;
    if (!question) return !card[@"questionText"] && [card[@"options"] count] == 0 && ![card[@"multiple"] boolValue];
    if (root || [card[@"allowsSessionScope"] boolValue] || !Text(card[@"questionText"], 600) ||
        ![card[@"questionText"] length] || [card[@"options"] count] < 2) return NO;
    NSMutableSet *seen = [NSMutableSet new];
    for (id option in card[@"options"]) {
        if (!Keys(option, @[@"label"], @[@"detail"]) || !Text(option[@"label"], 120) || ![option[@"label"] length] ||
            (option[@"detail"] && !Text(option[@"detail"], 320)) || [seen containsObject:option[@"label"]]) return NO;
        [seen addObject:option[@"label"]];
    }
    return YES;
}

@implementation LPStateMirror {
    NSDictionary *_document;
    APProcessSnapshot _source;
    BOOL _hasSource;
    APDaemonPeerSnapshot _daemonSource;
    BOOL _hasDaemonSource;
    NSString *_epoch;
    double _sequence;
    double _receivedAt;
    double _idleSince;
    NSMutableSet<NSString *> *_usedActions;
    NSDictionary *_inflightAction;
    APPetHUDClick _inflightClick;
    uint64_t _clickSequence;
    BOOL _queuedAction, _hasInflight, _inflightApproval;
    uint32_t _approvalDecision, _approvalMask;
    double _inflightDeadline, _feedbackUntil;
    NSString *_actionFeedback;
    NSString *_inflightEpoch, *_inflightGeneration;
    APDaemonPeerSnapshot _actionDaemonSource;
    // 插件的领取回执释放点击队列。剩下的记录只能确认结果，不能再派发动作。
    APPetHUDClick _pluginReceipt;
    double _pluginReceiptDeadline;
}
- (BOOL)acceptData:(NSData *)data peerSnapshot:(const APProcessSnapshot *)peer {
    if (!peer || peer->pid <= 1 || !peer->startedAtSeconds) return NO;
    return [self acceptData:data process:peer daemon:NULL];
}
- (BOOL)acceptData:(NSData *)data daemonSnapshot:(const APDaemonPeerSnapshot *)peer {
    if (!peer || !APDaemonPeerEqual(peer, peer)) return NO;
    return [self acceptData:data process:NULL daemon:peer];
}
- (BOOL)acceptData:(NSData *)data process:(const APProcessSnapshot *)peer daemon:(const APDaemonPeerSnapshot *)daemon {
    if (!data.length || data.length > 65536 || (!!peer == !!daemon)) return NO;
    // 身份只能由控制层提供；JSON 不能声明角色、PID 或设备所有者确认。
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (!Keys(root, @[@"version", @"epoch", @"sequence", @"observedAt", @"connected", @"activeWorkCount", @"sessions"], @[@"pluginBubble", @"configurationGeneration", @"actions", @"suppressed", @"approvalCards"])) return NO;
    double now = NSProcessInfo.processInfo.systemUptime;
    if (!Number(root[@"version"], 1, 1, YES) || !Identifier(root[@"epoch"]) ||
        !Number(root[@"sequence"], 1, 9007199254740991.0, YES) || !Number(root[@"observedAt"], 0, now, NO) ||
        now - [root[@"observedAt"] doubleValue] >= 8 || !LPIsBoolean(root[@"connected"]) ||
        !Number(root[@"activeWorkCount"], 0, 1000000, YES) || ![root[@"sessions"] isKindOfClass:NSArray.class] ||
        [root[@"sessions"] count] > 24) return NO;
    if (![root[@"connected"] boolValue] && ([root[@"sessions"] count] || [root[@"activeWorkCount"] doubleValue] != 0 || root[@"pluginBubble"])) return NO;
    if (root[@"suppressed"] && !LPIsBoolean(root[@"suppressed"])) return NO;
    if (root[@"pluginBubble"] && !ValidPluginBubble(root[@"pluginBubble"], [root[@"observedAt"] doubleValue])) return NO;
    NSMutableSet *seen = [NSMutableSet new];
    NSUInteger visibleWork = 0;
    for (id session in root[@"sessions"]) {
        if (!ValidSession(session, [root[@"observedAt"] doubleValue])) return NO;
        NSUUID *identifier = [[NSUUID alloc] initWithUUIDString:session[@"sessionID"]];
        if ([seen containsObject:identifier]) return NO;
        [seen addObject:identifier];
        if ([session[@"working"] boolValue]) visibleWork++;
    }
    if (visibleWork > [root[@"activeWorkCount"] unsignedIntegerValue]) return NO;
    if (root[@"actions"] || root[@"configurationGeneration"]) {
        if (!daemon || ![root[@"connected"] boolValue] || !Identifier(root[@"configurationGeneration"]) ||
            ![root[@"actions"] isKindOfClass:NSArray.class] || [root[@"actions"] count] > 29) return NO;
        NSMutableSet *actionIDs = [NSMutableSet new], *stops = [NSMutableSet new];
        NSUInteger plugins = 0, passThroughActions = 0;
        for (id action in root[@"actions"]) {
            if (!ValidAction(action, root[@"sessions"], [root[@"observedAt"] doubleValue]) || [actionIDs containsObject:action[@"id"]]) return NO;
            [actionIDs addObject:action[@"id"]];
            if ([action[@"kind"] isEqual:@"stop"]) {
                if ([stops containsObject:action[@"sessionID"]]) return NO;
                [stops addObject:action[@"sessionID"]];
            } else if ([action[@"kind"] isEqual:@"passThrough"]) {
                if (++passThroughActions > 1) return NO;
            } else if (++plugins > 4) return NO;
        }
    }
    if (root[@"approvalCards"]) {
        if (!daemon || ![root[@"connected"] boolValue] || !Identifier(root[@"configurationGeneration"]) ||
            ![root[@"approvalCards"] isKindOfClass:NSArray.class] || [root[@"approvalCards"] count] > 24) return NO;
        NSMutableSet *ids = [NSMutableSet new], *owners = [NSMutableSet new];
        for (id card in root[@"approvalCards"]) {
            if (!ValidApprovalCard(card, root[@"sessions"], [root[@"observedAt"] doubleValue]) ||
                [ids containsObject:card[@"actionID"]] || [owners containsObject:card[@"sessionID"]]) return NO;
            for (NSDictionary *action in root[@"actions"]) if ([action[@"id"] isEqual:card[@"actionID"]]) return NO;
            [ids addObject:card[@"actionID"]]; [owners addObject:card[@"sessionID"]];
        }
    }
    @synchronized (self) {
        BOOL sameSource = daemon ? _hasDaemonSource && APDaemonPeerEqual(&_daemonSource, daemon)
                                 : _hasSource && APProcessSnapshotEqual(&_source, peer);
        // 已绑定后台后绝不退回主应用源；后台重启也须取得旧审计代次已消失的内核证据。
        if (_hasDaemonSource && (!daemon || (!sameSource && !APDaemonPeerHasExited(&_daemonSource)))) return NO;
        if (_hasSource && !sameSource && !APProcessSnapshotHasExited(&_source)) return NO;
        if (sameSource && (![_epoch isEqualToString:root[@"epoch"]] || [root[@"sequence"] doubleValue] <= _sequence)) return NO;
        // 同一后台换 epoch 已在上面拒绝。换源、换代、断线或隐藏时，原结果不再有效。
        if (!sameSource || ![_document[@"configurationGeneration"] isEqual:root[@"configurationGeneration"]] ||
            ![root[@"connected"] boolValue] || [root[@"suppressed"] boolValue]) {
            _pluginReceiptDeadline = 0;
            if (_hasInflight) [self invalidateQueuedAction];
        }
        if (daemon) { _daemonSource = *daemon; _hasDaemonSource = YES; _hasSource = NO; }
        else { _source = *peer; _hasSource = YES; }
        _epoch = [root[@"epoch"] copy];
        _sequence = [root[@"sequence"] doubleValue];
        _receivedAt = [root[@"observedAt"] doubleValue];
        if (!_idleSince || visibleWork) _idleSince = now;
        _document = root;
    }
    return YES;
}
- (BOOL)renewLeaseForPeerSnapshot:(const APProcessSnapshot *)peer {
    if (!peer || peer->pid <= 1 || !peer->startedAtSeconds) return NO;
    @synchronized (self) {
        if (!_document || !_hasSource || !APProcessSnapshotEqual(&_source, peer) ||
            APProcessSnapshotHasExited(&_source) || ![_document[@"connected"] boolValue]) return NO;
        double now = NSProcessInfo.processInfo.systemUptime;
        double age = now - _receivedAt;
        if (!isfinite(age) || age < 0 || age >= 8) return NO;
        _receivedAt = now;
        return YES;
    }
}
- (BOOL)renewLeaseForDaemonSnapshot:(const APDaemonPeerSnapshot *)peer {
    if (!peer) return NO;
    @synchronized (self) {
        if (!_document || !_hasDaemonSource || !APDaemonPeerEqual(&_daemonSource, peer) ||
            APDaemonPeerHasExited(&_daemonSource) || ![_document[@"connected"] boolValue]) return NO;
        double now = NSProcessInfo.processInfo.systemUptime;
        double age = now - _receivedAt;
        if (!isfinite(age) || age < 0 || age >= 8) return NO;
        _receivedAt = now;
        return YES;
    }
}
- (NSDictionary *)freshDocument {
    if (!_document || (!_hasSource && !_hasDaemonSource) ||
        (_hasDaemonSource ? APDaemonPeerHasExited(&_daemonSource) : APProcessSnapshotHasExited(&_source))) return nil;
    double age = NSProcessInfo.processInfo.systemUptime - _receivedAt;
    if (!isfinite(age) || age < 0 || age >= 8) return nil;
    return [_document[@"connected"] boolValue] ? _document : nil;
}
- (BOOL)containsSession:(NSString *)session {
    @synchronized (self) { return Match([self freshDocument][@"sessions"], session) != nil; }
}
- (BOOL)containsApproval:(NSString *)approval session:(NSString *)session {
    @synchronized (self) {
        NSDictionary *entry = Match([self freshDocument][@"sessions"], session);
        return [entry[@"working"] boolValue] && [entry[@"approval"][@"id"] isEqualToString:approval];
    }
}
- (NSDictionary *)currentAction:(NSString *)actionID {
    NSDictionary *document = [self freshDocument];
    if (!_hasDaemonSource || !document || [document[@"suppressed"] boolValue]) return nil;
    double now = NSProcessInfo.processInfo.systemUptime;
    for (NSDictionary *action in document[@"actions"]) {
        if ([action[@"id"] isEqual:actionID] && [action[@"expiresAt"] doubleValue] > now) return action;
    }
    return nil;
}
- (NSDictionary *)currentApprovalCard:(NSString *)actionID {
    NSDictionary *document = [self freshDocument];
    if (!_hasDaemonSource || !document || [document[@"suppressed"] boolValue]) return nil;
    double now = NSProcessInfo.processInfo.systemUptime;
    for (NSDictionary *card in document[@"approvalCards"]) {
        if ([card[@"actionID"] isEqual:actionID] && [card[@"expiresAt"] doubleValue] > now) return card;
    }
    return nil;
}
- (BOOL)queueApproval:(NSString *)actionID decision:(uint32_t)decision optionMask:(uint32_t)optionMask {
    @synchronized (self) {
        double now = NSProcessInfo.processInfo.systemUptime;
        if (_hasInflight && now >= _inflightDeadline) [self invalidateQueuedAction];
        NSDictionary *card = [self currentApprovalCard:actionID];
        if (!card || _hasInflight || _usedActions.count >= 4096 || [_usedActions containsObject:actionID] ||
            _clickSequence >= 9007199254740991ULL) return NO;
        BOOL question = card[@"questionText"] != nil;
        if (decision == AP_PET_APPROVAL_DENY) { if (optionMask) return NO; }
        else if (decision == AP_PET_APPROVAL_ONCE || decision == AP_PET_APPROVAL_SESSION) {
            if (question || optionMask || [card[@"requiresRoot"] boolValue] ||
                (decision == AP_PET_APPROVAL_SESSION && ![card[@"allowsSessionScope"] boolValue])) return NO;
        } else if (decision == AP_PET_APPROVAL_ANSWER) {
            NSUInteger count = [card[@"options"] count];
            if (!question || !optionMask || optionMask > 15 || optionMask >> count ||
                (![card[@"multiple"] boolValue] && (optionMask & (optionMask - 1)))) return NO;
        } else return NO;
        NSUUID *identifier = [[NSUUID alloc] initWithUUIDString:actionID];
        if (!identifier) return NO;
        if (!_usedActions) _usedActions = [NSMutableSet new];
        [_usedActions addObject:actionID];
        [identifier getUUIDBytes:_inflightClick.identifier]; _inflightClick.sequence = ++_clickSequence;
        _inflightAction = @{@"id": actionID, @"kind": @"approval"};
        _inflightEpoch = _epoch; _inflightGeneration = _document[@"configurationGeneration"];
        _actionDaemonSource = _daemonSource;
        _inflightApproval = YES; _approvalDecision = decision; _approvalMask = optionMask;
        _queuedAction = YES; _hasInflight = YES; _inflightDeadline = now + 8;
        _actionFeedback = @"回复已排队，等待原会话确认"; _feedbackUntil = now + 12;
        return YES;
    }
}
- (BOOL)takeApproval:(APPetHUDApprovalResponse *)response daemonSnapshot:(const APDaemonPeerSnapshot *)peer {
    if (!response || !peer) return NO;
    memset(response, 0, sizeof(*response));
    @synchronized (self) {
        if (!_hasInflight || !_queuedAction || !_inflightApproval) return NO;
        BOOL current = [self currentApprovalCard:_inflightAction[@"id"]] != nil &&
            APDaemonPeerEqual(&_actionDaemonSource, peer) && [_epoch isEqual:_inflightEpoch] &&
            [_document[@"configurationGeneration"] isEqual:_inflightGeneration] &&
            NSProcessInfo.processInfo.systemUptime < _inflightDeadline;
        if (!current) { [self invalidateQueuedAction]; return NO; }
        _queuedAction = NO;
        response->click = _inflightClick; response->decision = _approvalDecision; response->optionMask = _approvalMask;
        return YES; // 先消费再发送，丢失应答不重新发。
    }
}
- (void)invalidateQueuedAction {
    @synchronized (self) {
        if (!_hasInflight) return;
        _hasInflight = NO; _queuedAction = NO;
        _actionFeedback = @"操作结果尚未确认，不会自动重试";
        _feedbackUntil = NSProcessInfo.processInfo.systemUptime + 4;
    }
}
- (BOOL)queueAction:(NSString *)actionID {
    @synchronized (self) {
        double now = NSProcessInfo.processInfo.systemUptime;
        if (_hasInflight && now >= _inflightDeadline) [self invalidateQueuedAction];
        NSDictionary *action = [self currentAction:actionID];
        if (!action || _hasInflight || _clickSequence >= 9007199254740991ULL ||
            (now < _pluginReceiptDeadline && [action[@"kind"] isEqual:@"plugin"]) ||
            _usedActions.count >= 4096 || [_usedActions containsObject:actionID]) return NO;
        NSUUID *identifier = [[NSUUID alloc] initWithUUIDString:actionID];
        if (!identifier) return NO;
        if (!_usedActions) _usedActions = [NSMutableSet new];
        [_usedActions addObject:actionID];
        [identifier getUUIDBytes:_inflightClick.identifier]; _inflightClick.sequence = ++_clickSequence;
        _inflightApproval = NO;
        _inflightAction = action; _inflightEpoch = _epoch; _inflightGeneration = _document[@"configurationGeneration"];
        _actionDaemonSource = _daemonSource;
        _queuedAction = YES; _hasInflight = YES; _inflightDeadline = now + 8;
        _actionFeedback = @"操作已排队，结果尚未确认"; _feedbackUntil = now + 12;
        return YES;
    }
}
- (BOOL)takeAction:(APPetHUDClick *)click daemonSnapshot:(const APDaemonPeerSnapshot *)peer {
    if (!click || !peer) return NO;
    memset(click, 0, sizeof(*click));
    @synchronized (self) {
        if (!_hasInflight || !_queuedAction || _inflightApproval) return NO;
        BOOL current = [self currentAction:_inflightAction[@"id"]] != nil &&
            APDaemonPeerEqual(&_actionDaemonSource, peer) && [_epoch isEqual:_inflightEpoch] &&
            [_document[@"configurationGeneration"] isEqual:_inflightGeneration] && NSProcessInfo.processInfo.systemUptime < _inflightDeadline;
        if (!current) { [self invalidateQueuedAction]; return NO; }
        _queuedAction = NO; *click = _inflightClick;
        return YES; // 先消费再发送；丢包不重放。
    }
}
- (BOOL)matchesInflight:(const APPetHUDClick *)click {
    return click && _hasInflight && !_queuedAction && _inflightClick.sequence == click->sequence &&
        memcmp(_inflightClick.identifier, click->identifier, 16) == 0 && [self freshDocument] &&
        [_epoch isEqual:_inflightEpoch] && [_document[@"configurationGeneration"] isEqual:_inflightGeneration] &&
        NSProcessInfo.processInfo.systemUptime < _inflightDeadline;
}
- (BOOL)acceptActionAck:(const APPetHUDClick *)click outcome:(uint32_t)outcome daemonSnapshot:(const APDaemonPeerSnapshot *)peer {
    if (!click || !peer || outcome < AP_PET_ACTION_REQUESTED || outcome > AP_PET_ACTION_REJECTED) return NO;
    @synchronized (self) {
        double now = NSProcessInfo.processInfo.systemUptime;
        if (now < _pluginReceiptDeadline && click->sequence == _pluginReceipt.sequence) {
            // 换源或换代已在接纳镜像时撤销记录，仍须复核当前连接和不可复用的点击标识。
            if ((outcome != AP_PET_ACTION_CONFIRMED && outcome != AP_PET_ACTION_UNCONFIRMED) ||
                memcmp(click->identifier, _pluginReceipt.identifier, sizeof(click->identifier)) != 0 ||
                !_hasDaemonSource || !APDaemonPeerEqual(&_daemonSource, peer) || ![self freshDocument]) return NO;
            _pluginReceiptDeadline = 0;
            if (click->sequence == _clickSequence) {
                _actionFeedback = outcome == AP_PET_ACTION_CONFIRMED ? @"操作已执行" : @"操作结果尚未确认，不会自动重试";
                _feedbackUntil = now + 4;
            }
            return YES;
        }
        if (![self matchesInflight:click] || !APDaemonPeerEqual(&_actionDaemonSource, peer)) return NO;
        if ([_inflightAction[@"kind"] isEqual:@"plugin"]) {
            if (outcome == AP_PET_ACTION_CONFIRMED) return NO;
            if (outcome == AP_PET_ACTION_REQUESTED) {
                if (now < _pluginReceiptDeadline || ![self currentAction:_inflightAction[@"id"]]) return NO;
                _pluginReceipt = *click;
                _pluginReceiptDeadline = _inflightDeadline;
            }
        }
        if (outcome == AP_PET_ACTION_REQUESTED) {
            if ([_inflightAction[@"kind"] isEqual:@"passThrough"]) {
                _actionFeedback = @"已受理穿透切换，正在等待新窗口就绪";
                _feedbackUntil = NSProcessInfo.processInfo.systemUptime + 4;
                if (!LPSaveInteractive(NO)) return NO;
                _hasInflight = NO;
                return YES;
            }
            _actionFeedback = @"已领取动作，等待结果";
        } else if (outcome == AP_PET_ACTION_CONFIRMED) _actionFeedback = @"操作已执行";
        else if (outcome == AP_PET_ACTION_REJECTED) _actionFeedback = @"操作已失效，请重新打开菜单";
        else _actionFeedback = @"操作结果尚未确认，不会自动重试";
        _hasInflight = NO; _feedbackUntil = NSProcessInfo.processInfo.systemUptime + 4;
        return YES;
    }
}

- (LPHUDResolvedSnapshot *)snapshotWithPinned:(NSString *)pinned focus:(NSString *)focus {
    @synchronized (self) {
        LPHUDResolvedSnapshot *result = [LPHUDResolvedSnapshot new];
        result.mood = LPMoodIdle; result.headline = @"Apelin 桌宠";
        result.marqueeText = @"会话状态未连接或已过期";
        result.activeSessions = @[]; result.pluginActions = @[];
        double instant = NSProcessInfo.processInfo.systemUptime;
        if (_hasInflight && instant >= _inflightDeadline) [self invalidateQueuedAction];
        if (instant < _feedbackUntil) result.actionFeedback = _actionFeedback;
        NSDictionary *document = [self freshDocument];
        if (!document) return result;
        result.suppressed = [document[@"suppressed"] boolValue];
        double now = instant;
        NSMutableDictionary *stopActions = [NSMutableDictionary new];
        NSMutableArray *pluginActions = [NSMutableArray new];
        NSString *passThroughActionID = nil;
        if (!_hasInflight && !result.suppressed) for (NSDictionary *action in document[@"actions"]) {
            if ([action[@"expiresAt"] doubleValue] <= now || [_usedActions containsObject:action[@"id"]]) continue;
            if ([action[@"kind"] isEqual:@"stop"]) stopActions[action[@"sessionID"]] = action[@"id"];
            else if ([action[@"kind"] isEqual:@"plugin"]) {
                if (now < _pluginReceiptDeadline) continue;
                LPHUDPluginAction *item = [LPHUDPluginAction new];
                item.pluginID = @""; item.actionID = action[@"id"]; item.title = action[@"title"];
                [pluginActions addObject:item];
            } else if ([action[@"kind"] isEqual:@"passThrough"]) passThroughActionID = action[@"id"];
        }
        result.pluginActions = pluginActions;
        result.passThroughActionID = passThroughActionID;
        NSArray *sessions = [document[@"sessions"] sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            double first = [a[@"updatedAt"] doubleValue], second = [b[@"updatedAt"] doubleValue];
            if (first != second) return first > second ? NSOrderedAscending : NSOrderedDescending;
            return [a[@"sessionID"] compare:b[@"sessionID"]];
        }];
        NSMutableArray *active = [NSMutableArray new], *waiting = [NSMutableArray new], *failures = [NSMutableArray new], *completed = [NSMutableArray new], *stopped = [NSMutableArray new];
        NSMutableArray *menu = [NSMutableArray new];
        for (NSDictionary *entry in sessions) {
            if ([entry[@"working"] boolValue]) {
                [active addObject:entry];
                LPHUDMenuSessionItem *item = [LPHUDMenuSessionItem new];
                item.sessionID = entry[@"sessionID"]; item.title = entry[@"title"]; item.project = entry[@"project"];
                item.statusLabel = Status(entry[@"status"]); item.isWorking = YES;
                item.stopActionID = stopActions[entry[@"sessionID"]];
                item.waitingApproval = entry[@"approval"] != nil; item.isFailed = NO;
                [menu addObject:item];
                if (entry[@"approval"]) [waiting addObject:entry];
            } else if (Failed(entry, now)) [failures addObject:entry];
            else if (Completed(entry, now)) [completed addObject:entry];
            else if ([entry[@"status"] isEqualToString:@"idle"] && [entry[@"summary"] isEqualToString:@"任务已停止"] && Age(entry, now) < 4) [stopped addObject:entry];
        }
        NSDictionary *selected = nil;
        if (waiting.count) selected = Match(waiting, pinned) ?: Match(waiting, focus) ?: waiting.firstObject;
        else selected = Match(active, pinned) ?: Match(active, focus) ?: active.firstObject ?: failures.firstObject ?: completed.firstObject ?: stopped.firstObject;
        if (!waiting.count && !pinned.length && failures.count && Age(failures.firstObject, now) < 8) selected = failures.firstObject;
        result.activeSessions = menu;
        NSUInteger count = [document[@"activeWorkCount"] unsignedIntegerValue];
        result.badgeUrgent = waiting.count > 0 || failures.count > 0;
        result.badgeText = waiting.count ? ([selected[@"status"] isEqualToString:@"question"] ? @"?" : @"!") :
            (failures.count ? @"!" : (count > 1 ? [NSString stringWithFormat:@"%lu", (unsigned long)count] : nil));
        result.marqueeText = @"暂无运行中的会话";
        if (!active.count && now - _idleSince >= 90) result.mood = LPMoodSleeping;
        if (selected) {
            result.focusSessionID = selected[@"sessionID"]; result.headline = selected[@"title"];
            result.marqueeText = selected[@"summary"] ?: SafeSummary(selected);
            result.mood = [selected[@"working"] boolValue] ? Mood(selected[@"status"]) : (Failed(selected, now) ? LPMoodSad : (Completed(selected, now) ? LPMoodHappy : LPMoodIdle));
            if (result.mood == LPMoodToolUse && [selected[@"runningTools"] unsignedIntegerValue] > 1) result.mood = LPMoodWaitingTool;
            if (result.mood == LPMoodToolUse) result.workProp = selected[@"prop"] ?: @"wrench";
            else if (result.mood == LPMoodThinking && [selected[@"status"] isEqual:@"compacting"]) result.workProp = @"compress";
            if (Completed(selected, now)) result.focusCompletedAt = [selected[@"completedAt"] doubleValue];
            NSDictionary *approval = selected[@"approval"];
            if (approval) {
                LPHUDPendingApproval *pending = [LPHUDPendingApproval new];
                pending.sessionID = selected[@"sessionID"]; pending.approvalID = approval[@"id"];
                pending.sessionTitle = selected[@"title"]; pending.tool = @"";
                pending.requiresRoot = [approval[@"root"] boolValue]; pending.allowsSessionScope = NO; pending.reviewOnly = YES;
                pending.title = [approval[@"question"] boolValue] ? @"会话正在等待回答" : (pending.requiresRoot ? @"需要设备所有者确认" : @"会话正在等待确认");
                pending.detail = @"请回到原会话查看完整内容并处理；桌宠不会代替你批准、拒绝或作答。";
                pending.questionOptions = @[];
                if (!_hasInflight) for (NSDictionary *card in document[@"approvalCards"]) {
                    if (![card[@"sessionID"] isEqual:pending.sessionID] || ![card[@"approvalID"] isEqual:pending.approvalID] ||
                        [card[@"expiresAt"] doubleValue] <= now || [_usedActions containsObject:card[@"actionID"]]) continue;
                    pending.reviewOnly = NO; pending.approvalActionID = card[@"actionID"];
                    pending.tool = card[@"tool"]; pending.title = card[@"title"]; pending.detail = card[@"detail"];
                    pending.allowsSessionScope = [card[@"allowsSessionScope"] boolValue];
                    pending.questionText = card[@"questionText"]; pending.questionMultiple = [card[@"multiple"] boolValue];
                    NSMutableArray *options = [NSMutableArray new];
                    for (NSDictionary *option in card[@"options"]) {
                        LPHUDQuestionOption *item = [LPHUDQuestionOption new];
                        item.label = option[@"label"]; item.detail = option[@"detail"]; [options addObject:item];
                    }
                    pending.questionOptions = options;
                    break;
                }
                result.pendingApproval = pending;
            }
        }
        for (NSDictionary *entry in completed) {
            if (![entry[@"sessionID"] isEqualToString:selected[@"sessionID"]] && now - [entry[@"completedAt"] doubleValue] < 3) {
                result.celebrationFlash = YES; break;
            }
        }
        NSDictionary *bubble = document[@"pluginBubble"];
        if (bubble && [bubble[@"expiresAt"] doubleValue] > now &&
            (!bubble[@"leaseExpiresAt"] || [bubble[@"leaseExpiresAt"] doubleValue] > now)) {
            // 此身份只用于失效/展示去重，不授予动作或批准能力。
            result.pluginBubbleID = [NSString stringWithFormat:@"%@/%@/%@/%@", bubble[@"pluginID"], bubble[@"instanceID"], bubble[@"reviewDigest"], bubble[@"id"]];
            result.pluginBubbleText = bubble[@"text"];
            result.pluginBubbleDuration = [bubble[@"duration"] doubleValue];
            result.pluginBubbleExpiresAt = [bubble[@"expiresAt"] doubleValue];
            result.pluginBubbleLeaseExpiresAt = bubble[@"leaseExpiresAt"] ? [bubble[@"leaseExpiresAt"] doubleValue] : result.pluginBubbleExpiresAt;
        }
        return result;
    }
}
@end
