// SPDX-License-Identifier: MIT
#import "APPluginChannel.h"
#include <os/log.h>
#include <sys/resource.h>
#include <unistd.h>

static os_log_t APPluginIsolationLog(void) {
    static os_log_t log;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ log = os_log_create("wiki.qaq.apelin", "PluginHost"); });
    return log;
}

static bool Limit(int resource, rlim_t value) {
    struct rlimit old, next, actual;
    if (getrlimit(resource, &old)) {
        os_log_error(APPluginIsolationLog(), "phase=resource-get resource=%d errno=%d", resource, errno);
        return false;
    }
    if (resource == RLIMIT_CPU) {
        // CPU 软限随每个已认证轮次续期；硬限保留系统继承值，不把八秒变成实例总寿命。
        next.rlim_cur = MIN(old.rlim_max, value); next.rlim_max = old.rlim_max;
    } else { next.rlim_cur = MIN(old.rlim_cur, value); next.rlim_max = MIN(old.rlim_max, value); }
    if (setrlimit(resource, &next)) {
        os_log_error(APPluginIsolationLog(), "phase=resource-set resource=%d errno=%d", resource, errno);
        return false;
    }
    if (getrlimit(resource, &actual)) {
        os_log_error(APPluginIsolationLog(), "phase=resource-readback resource=%d errno=%d", resource, errno);
        return false;
    }
    bool valid = actual.rlim_cur <= value && (resource == RLIMIT_CPU ? actual.rlim_max == old.rlim_max : actual.rlim_max <= value);
    if (!valid) os_log_error(APPluginIsolationLog(), "phase=resource-mismatch resource=%d", resource);
    return valid;
}
bool APPluginApplyResourceLimits(const APProcessSnapshot *own) {
    if (!own || own->pid != getpid() || !APPluginChildRole(own) ||
        !APProcessSnapshotIsMobile(own) || !APProcessSnapshotHasTrustedExecutable(own)) return false;
    // 仅限制插件子角色的进程资源，不声称构成操作系统沙箱。
    return Limit(RLIMIT_CORE, 0) && Limit(RLIMIT_FSIZE, 0) &&
        Limit(RLIMIT_NOFILE, 64) && Limit(RLIMIT_CPU, 8);
}
