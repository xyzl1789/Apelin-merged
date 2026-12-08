// SPDX-License-Identifier: MIT
#import "APPluginChannel.h"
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
bool APPluginApplyResourceLimits(const APProcessSnapshot *own) {
    if (!own || own->pid != getpid() || !APPluginChildRole(own) ||
        !APProcessSnapshotIsMobile(own) || !APProcessSnapshotHasTrustedExecutable(own)) return false;
    // 仅限制插件子角色的进程资源，不声称构成操作系统沙箱。
    return Limit(RLIMIT_CORE, 0) && Limit(RLIMIT_FSIZE, 0) &&
        Limit(RLIMIT_NOFILE, 64) && Limit(RLIMIT_CPU, 8);
}
