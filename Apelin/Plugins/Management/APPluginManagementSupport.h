// SPDX-License-Identifier: MIT
#pragma once
#import "../Storage/APPluginStore.h"

NS_ASSUME_NONNULL_BEGIN
// 下载字节只在本函数内解 ZIP；不解压到磁盘，不编译或执行脚本。
FOUNDATION_EXPORT APPreparedPlugin * _Nullable APPrepareManagedPluginArchive(NSData *archive, NSString * _Nullable expectedID, NSString * _Nullable expectedVersion, NSError **error);

__attribute__((objc_subclassing_restricted))
@interface APPluginManagementDocument : NSObject
@property (nonatomic, readonly, copy) NSString *JSON NS_SWIFT_NAME(json);
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

// 与 Plugins 分离的管理数据，只保存源和用户配置，不写原生授权记录。
// 无法读取的文档原地保留并报错，不能用空状态覆盖。写入比较完整旧快照。
__attribute__((objc_subclassing_restricted))
@interface APPluginManagementDataStore : NSObject
- (nullable instancetype)initWithDataRootURL:(NSURL *)root error:(NSError **)error NS_SWIFT_NAME(init(dataRoot:));
- (nullable APPluginManagementDocument *)readDocument:(NSError **)error NS_SWIFT_NAME(readDocument());
- (nullable APPluginManagementDocument *)writeJSON:(NSString *)JSON replacingDocument:(APPluginManagementDocument *)document error:(NSError **)error NS_SWIFT_NAME(writeJSON(_:replacing:));
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

__attribute__((objc_subclassing_restricted))
@interface APPluginPackageExport : NSObject
@property (nonatomic, readonly, copy) NSURL *URL NS_SWIFT_NAME(url);
// 只回收本对象创建且身份与字节未变的文件和空目录，不递归清理。
- (BOOL)finish:(NSError **)error;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end
FOUNDATION_EXPORT APPluginPackageExport * _Nullable APExportManagedPlugin(APPluginStore *store, APPluginRecord *record, NSURL *temporaryRoot, NSError **error);
FOUNDATION_EXPORT APPreparedPlugin * _Nullable APCreateManagedPlugin(NSString *identifier, NSString *name, NSError **error);
NS_ASSUME_NONNULL_END
