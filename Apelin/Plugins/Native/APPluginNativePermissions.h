// SPDX-License-Identifier: MIT
#pragma once
#import "../Storage/APPluginStore.h"

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSNotificationName const APPluginNativePermissionsDidChangeNotification;
FOUNDATION_EXPORT NSErrorDomain const APPluginNativePermissionErrorDomain;

// 仅主应用人工权限页可写；独立 JS 宿主没有这个对象或偏好访问能力。
// 额外授权绑定完整审核摘要和原授权修订，换包、停用再启用均须重新确认。
__attribute__((objc_subclassing_restricted))
@interface APPluginNativePermissions : NSObject
- (instancetype)initWithDefaults:(NSUserDefaults *)defaults;
@property (nonatomic, readonly, getter=isMasterEnabled) BOOL masterEnabled;
- (BOOL)hasGrantForRecord:(APPluginRecord *)record NS_SWIFT_NAME(hasGrant(for:));
- (BOOL)setMasterEnabled:(BOOL)enabled error:(NSError **)error NS_SWIFT_NAME(setMasterEnabled(_:));
- (BOOL)setGranted:(BOOL)granted forRecord:(APPluginRecord *)record error:(NSError **)error NS_SWIFT_NAME(setGranted(_:for:));
// 只撤销明确给出的插件，不清空其他插件或未知条目。
- (BOOL)removeGrantForIdentifier:(NSString *)identifier error:(NSError **)error NS_SWIFT_NAME(removeGrant(for:));
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end
NS_ASSUME_NONNULL_END
