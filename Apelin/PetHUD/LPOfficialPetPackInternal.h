// SPDX-License-Identifier: MIT
#pragma once
#import "LPPetPackStore.h"

NS_ASSUME_NONNULL_BEGIN
// 仅原生官方门面能选择独立命名空间；对外普通构造器固定 external。
@interface LPPetPackStore (LPOfficialStoreInternal)
- (nullable instancetype)initWithDataRootURL:(NSURL *)dataRoot createIfMissing:(BOOL)create officialOverrides:(BOOL)official error:(NSError **)error
    NS_SWIFT_UNAVAILABLE("请使用普通或官方的明确存储入口");
@end
NS_ASSUME_NONNULL_END
