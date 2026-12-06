// SPDX-License-Identifier: MIT
#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSErrorDomain const LPPetPackErrorDomain;
typedef NS_ERROR_ENUM(LPPetPackErrorDomain, LPPetPackError) {
    LPPetPackInvalidSource = 1,
    LPPetPackChangedSource,
    LPPetPackInvalidManifest,
    LPPetPackInvalidImage,
    LPPetPackInvalidZIP,
    LPPetPackLimitExceeded,
    LPPetPackInvalidStore,
    LPPetPackChangedTarget,
    LPPetPackConflict,
    LPPetPackStoreBusy,
    LPPetPackStorageFailure,
    LPPetPackCommitUncertain,
};

// 只持有已验证的私有字节，不保留原始 URL。准备完成不表示已经安装或启用。
__attribute__((objc_subclassing_restricted))
@interface LPPreparedPetPack : NSObject
@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly, copy) NSDictionary<NSString *, id> *manifest;
@property (nonatomic, readonly) NSUInteger totalBytes;
// 只由原生官方准备入口赋值，不接受清单自述；普通入口始终为 NO。
@property (nonatomic, readonly) BOOL officialOverride;
// 原生存储层与测试专用；Swift 接点须使用不含 Data 的封装，避免动态字节桥。
@property (nonatomic, readonly, copy) NSDictionary<NSString *, NSData *> *files
    NS_SWIFT_UNAVAILABLE("请通过角色包原生存储封装访问固定字节");
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

// 调用方须在 SecurityScopedFileReader 的协调读取回调内调用。只读单层目录或 ZIP，
// 不启动进程、不联网、不解压到磁盘、不修改偏好，不接受 builtin.* 角色。
LPPreparedPetPack * _Nullable LPPreparePetPackAtURL(NSURL *url, NSError **error);

// 字节入口和内存 ZIP 导出只供原生层使用；不直接暴露 Swift Data 动态接口。
LPPreparedPetPack * _Nullable LPPreparePetPackZIPData(NSData *data, NSError **error)
    NS_SWIFT_UNAVAILABLE("请通过角色包原生存储封装处理 ZIP");
NSData * _Nullable LPCopyPetPackZIP(LPPreparedPetPack *pack, NSError **error)
    NS_SWIFT_UNAVAILABLE("请通过角色包原生存储封装导出 ZIP");
NS_ASSUME_NONNULL_END
