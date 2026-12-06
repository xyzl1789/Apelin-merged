// SPDX-License-Identifier: MIT
#pragma once
#import "../Runtime/APPluginRuntime.h"

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSErrorDomain const APPluginStoreErrorDomain;
typedef NS_ERROR_ENUM(APPluginStoreErrorDomain, APPluginStoreError) {
    APPluginStoreInvalid = 1, APPluginStoreChanged, APPluginStoreConflict,
    APPluginStoreBusy, APPluginStoreLimit, APPluginStoreWriteFailed, APPluginStoreUncertain,
};

// 必须在文件提供者协调读取回调内调用。只接普通插件目录或 ZIP32 包；目录与归档均冻结
// manifest.json、backend.js 及可选 ui/ 静态资源的完整固定字节，不执行、不安装或启用。
APPreparedPlugin * _Nullable APPreparePluginAtDirectory(NSURL *directory, NSError **error);
APPreparedPlugin * _Nullable APPreparePluginAtURL(NSURL *url, NSError **error);

__attribute__((objc_subclassing_restricted))
@interface APPluginRecord : NSObject
@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly, copy) NSString *displayName;
@property (nonatomic, readonly, copy) NSDictionary<NSString *, id> *manifest;
@property (nonatomic, readonly, copy) NSString *reviewDigest;
@property (nonatomic, readonly, copy) NSArray<NSString *> *requestedCapabilities;
@property (nonatomic, readonly, getter=isEnabled) BOOL enabled;
@property (nonatomic, readonly, copy) NSString *authorizationRevision;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

__attribute__((objc_subclassing_restricted))
@interface APPluginListing : NSObject
@property (nonatomic, readonly, copy) NSArray<APPluginRecord *> *records;
// 单条损坏、未知条目或旧事务原地保留；不拿空列表覆盖磁盘状态。
@property (nonatomic, readonly, copy) NSArray<NSString *> *warnings;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

// 仅供主应用人工管理及监督适配器使用；没有 JS、RPC 或 daemon 授权调用者。
// 授权记录不是密码学凭证，不能抵御同 UID 或 root 篡改；不能替代独立宿主认证与隔离门禁。
__attribute__((objc_subclassing_restricted))
@interface APPluginStore : NSObject
// 真实数据根须已存在；最多创建直接子目录 Plugins。所有写操作有串行同步和目录级锁。
- (nullable instancetype)initWithDataRootURL:(NSURL *)root createIfMissing:(BOOL)create error:(NSError **)error NS_SWIFT_NAME(init(dataRoot:create:));
- (nullable APPluginListing *)readListing:(NSError **)error NS_SWIFT_NAME(readListing());
- (nullable APPluginRecord *)snapshotForIdentifier:(NSString *)identifier error:(NSError **)error __attribute__((swift_error(nonnull_error))) NS_SWIFT_NAME(snapshot(identifier:));
// 新增和替换都清除旧授权，不能因 ID、版本或原字节相同自动恢复执行。
- (BOOL)installPreparedPlugin:(APPreparedPlugin *)plugin replacing:(nullable APPluginRecord *)record error:(NSError **)error NS_SWIFT_NAME(install(_:replacing:));
// 必须从当前人工确认页传入原生快照及明确审核的摘要和完整能力集，不能信任插件自述。
- (BOOL)authorizeRecord:(APPluginRecord *)record reviewedDigest:(NSString *)digest capabilities:(NSArray<NSString *> *)capabilities error:(NSError **)error NS_SWIFT_NAME(authorize(_:reviewedDigest:capabilities:));
// 停用只持久化新修订。未来调用者须先撤销并停止该插件的运行实例，再落盘并回读结果；
// 写入失败可能保留旧启用记录，不能把失败说成已撤销，也不能据旧记录自动重启。
- (BOOL)disableRecord:(APPluginRecord *)record error:(NSError **)error NS_SWIFT_NAME(disable(_:));
- (BOOL)removeRecord:(APPluginRecord *)record error:(NSError **)error NS_SWIFT_NAME(remove(_:));
- (BOOL)validateRecord:(APPluginRecord *)record error:(NSError **)error NS_SWIFT_NAME(validate(_:));
// 管理导出读取：校验同一原生记录、目录身份和固定字节，但不要求插件已启用。
// 返回准备对象不授予执行权；禁止用它替代 authorizedPluginForRecord 的运行门禁。
- (nullable APPreparedPlugin *)preparedPluginForRecord:(APPluginRecord *)record error:(NSError **)error NS_SWIFT_NAME(preparedPlugin(for:));
// 重新验证目录、三份文件、摘要及授权后才返回冻结对象；不是可携带的执行授权或运行实例。
// 后续监督器每次派发仍须复核当前 revision；撤销、换包或删除不会自动停止既有实例。
- (nullable APPreparedPlugin *)authorizedPluginForRecord:(APPluginRecord *)record error:(NSError **)error NS_SWIFT_NAME(authorizedPlugin(for:));
// 重新校验当前启用记录后返回其不可变 UI 资源字节；不返回磁盘路径。
- (nullable NSDictionary<NSString *, NSData *> *)panelFilesForRecord:(APPluginRecord *)record error:(NSError **)error NS_SWIFT_NAME(panelFiles(for:));
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end
NS_ASSUME_NONNULL_END
