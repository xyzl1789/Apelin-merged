// SPDX-License-Identifier: MIT
#pragma once
#import "../Storage/APPluginStore.h"

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSErrorDomain const APPluginHostErrorDomain;
typedef NS_ERROR_ENUM(APPluginHostErrorDomain, APPluginHostError) {
    APPluginHostIdentity = 1, APPluginHostTransport, APPluginHostIsolationUnavailable,
    APPluginHostResourceLimit, APPluginHostCancelled, APPluginHostExited, APPluginHostStopped,
};
// 不创建 UIKit，不连接 daemon，不接受调用方指定的可执行文件、命令或权限。
int APPluginHostMain(void);

__attribute__((objc_subclassing_restricted))
@interface APPluginHostClient : NSObject
@property (atomic, readonly, getter=isRevoked) BOOL revoked;
@property (nonatomic, readonly, copy) NSArray<NSDictionary<NSString *, id> *> *toolDescriptors;
@property (nonatomic, readonly, copy) NSArray<NSString *> *hookEvents;
@property (nonatomic, readonly, copy) NSString *toolDescriptorsJSON;
// 必须来自当前人工授权原生记录；构造器不启动，start 每次重新验证真实存储快照。
- (instancetype)initWithStore:(APPluginStore *)store record:(APPluginRecord *)record;
- (BOOL)start:(NSError **)error NS_SWIFT_NAME(start());
- (void)setQuotaRefreshHandler:(nullable APPluginQuotaRefreshHandler)handler;
- (void)setNativeRequestHandler:(nullable APPluginNativeRequestHandler)handler;
- (void)setConfigurationRequestHandler:(nullable APPluginConfigurationRequestHandler)handler;
- (void)setLogHandler:(nullable APPluginLogHandler)handler;
- (void)setPetRequestHandler:(nullable APPluginPetRequestHandler)handler;
- (nullable NSString *)invokePetAction:(NSString *)identifier error:(NSError **)error NS_SWIFT_NAME(invokePetAction(_:));
- (nullable NSString *)configurationChangedJSON:(NSString *)configuration error:(NSError **)error NS_SWIFT_NAME(configurationChanged(_:));
// 心跳只在认证子角色执行；返回 events/timers/pending 统计，不在父进程执行 JS。
- (nullable NSString *)tick:(NSError **)error NS_SWIFT_NAME(tick());
- (BOOL)validateRunning:(NSError **)error NS_SWIFT_NAME(validateRunning());
// 每次请求前后均复核 revision 与固定字节，变化时丢弃结果并停止实例。
- (nullable NSString *)callTool:(NSString *)name argumentsJSON:(NSString *)arguments error:(NSError **)error NS_SWIFT_NAME(callTool(_:argumentsJSON:));
- (nullable NSString *)runHook:(NSString *)event payloadJSON:(NSString *)payload error:(NSError **)error NS_SWIFT_NAME(runHook(_:payloadJSON:));
- (nullable NSString *)readUISnapshot:(NSError **)error NS_SWIFT_NAME(readUISnapshot());
- (nullable NSString *)invokeUI:(NSString *)surface target:(NSString *)target revision:(uint64_t)revision payloadJSON:(NSString *)payload error:(NSError **)error NS_SWIFT_NAME(invokeUI(_:target:revision:payloadJSON:));
- (nullable NSString *)invokeUIPanelMessage:(NSString *)method payloadJSON:(NSString *)payload error:(NSError **)error NS_SWIFT_NAME(invokeUIPanelMessage(_:payloadJSON:));
// revoke 不等执行锁。stop 只回收本对象创建且尚未回收的直接子进程；回收未知则保留句柄。
- (void)revoke;
- (BOOL)stop:(NSError **)error NS_SWIFT_NAME(stop());
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end
NS_ASSUME_NONNULL_END
