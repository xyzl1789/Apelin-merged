#import "PetHUDProcessExecutor.h"
#import "../PetHUD/LPSettings.h"
#include "../../Shared/ProcessIdentity/ProcessIdentity.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

pid_t LPPetStartChild(BOOL interactive, NSString *instance, NSString *mobileHome) {
    if (![[NSUUID alloc] initWithUUIDString:instance] || [mobileHome containsString:@"\0"] || !mobileHome.isAbsolutePath) {
        errno = EINVAL; return -1;
    }
    if (!LPLoadEnabled()) { errno = ECANCELED; return -1; }
    APProcessSnapshot own;
    if (!APProcessSnapshotRead(getpid(), &own) || !APProcessSnapshotIsMobile(&own) ||
        !APProcessSnapshotHasTrustedExecutable(&own)) { errno = EACCES; return -1; }
    // 第二道角色门禁：同一 Mach-O 中的 HUD 或插件宿主不得再次拉起子角色。
    for (uint32_t index = 1; index < own.arguments.count; ++index) {
        const char *argument = APProcessArgument(&own, index);
        if (!argument || !strncmp(argument, "--pet-", 6) || !strncmp(argument, "--plugin-host", 13)) {
            errno = EACCES; return -1;
        }
    }
    char executable[AP_PROCESS_PATH_BYTES];
    NSString *bundlePath = NSBundle.mainBundle.executablePath;
    if (!bundlePath || !realpath(bundlePath.fileSystemRepresentation, executable) || strcmp(executable, own.executable)) {
        errno = EACCES; return -1;
    }
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    int error = posix_spawn_file_actions_init(&actions);
    if (error) { errno = error; return -1; }
    error = posix_spawnattr_init(&attributes);
    if (error) { posix_spawn_file_actions_destroy(&actions); errno = error; return -1; }
    for (int fd = 0; fd <= 2 && !error; ++fd) {
        error = posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd ? O_WRONLY : O_RDONLY, 0);
    }
    sigset_t every, none;
    sigfillset(&every); sigemptyset(&none);
    if (!error) error = posix_spawnattr_setsigdefault(&attributes, &every);
    if (!error) error = posix_spawnattr_setsigmask(&attributes, &none);
    short spawnFlags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK;
#ifdef POSIX_SPAWN_SETSID
    // Luros 的 HUD 是独立 session；不能和前台主 App 共用 process group。
    spawnFlags |= POSIX_SPAWN_SETSID;
#else
    // 旧 SDK 没有 SETSID 时，至少隔离 process group，保持可定向回收语义。
    spawnFlags |= POSIX_SPAWN_SETPGROUP;
#endif
    if (!error) error = posix_spawnattr_setflags(&attributes, spawnFlags);
#ifndef POSIX_SPAWN_SETSID
    if (!error) error = posix_spawnattr_setpgroup(&attributes, 0);
#endif
    char *arguments[] = {executable, interactive ? "--pet-hud-touch" : "--pet-hud",
                         "--pet-instance", (char *)instance.UTF8String, NULL};
    NSString *home = [@"HOME=" stringByAppendingString:mobileHome];
    // 不继承任意插入库、凭据或命令环境。HUD 的数据路径仍按自身可执行文件推导。
    char *environment[] = {(char *)home.UTF8String, "PATH=/usr/bin:/bin", "TMPDIR=/private/var/tmp", NULL};
    pid_t pid = -1;
    if (!error) error = posix_spawn(&pid, executable, &actions, &attributes, arguments, environment);
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    if (error) { errno = error; return -1; }
    return pid;
}
int LPPetReapChild(pid_t pid) {
    if (pid <= 1) { errno = EINVAL; return -1; }
    int status = 0;
    pid_t result;
    do { result = waitpid(pid, &status, WNOHANG); } while (result < 0 && errno == EINTR);
    return result == pid ? 1 : (result == 0 ? 0 : -1);
}
