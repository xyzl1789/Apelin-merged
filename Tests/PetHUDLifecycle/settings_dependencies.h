#pragma once
#import <Foundation/Foundation.h>

// 仅由回归脚本强制包含到生产 LPSettings.m：替换存储依赖，不改写生产实现。
// 所有偏好和通知均留在测试进程内，不接触用户 CFPreferences 或 Darwin 通知中心。
@interface LPPetTestBundle : NSObject
+ (instancetype)mainBundle;
@property (nonatomic, copy, readonly) NSString *bundleIdentifier;
@end
Boolean LPPetTestSynchronize(CFStringRef domain);
CFPropertyListRef LPPetTestCopyValue(CFStringRef key, CFStringRef domain) CF_RETURNS_RETAINED;
CFDictionaryRef LPPetTestCopyMultiple(CFArrayRef keys, CFStringRef domain, CFStringRef user, CFStringRef host) CF_RETURNS_RETAINED;
void LPPetTestSetValue(CFStringRef key, CFPropertyListRef value, CFStringRef domain);
void LPPetTestSetMultiple(CFDictionaryRef values, CFArrayRef removed, CFStringRef domain, CFStringRef user, CFStringRef host);
uint32_t LPPetTestNotify(const char *name);

#define NSBundle LPPetTestBundle
#define CFPreferencesAppSynchronize LPPetTestSynchronize
#define CFPreferencesCopyAppValue LPPetTestCopyValue
#define CFPreferencesCopyMultiple LPPetTestCopyMultiple
#define CFPreferencesSetAppValue LPPetTestSetValue
#define CFPreferencesSetMultiple LPPetTestSetMultiple
#define notify_post LPPetTestNotify
