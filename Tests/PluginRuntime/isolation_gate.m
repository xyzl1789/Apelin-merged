// 只运行生产门禁判断，系统调用全部为编译期替身；不得把本结果写成真实 OS 沙箱已生效。
#import "isolation_dependencies.h"
#undef APPluginApplyIsolation
#undef APProcessSnapshotHasTrustedExecutable
#undef dlopen
#undef dlsym
#undef open
#undef close
#undef getrlimit
#undef setrlimit
#include <errno.h>
#include <stdarg.h>

static unsigned checks, initialized, released, policyChecks, opens, limits;
static BOOL trusted = YES, libraryMissing, beforeUnreadable, ignored, wrongDenial, getFailed, setFailed, limitIgnored, initFailed;
static const char *missingSymbol, *allowedOperation;
static int checkError;
static struct rlimit values[RLIM_NLIMITS];
static NSString *expectedPath;
static void Require(BOOL value, NSString *message) {
    checks++;
    if (!value) { fprintf(stderr, "插件隔离门禁回归失败：%s\n", message.UTF8String); exit(1); }
}
static void Reset(void) {
    initialized = released = policyChecks = opens = limits = 0;
    trusted = YES; libraryMissing = beforeUnreadable = ignored = wrongDenial = getFailed = setFailed = limitIgnored = initFailed = NO;
    missingSymbol = allowedOperation = NULL; checkError = 0;
    for (int i = 0; i < RLIM_NLIMITS; ++i) values[i] = (struct rlimit){RLIM_INFINITY, RLIM_INFINITY};
}
bool APPluginGateTrusted(const APProcessSnapshot *p) { return trusted && p && p->pid == getpid(); }
void *APPluginGateLibrary(const char *path, int mode) {
    Require(!strcmp(path, "/usr/lib/libsandbox.1.dylib") && mode == (RTLD_NOW | RTLD_LOCAL), @"只解析固定系统沙箱库");
    return libraryMissing ? NULL : (void *)(uintptr_t)0x1234;
}
static int Initialize(const char *profile, uint64_t flags, char **error) {
    initialized++;
    Require(flags == 0 && strstr(profile, "(deny default)") && strstr(profile, "(allow file-read-metadata)") &&
            !strstr(profile, "(allow default)") && !strstr(profile, "(allow network"), @"使用默认拒绝而不是放行配置");
    if (initFailed) { *error = strdup("合成申请失败"); return -1; }
    *error = NULL; return 0;
}
static void ReleaseError(char *error) { Require(error != NULL, @"申请失败的错误缓冲确实释放"); free(error); released++; }
static int Check(pid_t pid, const char *operation, int filter, ...) {
    policyChecks++;
    Require(pid == getpid() && (filter == 0x10000 || filter == 0x10001), @"权限查询只针对本子角色且不刷系统拒绝日志");
    if (filter == 0x10001) {
        va_list ap; va_start(ap, filter); const char *path = va_arg(ap, const char *); va_end(ap);
        Require(path && !strcmp(path, expectedPath.fileSystemRepresentation), @"路径探针绑定已验证的本次执行文件");
    }
    if (checkError) return -1;
    return allowedOperation && !strcmp(operation, allowedOperation) ? 0 : 1;
}
void *APPluginGateSymbol(void *handle, const char *name) {
    Require(handle == (void *)(uintptr_t)0x1234, @"符号来自已打开的固定系统库");
    if (missingSymbol && !strcmp(name, missingSymbol)) return NULL;
    if (!strcmp(name, "sandbox_init")) return (void *)Initialize;
    if (!strcmp(name, "sandbox_check")) return (void *)Check;
    if (!strcmp(name, "sandbox_free_error")) return (void *)ReleaseError;
    return NULL;
}
int APPluginGateOpen(const char *path, int flags, ...) {
    opens++;
    Require(!strcmp(path, expectedPath.fileSystemRepresentation) && (flags & O_NOFOLLOW), @"实际权限探针不跟随符号链接");
    if (!initialized) { if (beforeUnreadable) { errno = EACCES; return -1; } return 42; }
    if (ignored) return 42;
    errno = wrongDenial ? ENOENT : EACCES; return -1;
}
int APPluginGateClose(int fd) { Require(fd == 42, @"仅关闭本轮探针 FD"); return 0; }
int APPluginGateGetLimit(int resource, struct rlimit *value) {
    Require(resource >= 0 && resource < RLIM_NLIMITS, @"限制种类有界");
    if (getFailed) return -1;
    *value = values[resource]; return 0;
}
int APPluginGateSetLimit(int resource, const struct rlimit *value) {
    Require(resource == RLIMIT_CORE || resource == RLIMIT_FSIZE || resource == RLIMIT_NOFILE || resource == RLIMIT_CPU, @"只收紧本进程明确的资源种类");
    limits++;
    if (setFailed) return -1;
    if (!limitIgnored) values[resource] = *value;
    return 0;
}
int main(void) {
    @autoreleasepool {
        APProcessSnapshot process;
        Require(APProcessSnapshotRead(getpid(), &process), @"真实当前进程快照");
        expectedPath = @(process.executable);
        Reset(); Require(!APPluginFixtureIsolation(&process) && !opens, @"主角色不能申请插件隔离或运行脚本");
        process.arguments.count = 2; process.arguments.offsets[1] = process.arguments.used;
        strcpy(process.arguments.bytes + process.arguments.used, "--plugin-host"); process.arguments.used += 14;
        Reset(); Require(APPluginFixtureIsolation(&process) && initialized == 1 && policyChecks == 7 && limits == 4, @"只有全部限制和实证都通过的替身才可过门禁");
        Reset(); trusted = NO; Require(!APPluginFixtureIsolation(&process) && !opens, @"不可信执行文件失败关闭");
        Reset(); beforeUnreadable = YES; Require(!APPluginFixtureIsolation(&process) && !initialized, @"原本不可读不能伪装成权限已收紧");
        Reset(); libraryMissing = YES; Require(!APPluginFixtureIsolation(&process) && !initialized, @"缺系统库拒绝");
        for (NSString *name in @[@"sandbox_init", @"sandbox_check", @"sandbox_free_error"]) {
            Reset(); missingSymbol = name.UTF8String; Require(!APPluginFixtureIsolation(&process) && !initialized, @"任一沙箱符号缺失均拒绝执行");
        }
        Reset(); getFailed = YES; Require(!APPluginFixtureIsolation(&process) && !initialized, @"限制不可读失败关闭");
        Reset(); setFailed = YES; Require(!APPluginFixtureIsolation(&process) && !initialized, @"限制写入失败关闭");
        Reset(); limitIgnored = YES; Require(!APPluginFixtureIsolation(&process) && !initialized, @"设置返回成功但回读未生效仍拒绝");
        Reset(); initFailed = YES; Require(!APPluginFixtureIsolation(&process) && released == 1, @"申请拒绝且错误缓冲已释放");
        Reset(); ignored = YES; Require(!APPluginFixtureIsolation(&process) && !policyChecks, @"no-sandbox 或补丁忽略申请时不能仅信返回码");
        Reset(); wrongDenial = YES; Require(!APPluginFixtureIsolation(&process) && !policyChecks, @"文件不存在不等于被沙箱拒绝");
        for (NSString *operation in @[@"file-read-data", @"file-write-create", @"process-exec", @"network-outbound", @"network-inbound", @"process-fork", @"mach-lookup"]) {
            Reset(); allowedOperation = operation.UTF8String; Require(!APPluginFixtureIsolation(&process), @"任一明确禁用能力仍被放行均拒绝");
        }
        Reset(); checkError = -1; Require(!APPluginFixtureIsolation(&process), @"查询错误不是权限被拒绝的证据");
        printf("插件隔离门禁：%u 项替身断言通过；没有申请真实沙箱或更改系统限制。\n", checks);
        return 0;
    }
}
