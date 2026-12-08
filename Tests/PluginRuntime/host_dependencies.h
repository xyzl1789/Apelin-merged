#pragma once
#import "../../Apelin/Plugins/Host/APPluginChannel.h"
#include <dlfcn.h>
#include <spawn.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <signal.h>
#include <unistd.h>

// 只在测试编译时强制包含。生产文件没有测试标志、路径或隔离回退。
bool APPluginTestTrusted(const APProcessSnapshot *snapshot);
bool APPluginTestResourceLimits(const APProcessSnapshot *snapshot);
int APPluginTestHostStat(const char *path, struct stat *metadata);
#define stat(path, metadata) APPluginTestHostStat(path, metadata)
char *APPluginTestTemporary(char *path);
void *APPluginTestSymbol(void *handle, const char *name);
int APPluginTestSpawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                       const posix_spawnattr_t *attributes, char *const arguments[], char *const environment[]);
int APPluginTestKill(pid_t pid, int signal);
pid_t APPluginTestWait(pid_t pid, int *status, int options);
#define waitpid APPluginTestWait
#include <sys/socket.h>
ssize_t APPluginTestReceive(int fd, void *bytes, size_t length, int flags);
#define recv APPluginTestReceive
#define APProcessSnapshotHasTrustedExecutable APPluginTestTrusted
#define APPluginApplyResourceLimits APPluginTestResourceLimits
#define mkdtemp APPluginTestTemporary
#define dlsym APPluginTestSymbol
#define posix_spawn APPluginTestSpawn
#define kill APPluginTestKill
