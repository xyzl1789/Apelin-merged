// SPDX-License-Identifier: MIT
#pragma once
#import "LPPetPack.h"

NS_ASSUME_NONNULL_BEGIN
enum {
    LPPackManifestLimit = 64 * 1024,
    LPPackImageLimit = 8 * 1024 * 1024,
    LPPackTotalLimit = 32 * 1024 * 1024,
    LPPackZIPLimit = LPPackTotalLimit + 128 * 1024,
    LPPackFileLimit = 17,
    LPPackPixelLimit = 4 * 1024 * 1024,
    LPPackTotalPixelLimit = 8 * 1024 * 1024,
};
// 仅原生存储使用已锚定的目录 FD；不经路径重新打开资源。
LPPreparedPetPack * _Nullable LPPackPrepareDirectoryFD(int fd, NSDictionary<NSString *, NSValue *> * _Nullable * _Nullable snapshots, NSError **error);
// 只供官方存储回读；共享同一文件／图像／清单边界，不开放普通目录导入。
LPPreparedPetPack * _Nullable LPPackPrepareOfficialDirectoryFD(int fd, NSDictionary<NSString *, NSValue *> * _Nullable * _Nullable snapshots, NSError **error);
BOOL LPPackReject(NSError **error, LPPetPackError code);
BOOL LPPackSafeComponent(NSString *value);
NSDictionary<NSString *, NSData *> * _Nullable LPPackReadZIP(NSData *bytes, NSError **error);
NSData * _Nullable LPPackWriteZIP(NSDictionary<NSString *, NSData *> *files, NSError **error);
NS_ASSUME_NONNULL_END
