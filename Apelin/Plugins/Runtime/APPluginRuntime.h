// SPDX-License-Identifier: MIT
#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSErrorDomain const APPluginErrorDomain;
typedef NS_ERROR_ENUM(APPluginErrorDomain, APPluginError) {
    APPluginInvalidManifest = 1, APPluginInvalidSource, APPluginLimitExceeded,
    APPluginAuthorizationRequired, APPluginUnavailable, APPluginNotRunning,
    APPluginRevoked, APPluginRegistrationRejected, APPluginScriptFailed,
    APPluginTimedOut, APPluginInvalidJSON, APPluginUnknownHandler,
};

typedef NSDictionary * _Nullable (^APPluginQuotaRefreshHandler)(NSDictionary *options);
// 闭包只接操作与有界 JSON；真实插件、摘要和实例身份由父进程捕获，nil 失败关闭。
typedef id _Nullable (^APPluginNativeRequestHandler)(NSString *operation, NSDictionary *payload);
// 配置与日志分离于 native 授权；配置仅有 all/set 两种父侧操作。
typedef id _Nullable (^APPluginConfigurationRequestHandler)(NSString *operation, NSDictionary *payload);
typedef BOOL (^APPluginLogHandler)(NSString *level, NSString *message);
typedef id _Nullable (^APPluginPetRequestHandler)(NSString *operation, NSDictionary *payload);

// 快照只含原生封装的来源、修订和自有插槽；不读取屏幕、文件或会话。
FOUNDATION_EXPORT BOOL APPluginValidateUISnapshot(NSString *json, NSString *identifier, NSString *reviewDigest);

// 准备不执行脚本。摘要绑定原始清单、入口及（如有）面板资源字节，不绑定版本或路径。
__attribute__((objc_subclassing_restricted))
@interface APPreparedPlugin : NSObject
@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly, copy) NSString *displayName;
@property (nonatomic, readonly, copy) NSString *reviewDigest;
@property (nonatomic, readonly, copy) NSArray<NSString *> *requestedCapabilities;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end
APPreparedPlugin * _Nullable APPreparePlugin(NSString *manifestJSON, NSString *entrySource, NSError **error);

// 仅封闭的纯 JS 计算核心，不是操作系统沙箱，也没有内存硬隔离。
// 生产只在认证且通过隔离门禁的独立子角色中使用，禁止主应用回退执行。
// 本核心不读取路径、不联网、不启动进程，不持有会话或审批对象，不授予任何 host 操作。
__attribute__((objc_subclassing_restricted))
@interface APPluginRuntime : NSObject
@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly, copy) NSArray<NSDictionary<NSString *, id> *> *toolDescriptors;
@property (nonatomic, readonly, copy) NSArray<NSString *> *hookEvents;
- (instancetype)initWithPreparedPlugin:(APPreparedPlugin *)prepared;
// 只能由未来主应用的人工授权记录适配器调用。字符串摘要不是来自 JS/RPC 的权限凭证。
// 必须显式启用、摘要完全一致、授权集合与声明完全一致；构造器或清单本身从不启用。
- (BOOL)activateEnabled:(BOOL)enabled approvedDigest:(NSString *)digest capabilities:(NSArray<NSString *> *)capabilities error:(NSError **)error;
// 仅向主应用请求脱敏额度结果；空回调时 quota.refresh 会失败，不回退到本进程执行。
- (void)setQuotaRefreshHandler:(nullable APPluginQuotaRefreshHandler)handler;
- (void)setNativeRequestHandler:(nullable APPluginNativeRequestHandler)handler;
- (void)setConfigurationRequestHandler:(nullable APPluginConfigurationRequestHandler)handler;
- (void)setLogHandler:(nullable APPluginLogHandler)handler;
- (void)setPetRequestHandler:(nullable APPluginPetRequestHandler)handler;
- (nullable NSDictionary<NSString *, id> *)invokePetAction:(NSString *)identifier error:(NSError **)error;
- (nullable NSDictionary<NSString *, id> *)configurationChangedJSON:(NSString *)configuration error:(NSError **)error;
// events/{} 的返回固定为 {events:[{id,payload}]}；计时、Promise 与事件共用一次硬预算。
- (nullable NSDictionary<NSString *, id> *)tick:(NSError **)error;
// 参数和结果仅为有界 JSON；工具名称由宿主按插件 ID 派生，不能冒充内置工具。
- (nullable NSDictionary<NSString *, id> *)callTool:(NSString *)toolName argumentsJSON:(NSString *)arguments error:(NSError **)error;
// PreToolUse 本批只可阻断，不能修改参数；其他钩子只产生注明来源的提示数据。
// 不调用生产工具、发送提示或解决审批；接入审批链前不能将这些值当成授权。
- (nullable NSDictionary<NSString *, id> *)runHook:(NSString *)event payloadJSON:(NSString *)payload error:(NSError **)error;
// 只读快照不执行 JS。交互输入只含本控件的值及原快照修订，不能携带应用上下文。
- (nullable NSDictionary<NSString *, id> *)uiSnapshot:(NSError **)error;
- (nullable NSDictionary<NSString *, id> *)runUIAction:(NSString *)surface requestJSON:(NSString *)request error:(NSError **)error;
// 面板消息只进入本插件注册的同步 handler；参数和返回均为有界 JSON，不提供宿主能力。
- (nullable NSDictionary<NSString *, id> *)runUIPanelMessage:(NSString *)method payloadJSON:(NSString *)payload error:(NSError **)error;
// 可从其他线程撤销；执行预算回调会终止忙循环。停止不运行不可信的 deactivate 代码。
- (void)revoke;
- (void)stop;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end
NS_ASSUME_NONNULL_END
