// 仅运行生产资源限制门禁判断，系统调用全部为编译期替身；不得把本结果写成真实 OS 沙箱已生效。
#import "isolation_dependencies.h"
#include <errno.h>

static unsigned checks, limits;
static BOOL trusted = YES, getFailed, setFailed, limitIgnored;
static struct rlimit values[RLIM_NLIMITS];
static void Require(BOOL value, NSString *message) {
    checks++;
    if (!value) { fprintf(stderr, "插件资源限制回归失败：%s\n", message.UTF8String); exit(1); }
}
static void Reset(void) {
    limits = 0;
    trusted = YES; getFailed = setFailed = limitIgnored = NO;
    for (int i = 0; i < RLIM_NLIMITS; ++i) values[i] = (struct rlimit){RLIM_INFINITY, RLIM_INFINITY};
}
bool APPluginGateTrusted(const APProcessSnapshot *p) { return trusted && p && p->pid == getpid(); }
int APPluginGateGetLimit(int resource, struct rlimit *value) {
    Require(resource >= 0 && resource < RLIM_NLIMITS, @"限制种类有界");
    if (getFailed) return -1;
    *value = values[resource]; return 0;
}
int APPluginGateSetLimit(int resource, const struct rlimit *value) {
    Require(resource == RLIMIT_CORE || resource == RLIMIT_FSIZE || resource == RLIMIT_NOFILE || resource == RLIMIT_CPU,
            @"只收紧本进程明确的资源种类");
    limits++;
    if (setFailed) return -1;
    if (!limitIgnored) values[resource] = *value;
    return 0;
}
bool APPluginFixtureResourceLimits(const APProcessSnapshot *snapshot) {
    return APPluginApplyResourceLimits(snapshot);
}
int main(void) {
    @autoreleasepool {
        APProcessSnapshot process;
        Require(APProcessSnapshotRead(getpid(), &process), @"真实当前进程快照");
        process.arguments.count = 2; process.arguments.offsets[1] = process.arguments.used;
        strcpy(process.arguments.bytes + process.arguments.used, "--plugin-host"); process.arguments.used += 14;
        Reset(); Require(APPluginFixtureResourceLimits(&process) && limits == 4, @"四项资源限制全部生效才可过门禁");
        Reset(); trusted = NO; Require(!APPluginFixtureResourceLimits(&process) && !limits, @"不可信执行文件失败关闭");
        Reset(); getFailed = YES; Require(!APPluginFixtureResourceLimits(&process) && !limits, @"限制不可读失败关闭");
        Reset(); setFailed = YES; Require(!APPluginFixtureResourceLimits(&process) && limits == 1, @"限制写入失败关闭");
        Reset(); limitIgnored = YES; Require(!APPluginFixtureResourceLimits(&process) && limits == 1, @"设置返回成功但回读未生效仍拒绝");
        printf("插件资源限制门禁：%u 项替身断言通过；没有申请真实沙箱或更改测试进程限制。\n", checks);
        return 0;
    }
}
