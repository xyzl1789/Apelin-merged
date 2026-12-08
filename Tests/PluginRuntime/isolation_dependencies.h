#pragma once
#import "../../Apelin/Plugins/Host/APPluginChannel.h"
#include <dlfcn.h>
#include <fcntl.h>
#include <sys/resource.h>
#include <unistd.h>

// 仅编译门禁负向夹具时替换系统依赖，不申请真实沙箱或修改测试进程限制。
bool APPluginGateTrusted(const APProcessSnapshot *snapshot);
int APPluginGateGetLimit(int resource, struct rlimit *value);
int APPluginGateSetLimit(int resource, const struct rlimit *value);
bool APPluginFixtureResourceLimits(const APProcessSnapshot *snapshot);
#define APProcessSnapshotHasTrustedExecutable APPluginGateTrusted
#define getrlimit APPluginGateGetLimit
#define setrlimit APPluginGateSetLimit
