// SPDX-License-Identifier: MIT
#import "APPluginChannel.h"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/resource.h>
#include <unistd.h>

static bool Limit(int resource, rlim_t value) {
    struct rlimit old, next, actual;
    if (getrlimit(resource, &old)) return false;
    if (resource == RLIMIT_CPU) {
        // CPU 软限随每个已认证轮次续期；硬限保留系统继承值，不把八秒变成实例总寿命。
        next.rlim_cur = MIN(old.rlim_max, value); next.rlim_max = old.rlim_max;
    } else { next.rlim_cur = MIN(old.rlim_cur, value); next.rlim_max = MIN(old.rlim_max, value); }
    if (setrlimit(resource, &next) || getrlimit(resource, &actual)) return false;
    return actual.rlim_cur <= value && (resource == RLIMIT_CPU ? actual.rlim_max == old.rlim_max : actual.rlim_max <= value);
}
bool APPluginApplyIsolation(const APProcessSnapshot *own) {
    if (!own || own->pid != getpid() || !APPluginChildRole(own) || !APProcessSnapshotIsMobile(own) ||
        !APProcessSnapshotHasTrustedExecutable(own)) return false;
    // 先证明此探针路径本来可读；不能把不存在或原本不可读误当作新沙箱已生效。
    int fd = open(own->executable, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return false;
    close(fd);
    void *library = dlopen("/usr/lib/libsandbox.1.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!library) return false;
    int (*initialize)(const char *, uint64_t, char **) = dlsym(library, "sandbox_init");
    int (*check)(pid_t, const char *, int, ...) = dlsym(library, "sandbox_check");
    void (*releaseError)(char *) = dlsym(library, "sandbox_free_error");
    if (!initialize || !check || !releaseError || !Limit(RLIMIT_CORE, 0) || !Limit(RLIMIT_FSIZE, 0) ||
        !Limit(RLIMIT_NOFILE, 64) || !Limit(RLIMIT_CPU, 8)) return false;
    // 不允许应用／bootstrap 数据、网络、exec/fork、Mach 服务或写磁盘。
    // 已认证的本地 socket 在收紧前连接；只允许继续使用这个现有 FD。
    const char *profile =
        "(version 1)(deny default)"
        "(allow file-read* (subpath \"/System/Library\") (subpath \"/usr/lib\") (literal \"/dev/urandom\"))"
        "(allow file-read-metadata)(allow sysctl-read)(allow process-info*)(allow signal (target self))";
    char *failure = NULL;
    int result = initialize(profile, 0, &failure);
    if (failure) releaseError(failure);
    if (result) return false;
    enum { FilterNone = 0, FilterPath = 1, NoReport = 0x10000 };
    // no-sandbox entitlement 或越狱补丁可能令申请被忽略。必须实际观察到权限收紧。
    errno = 0;
    fd = open(own->executable, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd >= 0) { close(fd); return false; }
    if (errno != EACCES && errno != EPERM) return false;
    if (check(getpid(), "file-read-data", FilterPath | NoReport, own->executable) != 1 ||
        check(getpid(), "file-write-create", FilterPath | NoReport, own->executable) != 1 ||
        check(getpid(), "process-exec", FilterPath | NoReport, own->executable) != 1) return false;
    const char *operations[] = {"network-outbound", "network-inbound", "process-fork", "mach-lookup"};
    for (size_t i = 0; i < sizeof(operations) / sizeof(operations[0]); ++i) {
        if (check(getpid(), operations[i], FilterNone | NoReport) != 1) return false;
    }
    return true;
}
