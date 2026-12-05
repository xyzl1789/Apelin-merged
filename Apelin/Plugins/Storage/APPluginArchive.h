// SPDX-License-Identifier: MIT
#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// Native-only ZIP32 APIs. Both directions operate on immutable in-memory bytes;
// the reader rejects links, special files, duplicate paths, ZIP64, encryption,
// malformed descriptors, CRC errors and expansion beyond the plugin budget.
NSDictionary<NSString *, NSData *> * _Nullable APPluginReadPackageZIP(NSData *archive, NSError **error);
NSData * _Nullable APPluginWritePackageArchive(NSDictionary<NSString *, NSData *> *files, NSError **error);
NS_ASSUME_NONNULL_END
