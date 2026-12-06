// SPDX-License-Identifier: MIT
#pragma once
#import "APPluginRuntime.h"

NS_ASSUME_NONNULL_BEGIN
enum { APPluginManifestLimit = 64 * 1024, APPluginSourceLimit = 256 * 1024,
       APPluginPanelArchiveLimit = 8 * 1024 * 1024 + 64 * 1024 + 256 * 1024 + 128 * 1024,
       APPluginPanelTotalLimit = 8 * 1024 * 1024, APPluginPanelFileLimit = 64,
       APPluginPanelEntryLimit = 1024 * 1024, APPluginPanelAssetLimit = 2 * 1024 * 1024,
       APPluginJSONLimit = 64 * 1024, APPluginNodeLimit = 4096, APPluginDepthLimit = 16,
       APPluginToolLimit = 32, APPluginHooksPerEvent = 8 };
BOOL APPluginReject(NSError **error, APPluginError code);
id _Nullable APPluginParseJSON(NSString *json, NSError **error);
BOOL APPluginIdentifier(NSString *value);
BOOL APPluginText(id value, NSUInteger limit, BOOL empty);
BOOL APPluginOnlyKeys(NSDictionary *value, NSArray<NSString *> *keys);
BOOL APPluginConfiguration(NSDictionary *manifest, NSDictionary *configuration);
BOOL APPluginNativeOperation(NSString *operation);
BOOL APPluginSchema(NSDictionary *schema, NSUInteger depth);
BOOL APPluginMatchesSchema(id value, NSDictionary *schema, NSUInteger depth);
BOOL APPluginUISpec(NSDictionary *value, NSString *surface);
BOOL APPluginUIInput(NSDictionary *value, NSString *surface);
BOOL APPluginUIResponse(NSDictionary *value);
BOOL APPluginUISnapshotObject(NSDictionary *value, NSString *identifier, NSString *digest);
@interface APPreparedPlugin (NativeCore)
- (NSString *)ap_entrySource;
- (NSString *)ap_manifestJSON;
- (NSDictionary *)ap_manifest;
- (NSString *)ap_toolPrefix;
- (nullable NSString *)ap_panelEntry;
- (NSDictionary<NSString *, NSData *> *)ap_panelFiles;
- (nullable NSData *)ap_panelArchive;
@end
APPreparedPlugin * _Nullable APPreparePluginWithPanelFiles(NSString *manifestJSON, NSString *entrySource,
                                                            NSDictionary<NSString *, NSData *> *panelFiles,
                                                            NSError **error);
NS_ASSUME_NONNULL_END
