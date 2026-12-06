// SPDX-License-Identifier: MIT
#pragma once
#import "LPPetHUD.h"
#include "../../Shared/ProcessIdentity/ProcessIdentity.h"
NS_ASSUME_NONNULL_BEGIN
// 纯内存、只读展示。peer 来自已认证 socket，不从 JSON 中读取任何权限或进程证据。
@interface LPStateMirror : NSObject
- (BOOL)acceptData:(NSData *)data peerSnapshot:(const APProcessSnapshot *)peer;
// 只续当前同一应用进程的未过期租约；不能恢复过期或已替换的快照。
- (BOOL)renewLeaseForPeerSnapshot:(const APProcessSnapshot *)peer;
// 后台展示源单独持有审计身份；不能借此把 root 解释为主应用角色。
- (BOOL)acceptData:(NSData *)data daemonSnapshot:(const APDaemonPeerSnapshot *)peer;
- (BOOL)renewLeaseForDaemonSnapshot:(const APDaemonPeerSnapshot *)peer;
- (LPHUDResolvedSnapshot *)snapshotWithPinned:(nullable NSString *)pinned focus:(nullable NSString *)focus
    NS_SWIFT_NAME(snapshot(pinned:focus:));
- (BOOL)containsSession:(NSString *)session;
- (BOOL)containsApproval:(NSString *)approval session:(NSString *)session;
@end
NS_ASSUME_NONNULL_END
