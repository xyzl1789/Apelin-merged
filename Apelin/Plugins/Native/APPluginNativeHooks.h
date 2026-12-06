// SPDX-License-Identifier: MIT
// 基于 Luros v1.0.8（93341227）；版权及许可见同目录 LICENSE。
#pragma once
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
// 回调仅排队异步事件；不得等待 JS、网络或 IPC 的同步返回。
@interface APPluginNativeHooks : NSObject
- (instancetype)initWithOwnerToken:(NSString *)token;
- (BOOL)installID:(NSString *)identifier className:(NSString *)className selector:(NSString *)selector
            mode:(NSString *)mode signature:(NSString *)signature
          filter:(BOOL (^)(id target))filter
            emit:(void (^)(NSString *identifier, NSArray *arguments))emit error:(NSError **)error;
- (BOOL)removeID:(NSString *)identifier;
- (void)restore;
@property(nonatomic, readonly) NSUInteger count;
@end
NS_ASSUME_NONNULL_END
