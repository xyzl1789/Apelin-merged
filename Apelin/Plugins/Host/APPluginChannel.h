// SPDX-License-Identifier: MIT
#pragma once
#import "../Runtime/APPluginInternal.h"
#include "../../../Shared/ProcessIdentity/ProcessIdentity.h"
#include <stdbool.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN
// 仅原生宿主内部使用，不桥接动态字节到 Swift，也不作为可扩展 RPC。
enum { APPluginFrameHeaderSize = 24, APPluginLoadLimit = 12 + APPluginPanelArchiveLimit + 4096 };
typedef NS_ENUM(uint8_t, APPluginOperation) {
    APPluginReady = 1, APPluginLoad, APPluginLoaded, APPluginRequest, APPluginResult,
    APPluginServiceRequest, APPluginServiceResult,
};
typedef bool (*APPluginGuard)(void *context);
uint64_t APPluginMonotonicNS(void);
bool APPluginDecodeHeader(const uint8_t *bytes, APPluginOperation operation, uint64_t sequence,
                          uint32_t limit, uint32_t *length);
BOOL APPluginSend(int fd, const APProcessSnapshot *peer, APPluginOperation operation, uint64_t sequence,
                  NSData *body, uint32_t limit, uint64_t deadline, APPluginGuard guard, void *context);
NSData * _Nullable APPluginReceive(int fd, const APProcessSnapshot *peer, APPluginOperation operation,
                                   uint64_t sequence, uint32_t limit, uint64_t deadline,
                                   APPluginGuard guard, void *context);
NSData * _Nullable APPluginReceiveAny(int fd, const APProcessSnapshot *peer, uint32_t limit, uint64_t deadline,
                                      APPluginGuard guard, void *context, APPluginOperation *operation,
                                      uint64_t *sequence);
NSData * _Nullable APPluginEncodeJSON(NSDictionary *value);
NSDictionary * _Nullable APPluginDecodeJSON(NSData *bytes);
bool APPluginMainRole(const APProcessSnapshot *process);
bool APPluginChildRole(const APProcessSnapshot *process);
bool APPluginMainExecutable(const APProcessSnapshot *process);
bool APPluginChildExecutable(const APProcessSnapshot *process);
bool APPluginChildExecutableMatches(const APProcessSnapshot *process, const char *expected);
bool APPluginDistinctExecutables(const APProcessSnapshot *left, const APProcessSnapshot *right);
// 必须在认证后、接收清单／源码前完成；仅能限制当前子角色。不可用或实际权限未被收紧则拒绝。
bool APPluginApplyIsolation(const APProcessSnapshot *own);
NS_ASSUME_NONNULL_END
