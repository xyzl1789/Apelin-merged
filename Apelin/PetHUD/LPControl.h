// SPDX-License-Identifier: MIT
#pragma once
#import <Foundation/Foundation.h>
#import "LPStateMirror.h"

NS_ASSUME_NONNULL_BEGIN
// 授权只接受内核 socket 对端，报文中不包含角色或信任标记。
typedef BOOL (^LPPetAuthorizePeer)(int socketFD);
FOUNDATION_EXPORT NSString *LPPetControlDirectory(void);
FOUNDATION_EXPORT int LPPetControlConnect(void);

@interface LPPetControlServer : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithAuthorization:(LPPetAuthorizePeer)authorize mirror:(LPStateMirror *)mirror;
// 生产 HUD 只接纳自身安装目录的后台展示源；没有 application 角色回退。
- (nullable instancetype)initWithDaemonInstallRoot:(NSString *)installRoot mirror:(LPStateMirror *)mirror;
- (BOOL)start;
- (void)setWindowReady:(BOOL)ready;
- (BOOL)shouldKeepRunning;
- (void)finish;
@end
NS_ASSUME_NONNULL_END
