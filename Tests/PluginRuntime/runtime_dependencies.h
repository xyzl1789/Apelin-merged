#pragma once
#import <dlfcn.h>
// 只由测试脚本强制包含；生产不读取测试标记，也没有无预算回退路径。
void *APPluginTestSymbol(void *handle, const char *name);
#define dlsym APPluginTestSymbol
