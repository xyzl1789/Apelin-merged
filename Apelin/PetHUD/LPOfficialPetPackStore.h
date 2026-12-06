// SPDX-License-Identifier: MIT
#pragma once
#import "LPPetPackStore.h"

NS_ASSUME_NONNULL_BEGIN
// 调用方必须从原生固定的 LurosPets 官方下载映射取得字节，不能由插件、ZIP 字段
// 或外部文件导入选择此入口。只接受四个内置 ID；这不是远端签名或内容真伪的证明。
// C 入口复制 NSData 的当前字节，不经过 @objc dynamic Data 方法。
LPPreparedPetPack * _Nullable LPPrepareOfficialPetPackZIPData(NSData *data, NSError **error)
    NS_SWIFT_UNAVAILABLE("请通过原生官方商店下载并准备固定字节");
BOOL LPIsOfficialPetIdentifier(NSString *identifier);

// 只在 dataRoot 的直接子目录 OfficialPets 操作，永不修改 bundle 或旧 Pets。
// 清单、快照和替换审核继续复用普通包模型；两个存储不能互用准备包或记录。
__attribute__((objc_subclassing_restricted))
@interface LPOfficialPetPackStore : NSObject
- (nullable instancetype)initWithDataRootURL:(NSURL *)dataRoot createIfMissing:(BOOL)create error:(NSError **)error NS_SWIFT_NAME(init(dataRoot:create:));
- (nullable LPPetPackListing *)readListing:(NSError **)error NS_SWIFT_NAME(readListing());
- (nullable LPPetPackRecord *)snapshotForIdentifier:(NSString *)identifier error:(NSError **)error __attribute__((swift_error(nonnull_error))) NS_SWIFT_NAME(snapshot(identifier:));
// replacing 为 nil 只准新增；替换必须持有人工确认前读取的当前覆盖快照。
- (BOOL)installPreparedPack:(LPPreparedPetPack *)pack replacing:(nullable LPPetPackRecord *)record error:(NSError **)error NS_SWIFT_NAME(install(_:replacing:));
// 移除覆盖即恢复包内原角色；不重写头像、总开关、偏好或通知。
- (BOOL)removeRecord:(LPPetPackRecord *)record error:(NSError **)error NS_SWIFT_NAME(remove(_:));
- (BOOL)validateRecord:(LPPetPackRecord *)record error:(NSError **)error NS_SWIFT_NAME(validate(_:));
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

// 给 HUD 的只读接点，dataRoot 由调用方在每次启动按当前安装位置解析。
// 缺失、链接、非法条目、锁冲突或换绑一律返回 nil，调用方须回退包内角色。
// 修订探针只核对目录和所有文件的身份／时间，不解码图像，也不创建目录。
// 非空修订不是有效覆盖凭证；字节读取还会验证完整清单、ID及全部图像。
NSString * _Nullable LPOfficialPetOverrideRevision(NSString *dataRoot, NSString *identifier);
NSData * _Nullable LPReadOfficialPetOverrideAsset(NSString *dataRoot, NSString *identifier, NSString *name, NSUInteger maximumBytes)
    NS_SWIFT_UNAVAILABLE("仅供原生只读资产解析使用");
NS_ASSUME_NONNULL_END
