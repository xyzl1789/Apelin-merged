// SPDX-License-Identifier: MIT
#pragma once
#import <Foundation/Foundation.h>
#import "../PetHUD/LPPetPack.h"
NS_ASSUME_NONNULL_BEGIN

/// 目录数据不是安装授权；构造器不公开，路径只由固定 LurosPets 源解析。
__attribute__((objc_subclassing_restricted))
@interface PetStoreEntry : NSObject
@property(nonatomic, readonly, copy) NSString *identifier;
@property(nonatomic, readonly, copy) NSString *displayName;
@property(nonatomic, readonly, copy) NSString *version;
@property(nonatomic, readonly, copy) NSString *author;
@property(nonatomic, readonly, copy) NSString *summary;
@property(nonatomic, readonly, copy) NSString *manifestPath;
@property(nonatomic, readonly) BOOL builtin;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

/// 固定的审核字节；显示完整摘要，安装阶段不重新联网。
__attribute__((objc_subclassing_restricted))
@interface PetStoreDownload : NSObject
@property(nonatomic, readonly, strong) LPPreparedPetPack *preparedPack;
@property(nonatomic, readonly, copy) NSString *reviewDigest;
@property(nonatomic, readonly, copy) NSString *source;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

/// 每个实例只执行一次操作。无 Cookie、凭据、持久缓存和外部 URL，不在磁盘暂存下载。
__attribute__((objc_subclassing_restricted))
@interface PetStoreClient : NSObject
- (void)fetchCatalogWithCompletion:(void (^)(NSArray<PetStoreEntry *> * _Nullable entries, NSError * _Nullable error))completion NS_SWIFT_NAME(fetchCatalog(completion:));
- (void)prepareEntry:(PetStoreEntry *)entry completion:(void (^)(PetStoreDownload * _Nullable download, NSError * _Nullable error))completion NS_SWIFT_NAME(prepareEntry(_:completion:));
- (void)cancel;
@end
NS_ASSUME_NONNULL_END
