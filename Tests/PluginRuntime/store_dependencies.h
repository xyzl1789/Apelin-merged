#pragma once
#import <Foundation/Foundation.h>
#import <sys/stat.h>
#import <unistd.h>

// 仅在编译测试对象时替换系统边界；生产实现不含测试分支或全局开关。
int APPluginTestRename(int fromFD, const char *from, int toFD, const char *to, unsigned int flags);
int APPluginTestSync(int fd);
ssize_t APPluginTestWrite(int fd, const void *bytes, size_t length);
ssize_t APPluginTestRead(int fd, void *bytes, size_t length);
int APPluginTestUnlink(int parent, const char *name, int flags);
#define renameatx_np APPluginTestRename
#define fsync APPluginTestSync
#define write APPluginTestWrite
#define read APPluginTestRead
#define unlinkat APPluginTestUnlink
