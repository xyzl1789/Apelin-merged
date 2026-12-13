// 无窗口生产镜像/菜单/气泡回归；不接触真实会话、偏好、socket 或系统服务。
#import "LPStateMirror.h"
#import "LPContextMenu.h"
#import "LPAssets.h"
#import "LPCharacter.h"
#import "LPPetPackStore.h"
#import "LPOfficialPetPackStore.h"
#import <UIKit/UIKit.h>
#include <unistd.h>
static unsigned checks;
static void Require(BOOL ok, const char *why) { ++checks; if (!ok) { fprintf(stderr, "桌宠语义回归失败：%s\n", why); exit(1); } }
static NSString *const A = @"B1989EDD-237D-4CD8-B4A2-4F6FD804FF87";
static NSString *const B = @"02EC0E4D-BCDA-43D4-A748-6B57FA767E9D";
static NSString *const C = @"C7F6E94C-2789-47ED-8725-376D56D0BCFA";
static double Now(void) { return NSProcessInfo.processInfo.systemUptime; }
static NSDictionary *Entry(NSString *sid, NSString *status, BOOL working, double changed) {
    return @{@"sessionID":sid, @"title":@"合成测试", @"status":status, @"working":@(working), @"updatedAt":@(changed)};
}
static NSMutableDictionary *Document(NSArray *items, NSUInteger seq) {
    NSUInteger working = 0; for (NSDictionary *entry in items) working += [entry[@"working"] boolValue];
    return [@{@"version":@1, @"epoch":@"043AA9E3-D491-4730-A84D-A6F357EACFB4", @"sequence":@(seq),
        @"observedAt":@(Now()), @"connected":@YES, @"activeWorkCount":@(working), @"sessions":items} mutableCopy];
}
static BOOL Accept(LPStateMirror *mirror, NSDictionary *value, const APProcessSnapshot *peer) {
    return [mirror acceptData:[NSJSONSerialization dataWithJSONObject:value options:0 error:nil] peerSnapshot:peer];
}
static NSMutableDictionary *Bubble(void) {
    return [@{@"id":NSUUID.UUID.UUIDString, @"pluginID":@"test.plugin", @"instanceID":NSUUID.UUID.UUIDString,
        @"reviewDigest":[@"a" stringByPaddingToLength:64 withString:@"a" startingAtIndex:0],
        @"text":@"插件合成提示", @"duration":@4, @"expiresAt":@(Now()+3)} mutableCopy];
}
// 纯内存上下文替身，没有 CAContext、窗口注册、HID 或屏幕读取。
@interface MemoryContext : NSObject
@property (nonatomic, strong) CALayer *layer;
@property (nonatomic) float level;
@property (nonatomic, readonly) unsigned contextId;
- (void)orderAbove:(unsigned)value;
- (void)invalidate;
@end
@implementation MemoryContext
- (unsigned)contextId { return 0; }
- (void)orderAbove:(unsigned)value { (void)value; }
- (void)invalidate {}
@end
@interface LPContextMenu (Probe)
- (void)setupCanvas;
@end
@interface MemoryMenu : LPContextMenu
@end
@implementation MemoryMenu
- (void)setupCanvas {
    [self setValue:[MemoryContext new] forKey:@"context"];
    for (NSString *key in @[@"root", @"plane", @"shadow", @"card"]) [self setValue:[CALayer layer] forKey:key];
}
@end
@interface NSObject (OverlayProbe)
- (void)fetchArbitratedState;
- (void)hideForPrivacy;
- (BOOL)menuSessions:(NSArray *)first equal:(NSArray *)second;
@end
static UIAccessibilityElement *FindButton(MemoryMenu *menu, NSObject *container, NSString *label) {
    for (UIAccessibilityElement *element in [menu accessibilityElementsForContainer:container]) {
        if ([element.accessibilityLabel isEqualToString:label]) return element;
    }
    return nil;
}
static UIAccessibilityElement *FindPluginButton(MemoryMenu *menu, NSObject *container) {
    return FindButton(menu, container, @"测试统计");
}

static void CheckPluginMenu(void) {
    MemoryMenu *menu = [[MemoryMenu alloc] initWithHost:nil localizer:nil];
    NSObject *container = [NSObject new];
    LPHUDPluginAction *first = [LPHUDPluginAction new], *next = [LPHUDPluginAction new];
    first.pluginID = next.pluginID = @"";
    first.title = next.title = @"测试统计";
    first.actionID = NSUUID.UUID.UUIDString;
    next.actionID = NSUUID.UUID.UUIDString;
    NSMutableArray<NSString *> *clicked = [NSMutableArray new];
    menu.onDispatchAction = ^(NSString *ticket) { [clicked addObject:ticket]; };
    [menu showWithSessions:@[] pendingApproval:nil pluginActions:@[first] passThroughActionID:nil pinnedSessionID:nil tucked:NO
        anchorFrame:CGRectMake(100,300,60,60) canvasSize:CGSizeMake(390,844) scale:3 angle:0 fixed:CGSizeMake(390,844)];
    LPHUDResolvedSnapshot *snapshot = [LPHUDResolvedSnapshot new];
    snapshot.activeSessions = @[];
    snapshot.pluginActions = @[first];
    UIAccessibilityElement *old = FindPluginButton(menu, container);
    Require(old != nil && ![menu reloadActionsIfNeeded:snapshot passThrough:nil], "相同票据保持现有菜单和辅助功能焦点");
    snapshot.pluginActions = @[next];
    Require([menu reloadActionsIfNeeded:snapshot passThrough:nil], "同名新票据刷新已打开的菜单");
    Require(![old accessibilityActivate] && !clicked.count, "旧辅助功能项不可触发替代动作");
    UIAccessibilityElement *current = FindPluginButton(menu, container);
    Require(current && [current accessibilityActivate], "新动作可经辅助功能提交");
    Require(![current accessibilityActivate] && [clicked isEqualToArray:@[next.actionID]], "菜单关闭后重复提交无效，只发一次新票据");
    Require(![menu reloadActionsIfNeeded:snapshot passThrough:nil] && !menu.visible, "后台刷新不会重新打开菜单");
    [menu showWithSessions:@[] pendingApproval:nil pluginActions:@[next] passThroughActionID:nil pinnedSessionID:nil tucked:NO
        anchorFrame:CGRectMake(100,300,60,60) canvasSize:CGSizeMake(390,844) scale:3 angle:0 fixed:CGSizeMake(390,844)];
    current = FindPluginButton(menu, container);
    snapshot.pluginActions = @[];
    Require(current && [menu reloadActionsIfNeeded:snapshot passThrough:nil] && !FindPluginButton(menu, container), "停用或断线后移除插件按钮");
    Require(![current accessibilityActivate] && clicked.count == 1, "撤销目录后旧项不再提交");
    snapshot.pluginActions = @[first];
    Require([menu reloadActionsIfNeeded:snapshot passThrough:nil], "恢复当前可用的按钮");
    CGRect frame = FindPluginButton(menu, container).accessibilityFrame;
    CGPoint point = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    Require([menu handleTouchAtCanvasPoint:point down:YES up:NO], "按下旧按钮");
    snapshot.pluginActions = @[next];
    Require(![menu reloadActionsIfNeeded:snapshot passThrough:nil], "手指按住时不改变点击目标");
    Require([menu handleTouchAtCanvasPoint:point down:NO up:YES] && clicked.count == 2 &&
            [clicked.lastObject isEqual:first.actionID], "松手仍只提交按下时的票据，过期由当前镜像拒绝");
    [menu close];
}

static LPHUDMenuSessionItem *SessionRow(NSString *title, NSString *status, NSString *ticket) {
    LPHUDMenuSessionItem *item = [LPHUDMenuSessionItem new];
    item.sessionID = A; item.title = title; item.statusLabel = status;
    item.isWorking = YES; item.stopActionID = ticket;
    return item;
}

static void CheckRenewedMenuTickets(void) {
    MemoryMenu *menu = [[MemoryMenu alloc] initWithHost:nil localizer:nil];
    NSObject *container = [NSObject new];
    NSMutableArray<NSString *> *sent = [NSMutableArray new];
    menu.onDispatchAction = ^(NSString *ticket) { [sent addObject:ticket]; };
    LPHUDResolvedSnapshot *snapshot = [LPHUDResolvedSnapshot new];
    snapshot.pluginActions = @[];
    snapshot.activeSessions = @[SessionRow(@"原任务", @"工作中", A)];
    [menu showWithSessions:snapshot.activeSessions pendingApproval:nil pluginActions:@[] passThroughActionID:nil
        pinnedSessionID:nil tucked:NO anchorFrame:CGRectMake(100,300,60,60) canvasSize:CGSizeMake(390,844)
        scale:3 angle:0 fixed:CGSizeMake(390,844)];
    UIAccessibilityElement *stop = FindButton(menu, container, @"停止此agent任务");
    snapshot.activeSessions = @[SessionRow(@"新标题", @"工作中", A)];
    Require(stop && [menu reloadActionsIfNeeded:snapshot passThrough:nil] && FindButton(menu, container, @"新标题，工作中"), "同会话同票据刷新标题");
    snapshot.activeSessions = @[SessionRow(@"新标题", @"运行中", A)];
    Require([menu reloadActionsIfNeeded:snapshot passThrough:nil] && FindButton(menu, container, @"新标题，运行中"), "同会话同票据刷新状态");
    stop = FindButton(menu, container, @"停止此agent任务");
    snapshot.activeSessions = @[SessionRow(@"新标题", @"运行中", B)];
    Require(stop && [menu reloadActionsIfNeeded:snapshot passThrough:nil] && ![stop accessibilityActivate] && !sent.count, "单独换停止票据时旧项失效");
    stop = FindButton(menu, container, @"停止此agent任务");
    Require([stop accessibilityActivate] && ![stop accessibilityActivate] && [sent isEqualToArray:@[B]], "停止仅提交新票据一次");

    snapshot.activeSessions = @[];
    snapshot.passThroughActionID = A;
    menu.onSwitchPassThrough = ^{ [sent addObject:A]; };
    [menu showWithSessions:@[] pendingApproval:nil pluginActions:@[] passThroughActionID:A pinnedSessionID:nil tucked:NO
        anchorFrame:CGRectMake(100,300,60,60) canvasSize:CGSizeMake(390,844) scale:3 angle:0 fixed:CGSizeMake(390,844)];
    UIAccessibilityElement *pass = FindButton(menu, container, @"Pass-Through");
    Require(pass && ![menu reloadActionsIfNeeded:snapshot passThrough:menu.onSwitchPassThrough], "穿透票据未变不重绘");
    snapshot.passThroughActionID = C;
    Require([menu reloadActionsIfNeeded:snapshot passThrough:^{ [sent addObject:C]; }] &&
            ![pass accessibilityActivate] && sent.count == 1, "单独续穿透票据时旧辅助功能项不能触发新回调");
    pass = FindButton(menu, container, @"Pass-Through");
    Require([pass accessibilityActivate] && ![pass accessibilityActivate] && [sent isEqualToArray:@[B,C]], "穿透仅提交新票据一次");
    [menu showWithSessions:@[SessionRow(@"任务", @"运行中", B)] pendingApproval:nil pluginActions:@[] passThroughActionID:C
        pinnedSessionID:nil tucked:NO anchorFrame:CGRectMake(100,300,60,60) canvasSize:CGSizeMake(390,844)
        scale:3 angle:0 fixed:CGSizeMake(390,844)];
    pass = FindButton(menu, container, @"Pass-Through");
    stop = FindButton(menu, container, @"停止此agent任务");
    snapshot.passThroughActionID = nil;
    snapshot.activeSessions = @[SessionRow(@"任务", @"运行中", nil)];
    Require(pass && stop && [menu reloadActionsIfNeeded:snapshot passThrough:nil] && !FindButton(menu, container, @"Pass-Through") &&
            !FindButton(menu, container, @"停止此agent任务") && FindButton(menu, container, @"打开会话"), "撤票移除穿透并恢复停止行的会话入口");
    Require(![pass accessibilityActivate] && ![stop accessibilityActivate] && sent.count == 2, "撤票后两类旧按钮均不可用");
    [menu close];
}

static void CheckMenu(LPHUDPendingApproval *pending) {
    MemoryMenu *menu = [[MemoryMenu alloc] initWithHost:nil localizer:nil];
    __block NSUInteger reviewed = 0, submitted = 0;
    menu.onReviewApproval = ^(NSString *sid, NSString *aid) {
        Require([sid isEqualToString:A] && [aid isEqualToString:@"原审批"], "回交保持原ID配对"); reviewed++;
    };
    menu.onSubmitApproval = ^(NSString *actionID, uint32_t decision, uint32_t optionMask) {
        (void)actionID; (void)decision; (void)optionMask; submitted++;
    };
    [menu showWithSessions:@[] pendingApproval:pending pluginActions:@[] passThroughActionID:nil pinnedSessionID:nil tucked:NO
        anchorFrame:CGRectMake(100,300,60,60) canvasSize:CGSizeMake(390,844) scale:3 angle:0 fixed:CGSizeMake(390,844)];
    NSArray *targets = [[menu valueForKey:@"targets"] copy];
    BOOL found = NO;
    for (id target in targets) {
        NSString *name = [target valueForKey:@"name"];
        Require(![@[@"Allow", @"Always", @"Deny", @"Submit", @"Skip", @"Pass-Through"] containsObject:name], "回交菜单不生成伪批准拒绝作答或穿透按钮");
        if ([name isEqualToString:@"前往原会话处理"]) { dispatch_block_t action = [target valueForKey:@"action"]; action(); found = YES; }
    }
    Require(found && reviewed == 1 && submitted == 0, "只有无决策回交真实触发");
    [menu close];

    MemoryMenu *authorizedMenu = [[MemoryMenu alloc] initWithHost:nil localizer:nil];
    __block NSUInteger switched = 0;
    authorizedMenu.onSwitchPassThrough = ^{ switched++; };
    [authorizedMenu showWithSessions:@[] pendingApproval:nil pluginActions:@[] passThroughActionID:A pinnedSessionID:nil tucked:NO
        anchorFrame:CGRectMake(100,300,60,60) canvasSize:CGSizeMake(390,844) scale:3 angle:0 fixed:CGSizeMake(390,844)];
    BOOL passThroughFound = NO;
    for (id target in [[authorizedMenu valueForKey:@"targets"] copy]) {
        if ([[target valueForKey:@"name"] isEqualToString:@"Pass-Through"]) {
            dispatch_block_t action = [target valueForKey:@"action"]; action(); passThroughFound = YES;
        }
    }
    Require(passThroughFound && switched == 1, "只有绑定当前票据的回调才显示并触发触摸穿透动作");
    [authorizedMenu close];
}
static void CheckAvatars(NSString *work) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *root = [work stringByAppendingPathComponent:@"data"];
    Require([files createDirectoryAtPath:root withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:nil], "只创建本次项目内角色夹具");
    NSArray *builtins = @[@"builtin.cat", @"builtin.girl", @"builtin.pony", @"builtin.whale"];
    Require([LPPetHUDAvailableAvatarIDs(root) isEqualToArray:builtins], "缺失普通目录仍保留四个内置且不创建目录");
    Require(![files fileExistsAtPath:[root stringByAppendingPathComponent:@"Pets"]], "快捷列表读取不创建Pets");
    NSError *failure = nil;
    LPPetPackStore *store = [[LPPetPackStore alloc] initWithDataRootURL:[NSURL fileURLWithPath:root] createIfMissing:YES error:&failure];
    LPPreparedPetPack *pack = LPPreparePetPackAtURL([NSURL fileURLWithPath:[work stringByAppendingPathComponent:@"normal.zip"]], &failure);
    Require(store && pack && !failure && [store installPreparedPack:pack replacing:nil error:&failure], "用生产原子存储安装合成普通角色");
    NSArray *choices = LPPetHUDAvailableAvatarIDs(root);
    Require(choices.count == 5 && [choices.lastObject isEqualToString:@"xyzl.test"], "快捷循环含真实安装外部角色");
    NSString *pets = [root stringByAppendingPathComponent:@"Pets"];
    NSString *broken = [pets stringByAppendingPathComponent:@"bad"];
    Require([files createDirectoryAtPath:broken withIntermediateDirectories:NO attributes:nil error:nil], "创建合成坏角色目录");
    Require([LPPetHUDAvailableAvatarIDs(root) isEqualToArray:choices], "坏条目不能吞掉其他合法外部角色");
    NSString *fake = [pets stringByAppendingPathComponent:@"builtin.cat"];
    Require([files createDirectoryAtPath:fake withIntermediateDirectories:NO attributes:nil error:nil], "创建普通目录的伪内置条目");
    Require([@"fake" writeToFile:[fake stringByAppendingPathComponent:@"manifest.json"] atomically:NO encoding:NSUTF8StringEncoding error:nil], "写入普通目录伪覆盖");
    Require(LPReadPackAsset(pets,@"builtin.cat",@"manifest.json",65536) == nil && LPOfficialAvatarRevision(pets,@"builtin.cat") == nil, "普通目录builtin永不成为官方覆盖");
    Require(LPPreparePetPackAtURL([NSURL fileURLWithPath:[work stringByAppendingPathComponent:@"official.zip"]], nil) == nil, "官方ZIP不能通过普通外部导入");
    LPOfficialPetPackStore *official = [[LPOfficialPetPackStore alloc] initWithDataRootURL:[NSURL fileURLWithPath:root] createIfMissing:YES error:nil];
    NSData *zip = [NSData dataWithContentsOfFile:[work stringByAppendingPathComponent:@"official.zip"]];
    LPPreparedPetPack *prepared = LPPrepareOfficialPetPackZIPData(zip,nil);
    Require(official && prepared && [official installPreparedPack:prepared replacing:nil error:nil], "官方独立存储安装固定合成字节");
    NSString *revision = LPOfficialAvatarRevision(pets,@"builtin.cat");
    Require(revision.length > 0 && LPReadOfficialAvatarAsset(pets,@"builtin.cat",@"manifest.json",65536).length > 0, "HUD官方revision及固定资产接口相连");
    BOOL linear = NO; double fps = 0;
    NSArray *frames = LPCharacterFramesForAvatar(@"builtin.cat",LPMoodIdle,LPEdgeFree,pets,&linear,&fps);
    Require(frames.count == 2 && CGImageGetWidth((__bridge CGImageRef)frames.firstObject) == 16 && fps == 9, "生产角色层真实渲染官方覆盖帧");
    Require([LPPetHUDAvailableAvatarIDs(root) isEqualToArray:choices], "官方覆盖不重复添加内置快捷项");
    LPPetPackRecord *record = [official snapshotForIdentifier:@"builtin.cat" error:nil];
    NSData *replacement = [NSData dataWithContentsOfFile:[work stringByAppendingPathComponent:@"official-next.zip"]];
    LPPreparedPetPack *next = LPPrepareOfficialPetPackZIPData(replacement,nil);
    Require(record && next && [official installPreparedPack:next replacing:record error:nil], "官方同ID安全替换");
    Require(![revision isEqualToString:LPOfficialAvatarRevision(pets,@"builtin.cat")], "覆盖替换使目录revision变化");
    frames = LPCharacterFramesForAvatar(@"builtin.cat",LPMoodIdle,LPEdgeFree,pets,&linear,&fps);
    Require(frames.count == 2 && fps == 10, "不发通知不手动清缓存也读取新修订帧率");
    record = [official snapshotForIdentifier:@"builtin.cat" error:nil];
    Require([official removeRecord:record error:nil], "原子移除覆盖恢复包内角色");
    frames = LPCharacterFramesForAvatar(@"builtin.cat",LPMoodIdle,LPEdgeFree,pets,&linear,&fps);
    Require(CGImageGetWidth((__bridge CGImageRef)frames.firstObject) == 32 && fps == 0, "移除后原角色恢复且不使用旧覆盖缓存");
    LPPetPackRecord *external = [store snapshotForIdentifier:@"xyzl.test" error:nil];
    Require([store removeRecord:external error:nil], "移除合成外部角色");
    Require([LPPetHUDAvailableAvatarIDs(root) isEqualToArray:builtins], "快捷列表不残留已移除外部角色");
}
static void CheckBadgeLayout(void) {
    for (NSNumber *size in @[@32, @60, @120, @200]) {
        CGFloat side = size.doubleValue;
        CGRect pet = CGRectMake(43, 127, side, side);
        CGRect left = LPPetBadgeFrame(pet, LPEdgeLeft);
        CGRect right = LPPetBadgeFrame(pet, LPEdgeRight);
        CGRect free = LPPetBadgeFrame(pet, LPEdgeFree);
        Require(CGRectGetMinX(left) == CGRectGetMinX(pet) - 2, "贴左角标紧邻左侧头部，不随画布宽度向右漂移");
        Require(CGRectGetMaxX(right) == CGRectGetMaxX(pet) + 2, "贴右角标保留原有位置");
        Require(CGRectEqualToRect(free, right), "非贴边角标保持原有右上角位置");
        Require(CGRectGetMinY(left) == CGRectGetMinY(right) && left.size.width == 18 && left.size.height == 18,
                "左右角标高度和尺寸保持一致");
        CGRect local = LPPetBadgeFrame(CGRectMake(0, 0, side, side), LPEdgeLeft);
        Require(CGRectEqualToRect(CGRectOffset(local, pet.origin.x, pet.origin.y), left),
                "独立窗口局部坐标与备用画布坐标布局一致");
    }
}
int main(int argc, char **argv) {
    @autoreleasepool {
        CheckBadgeLayout();
        Require(argc == 2, "需指定本次项目临时夹具目录");
        CheckAvatars([[NSFileManager defaultManager] stringWithFileSystemRepresentation:argv[1] length:strlen(argv[1])]);
        APProcessSnapshot own;
        Require(APProcessSnapshotRead(getpid(), &own), "读取临时探针真实内核身份");
        LPStateMirror *mirror = [LPStateMirror new];
        NSUInteger seq = 1;
        NSMutableDictionary *tool = [Entry(A,@"tool",YES,Now()) mutableCopy];
        tool[@"runningTools"] = @2; tool[@"summary"] = @"正在执行 2 个工具";
        Require(Accept(mirror,Document(@[tool],seq++),&own), "多工具安全摘要可接纳");
        LPHUDResolvedSnapshot *state = [mirror snapshotWithPinned:nil focus:nil];
        Require(state.mood == LPMoodWaitingTool && [state.marqueeText isEqualToString:@"正在执行 2 个工具"], "多工具waitingTool语义");
        NSMutableDictionary *waiting = [Entry(B,@"question",YES,Now()) mutableCopy];
        waiting[@"approval"] = @{@"id":@"原审批", @"root":@YES, @"question":@YES};
        Require(Accept(mirror,Document(@[tool,waiting],seq++),&own), "问题与根确认标志可展示");
        state = [mirror snapshotWithPinned:A focus:A];
        Require([state.focusSessionID isEqualToString:B] && [state.badgeText isEqualToString:@"?"], "问题抢占固定的普通工作会话");
        Require(state.pendingApproval.reviewOnly && !state.pendingApproval.allowsSessionScope && !state.pendingApproval.questionOptions.count, "所有敏感动作均只回原会话");
        NSMutableDictionary *review = [Entry(A,@"approval",YES,Now()) mutableCopy];
        review[@"approval"] = @{@"id":@"原审批", @"root":@YES, @"question":@NO};
        Require(Accept(mirror,Document(@[review],seq++),&own), "根审批保持只回交");
        state = [mirror snapshotWithPinned:nil focus:nil];
        CheckPluginMenu();
        CheckRenewedMenuTickets();
        CheckMenu(state.pendingApproval);
        state.pendingApproval.requiresRoot = NO; CheckMenu(state.pendingApproval);
        Require([mirror containsApproval:@"原审批" session:A] && ![mirror containsApproval:@"原审批" session:B], "审批回交不能跨会话借用");
        NSMutableDictionary *done = [Entry(C,@"idle",NO,Now()) mutableCopy];
        done[@"completedAt"] = @(Now()); done[@"summary"] = @"本轮任务已完成，请回会话查看结果";
        Require(Accept(mirror,Document(@[done],seq++),&own), "完成终态不增加工作计数");
        state = [mirror snapshotWithPinned:nil focus:nil];
        Require(state.mood == LPMoodHappy && state.focusCompletedAt > 0 && !state.activeSessions.count, "完成4秒高亮且不放入活动菜单");
        done[@"completedAt"] = @(Now()-5); done[@"updatedAt"] = @(Now()-5);
        Require(Accept(mirror,Document(@[done],seq++),&own), "旧完成时间仍可解析");
        Require([mirror snapshotWithPinned:nil focus:nil].mood == LPMoodIdle, "过期完成不会重新庆祝");
        done[@"completedAt"] = @(Now()); done[@"updatedAt"] = @(Now());
        Require(Accept(mirror,Document(@[tool,done],seq++),&own), "并行任务完成");
        state = [mirror snapshotWithPinned:nil focus:nil];
        Require(state.celebrationFlash && [state.focusSessionID isEqualToString:A], "非焦点完成短庆祝不抢走工作焦点");
        NSMutableDictionary *failure = [Entry(B,@"failed",NO,Now()) mutableCopy];
        failure[@"summary"] = @"任务已中断，请回会话检查";
        Require(Accept(mirror,Document(@[tool,failure],seq++),&own), "失败终态安全摘要可接纳");
        state = [mirror snapshotWithPinned:nil focus:A];
        Require(state.mood == LPMoodSad && [state.focusSessionID isEqualToString:B] && state.badgeUrgent, "近期失败8秒抢占普通工作");
        Require([[mirror snapshotWithPinned:A focus:nil].focusSessionID isEqualToString:A], "明确固定工作会话不被失败抢占");
        failure[@"updatedAt"] = @(Now()-9);
        Require(Accept(mirror,Document(@[tool,failure],seq++),&own), "9秒旧失败仍安全展示");
        state = [mirror snapshotWithPinned:nil focus:A];
        Require([state.focusSessionID isEqualToString:A] && state.badgeUrgent, "失败30秒标记但8秒后不抢焦点");
        failure[@"updatedAt"] = @(Now()-31);
        Require(Accept(mirror,Document(@[failure],seq++),&own), "31秒旧失败可被过滤");
        Require([mirror snapshotWithPinned:nil focus:nil].mood == LPMoodIdle, "旧失败不无限延长");
        NSMutableDictionary *stopped = [Entry(C,@"idle",NO,Now()) mutableCopy]; stopped[@"summary"] = @"任务已停止";
        Require(Accept(mirror,Document(@[stopped],seq++),&own), "取消任务只发布停止短摘要");
        state = [mirror snapshotWithPinned:nil focus:nil];
        Require(state.mood == LPMoodIdle && !state.focusCompletedAt && [state.marqueeText isEqualToString:@"任务已停止"], "取消不能冒充成功庆祝");
        for (NSDictionary *change in @[@{@"summary":@"密钥和参数正文"}, @{@"summary":NSNull.null},
             @{@"runningTools":@YES}, @{@"runningTools":@33}, @{@"runningTools":@(-1)},
             @{@"updatedAt":@(Now()+100)}, @{@"completedAt":@(Now())}, @{@"ownerVerified":@YES}]) {
            NSMutableDictionary *bad = [tool mutableCopy]; [bad addEntriesFromDictionary:change];
            Require(!Accept(mirror,Document(@[bad],seq),&own), "可选字段也必须闭合并有界");
        }
        NSMutableDictionary *bubble = Bubble();
        NSMutableDictionary *doc = Document(@[],seq++); doc[@"pluginBubble"] = bubble;
        Require(Accept(mirror,doc,&own), "认证镜像内绑定插件气泡");
        state = [mirror snapshotWithPinned:nil focus:nil];
        Require([state.pluginBubbleText isEqualToString:@"插件合成提示"] && [state.pluginBubbleID containsString:bubble[@"instanceID"]] &&
            [state.pluginBubbleID containsString:bubble[@"reviewDigest"]], "气泡去重绑定真实实例摘要而非仅插件名");
        for (NSDictionary *change in @[@{@"duration":@YES}, @{@"duration":@16}, @{@"duration":@0.1},
            @{@"expiresAt":@(Now()+20)}, @{@"text":[@"长" stringByPaddingToLength:161 withString:@"长" startingAtIndex:0]},
            @{@"instanceID":@"伪实例"}, @{@"reviewDigest":@"非摘要"}, @{@"pluginID":@"../其他插件"},
            @{@"ownerVerified":@YES}, @{@"sessionID":A}, @{@"leaseExpiresAt":@YES}, @{@"leaseExpiresAt":@(Now()+4)}]) {
            NSMutableDictionary *bad = [bubble mutableCopy]; [bad addEntriesFromDictionary:change];
            NSMutableDictionary *badDoc = Document(@[],seq); badDoc[@"pluginBubble"] = bad;
            Require(!Accept(mirror,badDoc,&own), "插件展示不接受身份伪造凭证越界或任意字段");
        }
        bubble[@"expiresAt"] = @(Now()+0.05);
        doc = Document(@[],seq++); doc[@"pluginBubble"] = bubble;
        Require(Accept(mirror,doc,&own), "即将到期气泡可显示剩余寿命");
        usleep(80000);
        Require([mirror renewLeaseForPeerSnapshot:&own], "通道本身仍可续租");
        Require([mirror snapshotWithPinned:nil focus:nil].pluginBubbleText == nil, "通道续租不能延长气泡到期");
        Require(Accept(mirror,Document(@[],seq++),&own) && ![mirror snapshotWithPinned:nil focus:nil].pluginBubbleID, "移除插件字段即撤销展示");
        bubble = Bubble(); bubble[@"duration"] = @15; bubble[@"expiresAt"] = @(Now()+14); bubble[@"leaseExpiresAt"] = @(Now()+0.3);
        doc = Document(@[],seq++); doc[@"pluginBubble"] = bubble;
        Require(Accept(mirror,doc,&own) && [mirror snapshotWithPinned:nil focus:nil].pluginBubbleID != nil, "插件事件与三秒来源租约分别接纳");
        usleep(400000);
        Require([mirror renewLeaseForPeerSnapshot:&own] && ![mirror snapshotWithPinned:nil focus:nil].pluginBubbleID, "后台持续续HUD租约也不能延长失联插件来源租约");
        // 直接调用生产Overlay私有归约方法；未open，不创建任何真实上下文。
        NSObject *overlay = [NSClassFromString(@"LPOverlay") new];
        __block LPHUDResolvedSnapshot *resolved = [LPHUDResolvedSnapshot new];
        resolved.activeSessions = @[]; resolved.pluginActions = @[];
        resolved.pluginBubbleID = @"插件/实例/摘要/事件"; resolved.pluginBubbleText = @"内存提示";
        resolved.pluginBubbleDuration = 15; resolved.pluginBubbleExpiresAt = Now()+14;
        LPPetHUDRegisterCallbacks(^{ return @""; }, ^LPHUDResolvedSnapshot *(NSString *p, NSString *f) { (void)p;(void)f; return resolved; },
            ^(NSString *sid) { (void)sid; }, ^{ return @[]; }, ^NSString *(NSString *key) { return key; });
        [overlay fetchArbitratedState];
        Require([[overlay valueForKey:@"activePluginBubbleText"] isEqualToString:@"内存提示"], "生产Overlay接气泡");
        double deadline = [[overlay valueForKey:@"pluginBubbleDeadline"] doubleValue];
        Require(deadline > Now()+13, "显示层保留原版15秒上限内的剩余寿命");
        resolved.pluginBubbleExpiresAt += 2;
        [overlay fetchArbitratedState];
        Require([[overlay valueForKey:@"pluginBubbleDeadline"] doubleValue] == deadline, "同事件重复快照不能延长本地期限");
        [overlay hideForPrivacy];
        Require(![overlay valueForKey:@"activePluginBubbleText"], "隐私隐藏立即回收插件缓存");
        [overlay fetchArbitratedState];
        Require(![overlay valueForKey:@"activePluginBubbleText"], "解锁后同事件不重放已隐藏内容");
        resolved.pluginBubbleID = @"新实例/新事件";
        [overlay fetchArbitratedState];
        Require([overlay valueForKey:@"activePluginBubbleText"] != nil, "新实例新事件可独立展示");
        resolved = [LPHUDResolvedSnapshot new]; resolved.activeSessions = @[];
        [overlay fetchArbitratedState];
        Require(![overlay valueForKey:@"activePluginBubbleText"], "镜像撤权立即移除Overlay缓存");
        LPHUDMenuSessionItem *first = [LPHUDMenuSessionItem new], *second = [LPHUDMenuSessionItem new];
        first.sessionID = A; second.sessionID = B; first.title = second.title = @"同名"; first.statusLabel = second.statusLabel = @"工作中";
        Require(![overlay menuSessions:@[first] equal:@[second]], "数量相同但会话身份变化也使菜单失效");
        Require([overlay menuSessions:@[first] equal:@[first]], "未变化菜单身份保持稳定");
        LPPetHUDRegisterCallbacks(^{ return @""; }, ^LPHUDResolvedSnapshot *(NSString *p, NSString *f) { (void)p;(void)f; return [LPHUDResolvedSnapshot new]; },
            ^(NSString *sid) { (void)sid; }, ^{ return @[]; }, ^NSString *(NSString *key) { return key; });
        printf("桌宠任务/终态/菜单/插件气泡无窗口生产回归通过：%u 项断言。\n", checks);
    }
    return 0;
}
