#pragma once
#import <Foundation/Foundation.h>
#import <stdio.h>
#import <sys/types.h>
#import <unistd.h>

// 测试只替换系统调用边界，仍执行生产存储；不改写实现、不访问真实角色目录。
int LPPetTestRename(int fromFD, const char *from, int toFD, const char *to, unsigned int flags);
int LPPetTestSync(int fd);
ssize_t LPPetTestWrite(int fd, const void *bytes, size_t length);
int LPPetTestUnlink(int parent, const char *name, int flags);
#define renameatx_np LPPetTestRename
#define fsync LPPetTestSync
#define write LPPetTestWrite
#define unlinkat LPPetTestUnlink
