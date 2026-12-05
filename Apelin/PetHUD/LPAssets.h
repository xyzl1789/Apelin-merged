// SPDX-License-Identifier: MIT
#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// 外部角色包只读单层普通文件，先规范化，再用目录 FD 和 O_NOFOLLOW 固定本次字节。
BOOL LPIsSafeAssetComponent(NSString *value);
// 只读取已规范化目录的身份与时间，不读取或解码图像；用于原子换包后的缓存失效。
NSString * _Nullable LPExternalAvatarRevision(NSString *petsRoot, NSString *avatarID);
NSData * _Nullable LPReadPackAsset(NSString *petsRoot, NSString *avatarID, NSString *name, NSUInteger maximumBytes);
NS_ASSUME_NONNULL_END
