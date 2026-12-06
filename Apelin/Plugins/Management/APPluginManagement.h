// SPDX-License-Identifier: MIT
#pragma once
#import "../Storage/APPluginStore.h"

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSErrorDomain const APPluginManagementErrorDomain;
typedef NS_ERROR_ENUM(APPluginManagementErrorDomain, APPluginManagementError) {
    APPluginManagementInvalidReview = 1, APPluginManagementReviewConsumed, APPluginManagementUncertain,
};
typedef NS_ENUM(NSInteger, APPluginManagementAction) {
    APPluginManagementActionInstall = 1, APPluginManagementActionAuthorize,
    APPluginManagementActionDisable, APPluginManagementActionRemove,
};

// 仅给主应用人工确认页使用，不是 JS／RPC 可携带的执行凭证。元数据为本次固定原生快照。
__attribute__((objc_subclassing_restricted))
@interface APPluginManagementReview : NSObject
@property (nonatomic, readonly) APPluginManagementAction action;
@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly, copy) NSString *displayName;
@property (nonatomic, readonly, copy) NSString *version;
@property (nonatomic, readonly, copy) NSString *reviewDigest;
@property (nonatomic, readonly, copy) NSArray<NSString *> *requestedCapabilities;
// 只读本次审核实际绑定的冻结原文，不按来源 URL 重新读取，也不执行。
@property (nonatomic, readonly, copy) NSString *reviewedManifestJSON;
@property (nonatomic, readonly, copy) NSString *reviewedEntrySource;
@property (nonatomic, readonly, copy) NSArray<NSString *> *reviewedResourcePaths;
@property (nonatomic, readonly, nullable) APPluginRecord *previousRecord;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

__attribute__((objc_subclassing_restricted))
@interface APPluginManagementOutcome : NSObject
@property (nonatomic, readonly, nullable) APPluginRecord *record;
@property (nonatomic, readonly, getter=isRemoved) BOOL removed;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

// 文件写入仍由 APPluginStore 的同步器和目录锁保护；不执行脚本，不拥有任何进程。
// 调用 commit 前必须由 PluginSupervisor 保持维护互斥并确认旧宿主已停止，直到写后回读结束。
__attribute__((objc_subclassing_restricted))
@interface APPluginManagementSession : NSObject
- (instancetype)initWithStore:(APPluginStore *)store;
- (nullable APPluginManagementReview *)reviewImport:(APPreparedPlugin *)prepared error:(NSError **)error NS_SWIFT_NAME(reviewImport(_:));
- (nullable APPluginManagementReview *)reviewRecord:(APPluginRecord *)record action:(APPluginManagementAction)action error:(NSError **)error NS_SWIFT_NAME(reviewRecord(_:action:));
// 只能提交本实例创建的确认，任何尝试均消费一次。失败须重新读取和人工确认，不能盲目重试。
// 导入（包括同字节重装）一律停用；授权只保存记录，不启动。所有成功都重新读取校验结果。
- (nullable APPluginManagementOutcome *)commitReview:(APPluginManagementReview *)review error:(NSError **)error NS_SWIFT_NAME(commit(_:));
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end
NS_ASSUME_NONNULL_END
#import "APPluginManagementSupport.h"
