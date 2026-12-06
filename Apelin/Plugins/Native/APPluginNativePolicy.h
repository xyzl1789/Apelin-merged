// SPDX-License-Identifier: MIT
// 基于 Luros v1.0.8（93341227）；版权及许可见同目录 LICENSE。
#pragma once
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
NS_ASSUME_NONNULL_BEGIN
// 仅供主应用标记安全边界；插件没有清除此标记的操作。须在主线程调用。
FOUNDATION_EXPORT void APPluginNativeSetProtectedRoot(UIView *view, BOOL protectedRoot);
FOUNDATION_EXPORT BOOL APNativeProtectedObject(id object);
FOUNDATION_EXPORT BOOL APNativeJSON(id value, NSUInteger byteLimit);
FOUNDATION_EXPORT id APNativeEventValue(id _Nullable value);
FOUNDATION_EXPORT NSString * _Nullable APNativePropertyHint(id target, NSString *key);
FOUNDATION_EXPORT BOOL APNativePropertyAllowed(id target, NSString *key);
FOUNDATION_EXPORT id _Nullable APNativeReadProperty(id target, NSString *key, NSError **error);
FOUNDATION_EXPORT BOOL APNativeWriteProperty(id target, NSString *key, id _Nullable value, NSError **error);
FOUNDATION_EXPORT BOOL APNativeHookAllowed(Class cls, NSString *selector, NSString *signature);
FOUNDATION_EXPORT NSString * _Nullable APNativeHookProperty(NSString *selector);
FOUNDATION_EXPORT BOOL APNativeMethodMatches(Method method, NSString *signature);
FOUNDATION_EXPORT NSError *APNativeError(NSInteger code, NSString *message);
// 进程级归属只在主线程访问，以会话随机令牌而非插件 ID 为单位。
FOUNDATION_EXPORT NSString * _Nullable APNativeObjectOwner(id _Nullable object);
FOUNDATION_EXPORT void APNativeOwnObject(id object, NSString *owner);
FOUNDATION_EXPORT void APNativeDisownObject(id object, NSString *owner);
FOUNDATION_EXPORT BOOL APNativeClaimProperty(id target, NSString *key, NSString *owner, NSError **error);
FOUNDATION_EXPORT BOOL APNativePropertyAvailable(id target, NSString *key, NSString *owner);
FOUNDATION_EXPORT void APNativeReleaseClaims(NSString *owner, NSHashTable * _Nullable targets);
FOUNDATION_EXPORT BOOL APNativeRateAllow(NSString *pluginIdentifier);
NS_ASSUME_NONNULL_END
