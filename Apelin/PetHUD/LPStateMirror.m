// SPDX-License-Identifier: MIT
#import "LPStateMirror.h"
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
        if (ch == 0 || (ch < 32 && ch != '\n' && ch != '\t')) return NO;
    }
    return YES;
}
static BOOL LPIsBoolean(id value) { return value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID(); }
static BOOL Number(id value, double low, double high, BOOL integer) {
    if (!value || CFGetTypeID((__bridge CFTypeRef)value) != CFNumberGetTypeID()) return NO;
    double n = [value doubleValue];
    return isfinite(n) && n >= low && n <= high && (!integer || floor(n) == n);
}
static BOOL Identifier(id value) {
    return Text(value, 36) && [[NSUUID alloc] initWithUUIDString:value] != nil;
}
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
static BOOL ValidApproval(id approval) {
    if (!Keys(approval, @[@"id", @"root", @"question"], @[])) return NO;
    return Text(approval[@"id"], 128) && [approval[@"id"] length] > 0 &&
        LPIsBoolean(approval[@"root"]) && LPIsBoolean(approval[@"question"]);
}
static BOOL ValidSession(id session) {
    if (!Keys(session, @[@"sessionID", @"title", @"status", @"working"], @[@"project", @"approval"])) return NO;
    if (!Identifier(session[@"sessionID"]) || !Text(session[@"title"], 160) || ![session[@"title"] length] ||
        !Text(session[@"status"], 16) || !Status(session[@"status"]) || !LPIsBoolean(session[@"working"])) return NO;
    if (session[@"project"] && !Text(session[@"project"], 120)) return NO;
    BOOL pending = [session[@"status"] isEqualToString:@"approval"] || [session[@"status"] isEqualToString:@"question"];
    if (pending != (session[@"approval"] != nil)) return NO;
    if (pending && (![session[@"working"] boolValue] || !ValidApproval(session[@"approval"]) ||
        [session[@"approval"][@"question"] boolValue] != [session[@"status"] isEqualToString:@"question"])) return NO;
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
    if (!Keys(root, @[@"version", @"epoch", @"sequence", @"observedAt", @"connected", @"activeWorkCount", @"sessions"], @[])) return NO;
    double now = NSProcessInfo.processInfo.systemUptime;
    if (!Number(root[@"version"], 1, 1, YES) || !Identifier(root[@"epoch"]) ||
        !Number(root[@"sequence"], 1, 9007199254740991.0, YES) || !Number(root[@"observedAt"], 0, now, NO) ||
        now - [root[@"observedAt"] doubleValue] >= 8 || !LPIsBoolean(root[@"connected"]) ||
        !Number(root[@"activeWorkCount"], 0, 1000000, YES) || ![root[@"sessions"] isKindOfClass:NSArray.class] ||
        [root[@"sessions"] count] > 24) return NO;
    if (![root[@"connected"] boolValue] && ([root[@"sessions"] count] || [root[@"activeWorkCount"] doubleValue] != 0)) return NO;
    NSMutableSet *seen = [NSMutableSet new];
    NSUInteger visibleWork = 0;
    for (id session in root[@"sessions"]) {
        if (!ValidSession(session)) return NO;
        NSUUID *identifier = [[NSUUID alloc] initWithUUIDString:session[@"sessionID"]];
        if ([seen containsObject:identifier]) return NO;
        [seen addObject:identifier];
        if ([session[@"working"] boolValue]) visibleWork++;
    }
    if (visibleWork > [root[@"activeWorkCount"] unsignedIntegerValue]) return NO;
    @synchronized (self) {
        BOOL sameSource = daemon ? _hasDaemonSource && APDaemonPeerEqual(&_daemonSource, daemon)
                                 : _hasSource && APProcessSnapshotEqual(&_source, peer);
        // 已绑定后台后绝不退回主应用源；后台重启也须取得旧审计代次已消失的内核证据。
        if (_hasDaemonSource && (!daemon || (!sameSource && !APDaemonPeerHasExited(&_daemonSource)))) return NO;
        if (_hasSource && !sameSource && !APProcessSnapshotHasExited(&_source)) return NO;
        if (sameSource && (![_epoch isEqualToString:root[@"epoch"]] || [root[@"sequence"] doubleValue] <= _sequence)) return NO;
        if (daemon) { _daemonSource = *daemon; _hasDaemonSource = YES; _hasSource = NO; }
        else { _source = *peer; _hasSource = YES; }
        _epoch = [root[@"epoch"] copy];
        _sequence = [root[@"sequence"] doubleValue];
        _receivedAt = [root[@"observedAt"] doubleValue];
        _document = root; // JSON 解析得到的不可变对象，字节和字段均已限界。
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
    // 身份退出、断连超过短租约或时钟异常时，旧审批不再展示，更不能被点击回调使用。
    if (!_document || (!_hasSource && !_hasDaemonSource) ||
        (_hasDaemonSource ? APDaemonPeerHasExited(&_daemonSource) : APProcessSnapshotHasExited(&_source))) return nil;
    double age = NSProcessInfo.processInfo.systemUptime - _receivedAt;
    if (!isfinite(age) || age < 0 || age >= 8) return nil;
    return [_document[@"connected"] boolValue] ? _document : nil;
}
- (BOOL)containsSession:(NSString *)session {
    @synchronized (self) {
        for (NSDictionary *item in [self freshDocument][@"sessions"]) if ([item[@"sessionID"] isEqualToString:session]) return YES;
        return NO;
    }
}
- (BOOL)containsApproval:(NSString *)approval session:(NSString *)session {
    @synchronized (self) {
        for (NSDictionary *item in [self freshDocument][@"sessions"]) {
            if ([item[@"sessionID"] isEqualToString:session] && [item[@"approval"][@"id"] isEqualToString:approval]) return YES;
        }
        return NO;
    }
}
- (LPHUDResolvedSnapshot *)snapshotWithPinned:(NSString *)pinned focus:(NSString *)focus {
    @synchronized (self) {
        LPHUDResolvedSnapshot *result = [LPHUDResolvedSnapshot new];
        result.mood = LPMoodIdle; result.headline = @"Apelin 桌宠";
        result.marqueeText = @"会话状态未连接或已过期";
        result.activeSessions = @[]; result.pluginActions = @[];
        NSDictionary *document = [self freshDocument];
        if (!document) return result;
        NSArray *sessions = document[@"sessions"];
        NSMutableArray *menu = [NSMutableArray new];
        NSDictionary *selected = nil;
        for (NSDictionary *entry in sessions) {
            LPHUDMenuSessionItem *item = [LPHUDMenuSessionItem new];
            item.sessionID = entry[@"sessionID"]; item.title = entry[@"title"]; item.project = entry[@"project"];
            item.statusLabel = Status(entry[@"status"]); item.isWorking = [entry[@"working"] boolValue];
            item.waitingApproval = entry[@"approval"] != nil; item.isFailed = [entry[@"status"] isEqualToString:@"failed"];
            [menu addObject:item];
            if ([entry[@"sessionID"] isEqualToString:pinned]) selected = entry;
        }
        if (!selected) for (NSDictionary *entry in sessions) if (entry[@"approval"]) { selected = entry; break; }
        if (!selected) for (NSDictionary *entry in sessions) if ([entry[@"sessionID"] isEqualToString:focus]) { selected = entry; break; }
        if (!selected) selected = sessions.firstObject;
        result.activeSessions = menu;
        NSUInteger count = [document[@"activeWorkCount"] unsignedIntegerValue];
        result.badgeText = count ? [NSString stringWithFormat:@"%lu", (unsigned long)count] : nil;
        result.marqueeText = selected ? Status(selected[@"status"]) : @"暂无运行中的会话";
        if (selected) {
            result.focusSessionID = selected[@"sessionID"]; result.headline = selected[@"title"];
            result.mood = Mood(selected[@"status"]);
            NSDictionary *approval = selected[@"approval"];
            if (approval) {
                LPHUDPendingApproval *pending = [LPHUDPendingApproval new];
                pending.sessionID = selected[@"sessionID"]; pending.approvalID = approval[@"id"];
                pending.sessionTitle = selected[@"title"]; pending.tool = @"";
                pending.requiresRoot = [approval[@"root"] boolValue]; pending.allowsSessionScope = NO;
                pending.title = [approval[@"question"] boolValue] ? @"会话正在等待回答" : @"会话正在等待确认";
                pending.detail = @"请回到原会话查看完整内容并处理；桌宠不会代替你批准、拒绝或作答。";
                pending.questionOptions = @[];
                result.pendingApproval = pending; result.badgeUrgent = YES;
            }
        }
        return result;
    }
}
@end
