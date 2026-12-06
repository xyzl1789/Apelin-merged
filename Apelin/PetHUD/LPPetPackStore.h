// SPDX-License-Identifier: MIT
#pragma once
#import "LPPetPack.h"

NS_ASSUME_NONNULL_BEGIN
// 只保留清单、文件身份和摘要；列表不同时持有所有图像字节。
__attribute__((objc_subclassing_restricted))
@interface LPPetPackRecord : NSObject
@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly, copy) NSString *displayName;
@property (nonatomic, readonly, copy) NSDictionary<NSString *, id> *manifest;
@property (nonatomic, readonly) NSUInteger totalBytes;
// 与原生存储命名空间绑定；不从清单中的声明推断官方身份。
@property (nonatomic, readonly) BOOL officialOverride;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

__attribute__((objc_subclassing_restricted))
@interface LPPetPackListing : NSObject
@property (nonatomic, readonly, copy) NSArray<LPPetPackRecord *> *records;
// 无效、隐藏或未识别的条目原地保留，不因列表读取失败清空目录。
@property (nonatomic, readonly, copy) NSArray<NSString *> *warnings;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

__attribute__((objc_subclassing_restricted))
@interface LPTemporaryPetPackExport : NSObject
@property (nonatomic, readonly, copy) NSURL *fileURL;
// 只清理本次创建且身份未变的普通 ZIP 和空目录；分享结束或取消均须调用。
- (BOOL)finish;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

// 所有写操作串行并取得目录级非阻塞锁；不读写偏好、不发系统通知、不运行 HUD。
// dataRoot 必须已经存在，只允许按需创建其直接子目录 Pets。
__attribute__((objc_subclassing_restricted))
@interface LPPetPackStore : NSObject
- (nullable instancetype)initWithDataRootURL:(NSURL *)dataRoot createIfMissing:(BOOL)create error:(NSError **)error NS_SWIFT_NAME(init(dataRoot:create:));
- (nullable LPPetPackListing *)readListing:(NSError **)error NS_SWIFT_NAME(readListing());
// 不存在时返回 nil 且无错误；同名无效条目或大小写别名必须报错，不能当成空位。
- (nullable LPPetPackRecord *)snapshotForIdentifier:(NSString *)identifier error:(NSError **)error __attribute__((swift_error(nonnull_error))) NS_SWIFT_NAME(snapshot(identifier:));
// replacing 为 nil 只准新增，非 nil 必须与确认前同一目录、文件身份和内容一致。
- (BOOL)installPreparedPack:(LPPreparedPetPack *)pack replacing:(nullable LPPetPackRecord *)record error:(NSError **)error NS_SWIFT_NAME(install(_:replacing:));
- (BOOL)removeRecord:(LPPetPackRecord *)record error:(NSError **)error NS_SWIFT_NAME(remove(_:));
- (BOOL)validateRecord:(LPPetPackRecord *)record error:(NSError **)error NS_SWIFT_NAME(validate(_:));
- (nullable LPTemporaryPetPackExport *)exportRecord:(LPPetPackRecord *)record temporaryRoot:(NSURL *)temporaryRoot error:(NSError **)error NS_SWIFT_NAME(export(_:temporaryRoot:));
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end
NS_ASSUME_NONNULL_END
