#pragma once
#import "../../Apelin/Plugins/Host/APPluginChannel.h"
#include <dlfcn.h>
#include <fcntl.h>
#include <sys/resource.h>
#include <unistd.h>

// 仅编译门禁负向夹具时替换系统依赖，不申请真实沙箱或修改测试进程限制。
bool APPluginGateTrusted(const APProcessSnapshot *snapshot);
void *APPluginGateLibrary(const char *path, int mode);
void *APPluginGateSymbol(void *handle, const char *name);
int APPluginGateOpen(const char *path, int flags, ...);
int APPluginGateClose(int fd);
int APPluginGateGetLimit(int resource, struct rlimit *value);
int APPluginGateSetLimit(int resource, const struct rlimit *value);
bool APPluginFixtureIsolation(const APProcessSnapshot *snapshot);
#define APPluginApplyIsolation APPluginFixtureIsolation
#define APProcessSnapshotHasTrustedExecutable APPluginGateTrusted
#define dlopen APPluginGateLibrary
#define dlsym APPluginGateSymbol
#define open APPluginGateOpen
#define close APPluginGateClose
#define getrlimit APPluginGateGetLimit
#define setrlimit APPluginGateSetLimit
