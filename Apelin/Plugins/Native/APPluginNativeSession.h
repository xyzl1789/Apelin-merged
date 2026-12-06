// SPDX-License-Identifier: MIT
// 基于 Luros v1.0.8（93341227）；版权及许可见同目录 LICENSE。
#pragma once
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSErrorDomain const APPluginNativeSessionErrorDomain;
typedef NSArray<UIView *> * _Nonnull (^APPluginNativeRoots)(void);
typedef BOOL (^APPluginNativeAuthorization)(void);

// 每个对象代表一个不可复用的插件实例。根节点由主应用提供，不能包含授权或认证界面。
// roots 与 authorization 在主线程调用；authorization 必须是本地同步快照，不得等待 IPC。
@interface APPluginNativeSession : NSObject
@property(nonatomic, copy, readonly) NSString *pluginIdentifier;
@property(nonatomic, copy, readonly) NSString *reviewDigest;
@property(nonatomic, copy, readonly) NSString *instanceID;
@property(atomic, readonly, getter=isRevoked) BOOL revoked;
- (instancetype)initWithPluginIdentifier:(NSString *)pluginIdentifier
                           reviewDigest:(NSString *)reviewDigest
                             instanceID:(NSString *)instanceID
                                  roots:(APPluginNativeRoots)roots
                          authorization:(APPluginNativeAuthorization)authorization NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
// 原生操作仅限主线程；非主线程立即返回错误，不同步等待 UIKit 或子进程。
- (nullable id)executeOperation:(NSString *)operation payload:(NSDictionary *)payload error:(NSError * _Nullable * _Nullable)error;
// 可从任何线程取走 JSON 事件：{ id: 订阅或 hook 标识, payload: JSON }。
- (NSArray<NSDictionary *> *)drainEvents;
// 可从任何线程调用：立即关闭执行和事件栅栏，并安排主线程回滚。
- (void)revoke;
// 主线程实际回滚；幂等。非主线程调用只安排回滚，不等待主线程。
- (void)restore;
@end
NS_ASSUME_NONNULL_END
