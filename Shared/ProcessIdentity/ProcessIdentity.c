#include "ProcessIdentity.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <limits.h>
#include <mach/message.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <unistd.h>

// iPhoneOS SDK 不公开 libproc 的声明；这些函数由 libSystem 导出。
extern int proc_pidinfo(int pid, int flavor, uint64_t argument, void *buffer, int size);
extern int proc_pidpath(int pid, void *buffer, uint32_t size);

// XNU 的 PROC_PIDTBSDINFO（flavor 3）稳定 ABI，仅声明本次读取所需的布局。
// 不从未对齐的 Swift 字节数组猜偏移。结构大小和启动时间位置均编译期核对。
struct APBSDInfo {
    uint32_t flags, status, exitStatus, pid, parentPID;
    uint32_t uid, gid, realUID, realGID, savedUID, savedGID, reserved;
    char command[16], name[32];
    uint32_t files, processGroup, jobControl, terminal, terminalGroup;
    int32_t nice;
    uint64_t startSeconds, startMicroseconds;
};
_Static_assert(sizeof(struct APBSDInfo) == 136, "内核进程结构大小不匹配");
_Static_assert(offsetof(struct APBSDInfo, startSeconds) == 120, "内核启动时间位置不匹配");
_Static_assert(sizeof(audit_token_t) == 8 * sizeof(uint32_t), "审计 token 结构大小不匹配");

static bool Reject(int error) {
    errno = error;
    return false;
}

static void Wipe(void *bytes, size_t length) {
    volatile unsigned char *cursor = bytes;
    while (length--) *cursor++ = 0;
}

bool APProcessArgumentsDecode(const void *bytes, size_t length, APProcessArguments *output) {
    if (!output) return Reject(EINVAL);
    memset(output, 0, sizeof(*output));
    if (!bytes || length < sizeof(int) + 2 || length > AP_PROCESS_ARGUMENT_BYTES) return Reject(EINVAL);
    int count = 0;
    memcpy(&count, bytes, sizeof(count));
    if (count < 1 || count > AP_PROCESS_MAX_ARGUMENTS) return Reject(E2BIG);
    const char *begin = bytes, *end = begin + length;
    const char *cursor = begin + sizeof(count);
    const char *pathEnd = memchr(cursor, 0, (size_t)(end - cursor));
    if (!pathEnd || pathEnd == cursor) return Reject(EPROTO);
    cursor = pathEnd + 1;
    // KERN_PROCARGS2 在执行路径和 argv[0] 之间包含 NUL 补齐。argv[0] 必须非空。
    while (cursor < end && !*cursor) ++cursor;
    if (cursor == end) return Reject(EPROTO);
    // 不把 32 KiB 的参数区放到调用链栈上；发布前只在私有堆缓冲中解码。
    APProcessArguments *parsed = calloc(1, sizeof(*parsed));
    if (!parsed) return false;
    int error = 0;
    for (int index = 0; index < count; ++index) {
        const char *next = memchr(cursor, 0, (size_t)(end - cursor));
        if (!next) { error = EPROTO; break; }
        size_t size = (size_t)(next - cursor) + 1;
        if (size > sizeof(parsed->bytes) - parsed->used) { error = E2BIG; break; }
        parsed->offsets[index] = parsed->used;
        memcpy(parsed->bytes + parsed->used, cursor, size);
        parsed->used += (uint32_t)size;
        ++parsed->count;
        cursor = next + 1;
    }
    if (!error) memcpy(output, parsed, sizeof(*output));
    Wipe(parsed, sizeof(*parsed));
    free(parsed);
    return error ? Reject(error) : true;
}

bool APProcessArgumentsRead(pid_t pid, APProcessArguments *output) {
    if (!output || pid <= 1) return Reject(EINVAL);
    memset(output, 0, sizeof(*output));
    int query[] = {CTL_KERN, KERN_PROCARGS2, pid};
    char *arguments = calloc(1, AP_PROCESS_ARGUMENT_BYTES);
    if (!arguments) return false;
    size_t length = AP_PROCESS_ARGUMENT_BYTES;
    bool decoded = sysctl(query, 3, arguments, &length, NULL, 0) == 0
        && APProcessArgumentsDecode(arguments, length, output);
    int error = errno;
    Wipe(arguments, AP_PROCESS_ARGUMENT_BYTES);
    free(arguments);
    if (!decoded) return Reject(error ? error : EPROTO);
    return true;
}

bool APProcessIsPluginHost(pid_t pid, const char *executable) {
    if (pid <= 1 || !executable || !executable[0]) return Reject(EINVAL);
    APProcessArguments *arguments = calloc(1, sizeof(*arguments));
    if (!arguments) return false;
    bool ok = APProcessArgumentsRead(pid, arguments)
        && APProcessArgumentsIsPluginHost(arguments, executable);
    int error = errno;
    Wipe(arguments, sizeof(*arguments));
    free(arguments);
    errno = error;
    return ok;
}

bool APProcessIsRunningPluginHost(pid_t pid, const char *executable) {
    if (pid <= 1 || !executable || !executable[0]) return Reject(EINVAL);
    APProcessSnapshot *snapshot = calloc(1, sizeof(*snapshot));
    if (!snapshot) return false;
    bool ok = APProcessSnapshotRead(pid, snapshot)
        && APProcessSnapshotIsMobile(snapshot)
        && APProcessSnapshotHasTrustedExecutable(snapshot)
        && snapshot->arguments.count == 2
        && APProcessArgument(snapshot, 1) != NULL
        && strcmp(APProcessArgument(snapshot, 1), "--plugin-host") == 0;
    if (ok) {
        char expected[AP_PROCESS_PATH_BYTES] = {0};
        struct stat metadata;
        ok = realpath(executable, expected) && strcmp(expected, snapshot->executable) == 0
            && stat(expected, &metadata) == 0 && S_ISREG(metadata.st_mode)
            && snapshot->executableDevice == (uint64_t)metadata.st_dev
            && snapshot->executableInode == (uint64_t)metadata.st_ino;
    }
    int error = errno;
    Wipe(snapshot, sizeof(*snapshot));
    free(snapshot);
    errno = error;
    return ok;
}

bool APProcessArgumentsIsPluginHost(const APProcessArguments *arguments, const char *executable) {
    if (!arguments || !executable || !executable[0] || arguments->count != 2
        || arguments->used > AP_PROCESS_ARGUMENT_BYTES) return false;
    uint32_t first = arguments->offsets[0], second = arguments->offsets[1];
    if (first >= arguments->used || second >= arguments->used) return false;
    const char *arg0 = arguments->bytes + first;
    const char *arg1 = arguments->bytes + second;
    if (!memchr(arg0, 0, arguments->used - first) || !memchr(arg1, 0, arguments->used - second)
        || strcmp(arg1, "--plugin-host") != 0) return false;
    char actual[AP_PROCESS_PATH_BYTES] = {0}, expected[AP_PROCESS_PATH_BYTES] = {0};
    if (!realpath(arg0, actual) || !realpath(executable, expected)) return false;
    return strcmp(actual, expected) == 0;
}

const char *APProcessArgument(const APProcessSnapshot *snapshot, uint32_t index) {
    if (!snapshot || index >= snapshot->arguments.count || index >= AP_PROCESS_MAX_ARGUMENTS) return NULL;
    uint32_t offset = snapshot->arguments.offsets[index];
    if (snapshot->arguments.used > AP_PROCESS_ARGUMENT_BYTES || offset >= snapshot->arguments.used) return NULL;
    const char *argument = snapshot->arguments.bytes + offset;
    return memchr(argument, 0, snapshot->arguments.used - offset) ? argument : NULL;
}

const char *APProcessExecutable(const APProcessSnapshot *snapshot) {
    return snapshot && memchr(snapshot->executable, 0, sizeof(snapshot->executable)) ? snapshot->executable : NULL;
}

bool APProcessSnapshotGetFields(const APProcessSnapshot *snapshot, APProcessSnapshotFields *output) {
    if (!output) return Reject(EINVAL);
    memset(output, 0, sizeof(*output));
    if (!snapshot || snapshot->pid <= 1 || !snapshot->startedAtSeconds || snapshot->startedAtMicroseconds >= 1000000
        || snapshot->arguments.count < 1 || snapshot->arguments.count > AP_PROCESS_MAX_ARGUMENTS) return Reject(EINVAL);
    output->pid = snapshot->pid;
    output->argumentCount = snapshot->arguments.count;
    output->startedAtSeconds = snapshot->startedAtSeconds;
    output->startedAtMicroseconds = snapshot->startedAtMicroseconds;
    return true;
}

static bool ReadBSD(pid_t pid, struct APBSDInfo *output) {
    memset(output, 0, sizeof(*output));
    if (proc_pidinfo(pid, 3, 0, output, sizeof(*output)) != sizeof(*output)) return false;
    return output->pid == (uint32_t)pid && output->startSeconds > 0 && output->startMicroseconds < 1000000;
}

static bool SameBSD(const struct APBSDInfo *a, const struct APBSDInfo *b) {
    return a->pid == b->pid && a->startSeconds == b->startSeconds && a->startMicroseconds == b->startMicroseconds
        && a->uid == b->uid && a->gid == b->gid && a->realUID == b->realUID && a->realGID == b->realGID
        && a->savedUID == b->savedUID && a->savedGID == b->savedGID;
}

static bool ReadPath(pid_t pid, char output[AP_PROCESS_PATH_BYTES], struct stat *metadata) {
    char path[AP_PROCESS_PATH_BYTES] = {0};
    int size = proc_pidpath(pid, path, sizeof(path));
    if (size <= 0 || !memchr(path, 0, sizeof(path)) || path[0] != '/') return false;
    // realpath 先于所有路径和权限判断；不保存运行期路径到磁盘。
    if (!realpath(path, output) || stat(output, metadata) != 0 || !S_ISREG(metadata->st_mode)) return false;
    return true;
}

// 调用方持有私有的已清零堆存储；任意失败都不会向外发布半份身份。
static bool ReadSnapshot(pid_t pid, APProcessSnapshot *parsed) {
    struct APBSDInfo before, after;
    struct stat executable, finalExecutable;
    char finalPath[AP_PROCESS_PATH_BYTES] = {0};
    if (!ReadBSD(pid, &before) || !ReadPath(pid, parsed->executable, &executable)) return false;

    int query[] = {CTL_KERN, KERN_PROCARGS2, pid};
    char *arguments = calloc(1, AP_PROCESS_ARGUMENT_BYTES);
    if (!arguments) return false;
    size_t length = AP_PROCESS_ARGUMENT_BYTES;
    bool decoded = sysctl(query, 3, arguments, &length, NULL, 0) == 0
        && APProcessArgumentsDecode(arguments, length, &parsed->arguments);
    // 参数缓冲可能临时包含环境变量；用完立即清除，不写日志、不传给上层。
    Wipe(arguments, AP_PROCESS_ARGUMENT_BYTES);
    int error = errno;
    free(arguments);
    errno = error;
    if (!decoded) return false;
    if (!ReadBSD(pid, &after) || !SameBSD(&before, &after)
        || !ReadPath(pid, finalPath, &finalExecutable)
        || strcmp(parsed->executable, finalPath) != 0 || executable.st_dev != finalExecutable.st_dev
        || executable.st_ino != finalExecutable.st_ino || executable.st_uid != finalExecutable.st_uid
        || executable.st_mode != finalExecutable.st_mode) return Reject(ESTALE);
    // argv[0] 不是内核路径证据。空 argv[0] 还可能与 KERN_PROCARGS2 的 NUL 补齐混淆，
    // 导致角色旗标被误当 argv[0] 丢掉；必须独立规范化并与内核路径完全匹配。
    const char *argumentZero = APProcessArgument(parsed, 0);
    char argumentPath[AP_PROCESS_PATH_BYTES] = {0};
    if (!argumentZero || argumentZero[0] != '/' || !realpath(argumentZero, argumentPath)
        || strcmp(argumentPath, parsed->executable) != 0) return Reject(EPROTO);

    parsed->pid = pid;
    parsed->effectiveUID = before.uid; parsed->effectiveGID = before.gid;
    parsed->realUID = before.realUID; parsed->realGID = before.realGID;
    parsed->savedUID = before.savedUID; parsed->savedGID = before.savedGID;
    parsed->startedAtSeconds = before.startSeconds;
    parsed->startedAtMicroseconds = (uint32_t)before.startMicroseconds;
    parsed->executableDevice = (uint64_t)executable.st_dev;
    parsed->executableInode = executable.st_ino;
    parsed->executableOwner = executable.st_uid;
    parsed->executableMode = executable.st_mode;
    return true;
}

bool APProcessSnapshotRead(pid_t pid, APProcessSnapshot *output) {
    if (!output) return Reject(EINVAL);
    memset(output, 0, sizeof(*output));
    if (pid <= 1) return Reject(EINVAL);
    APProcessSnapshot *parsed = calloc(1, sizeof(*parsed));
    if (!parsed) return false;
    bool success = ReadSnapshot(pid, parsed);
    if (success) memcpy(output, parsed, sizeof(*output));
    int error = errno;
    Wipe(parsed, sizeof(*parsed));
    free(parsed);
    errno = error;
    return success;
}

bool APProcessSnapshotEqual(const APProcessSnapshot *a, const APProcessSnapshot *b) {
    if (!a || !b || a->pid <= 1 || b->pid <= 1 || !a->startedAtSeconds || !b->startedAtSeconds) return false;
    if (a->pid != b->pid || a->startedAtSeconds != b->startedAtSeconds || a->startedAtMicroseconds != b->startedAtMicroseconds
        || a->effectiveUID != b->effectiveUID || a->effectiveGID != b->effectiveGID || a->realUID != b->realUID
        || a->realGID != b->realGID || a->savedUID != b->savedUID || a->savedGID != b->savedGID
        || a->executableDevice != b->executableDevice || a->executableInode != b->executableInode
        || a->executableOwner != b->executableOwner || a->executableMode != b->executableMode
        || a->arguments.count != b->arguments.count || a->arguments.count < 1 || a->arguments.count > AP_PROCESS_MAX_ARGUMENTS) return false;
    const char *ap = APProcessExecutable(a), *bp = APProcessExecutable(b);
    if (!ap || !bp || !*ap || strcmp(ap, bp) != 0) return false;
    for (uint32_t index = 0; index < a->arguments.count; ++index) {
        const char *av = APProcessArgument(a, index), *bv = APProcessArgument(b, index);
        if (!av || !bv || strcmp(av, bv) != 0) return false;
    }
    return true;
}

bool APProcessSnapshotIsMobile(const APProcessSnapshot *snapshot) {
    return snapshot && snapshot->effectiveUID == 501 && snapshot->realUID == 501 && snapshot->savedUID == 501
        && snapshot->effectiveGID == 501 && snapshot->realGID == 501 && snapshot->savedGID == 501;
}

bool APProcessSnapshotIsRoot(const APProcessSnapshot *snapshot) {
    return snapshot && snapshot->effectiveUID == 0 && snapshot->realUID == 0 && snapshot->savedUID == 0
        && snapshot->effectiveGID == 0 && snapshot->realGID == 0 && snapshot->savedGID == 0;
}

bool APProcessSnapshotHasTrustedExecutable(const APProcessSnapshot *snapshot) {
    return snapshot && snapshot->executableOwner == 0 && S_ISREG(snapshot->executableMode)
        && (snapshot->executableMode & S_IXUSR) && !(snapshot->executableMode & (S_IWGRP | S_IWOTH));
}

bool APProcessSnapshotHasExited(const APProcessSnapshot *snapshot) {
    if (!snapshot || snapshot->pid <= 1 || !snapshot->startedAtSeconds || snapshot->startedAtMicroseconds >= 1000000) return false;
    struct APBSDInfo current;
    errno = 0;
    if (!ReadBSD(snapshot->pid, &current)) return errno == ESRCH;
    return current.startSeconds != snapshot->startedAtSeconds || current.startMicroseconds != snapshot->startedAtMicroseconds;
}

static bool ReadPeerToken(int socketFD, audit_token_t *token) {
    if (!token) return Reject(EINVAL);
    memset(token, 0, sizeof(*token));
    struct sockaddr_storage local = {0}, peer = {0};
    socklen_t size = sizeof(local);
    int type = 0;
    if (getsockname(socketFD, (struct sockaddr *)&local, &size) != 0 || local.ss_family != AF_UNIX) return Reject(EACCES);
    size = sizeof(peer);
    if (getpeername(socketFD, (struct sockaddr *)&peer, &size) != 0 || peer.ss_family != AF_UNIX) return Reject(EACCES);
    size = sizeof(type);
    if (getsockopt(socketFD, SOL_SOCKET, SO_TYPE, &type, &size) != 0 || size != sizeof(type) || type != SOCK_STREAM) return Reject(EACCES);

    size = sizeof(*token);
    if (getsockopt(socketFD, SOL_LOCAL, LOCAL_PEERTOKEN, token, &size) != 0 || size != sizeof(*token)) return false;
    pid_t pid = 0;
    size = sizeof(pid);
    if (getsockopt(socketFD, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) != 0 || size != sizeof(pid)
        || pid <= 1 || (uint32_t)pid != token->val[5]) return Reject(EACCES);
    return true;
}

bool APProcessPeerRead(int socketFD, APProcessSnapshot *output) {
    if (!output) return Reject(EINVAL);
    memset(output, 0, sizeof(*output));
    audit_token_t token = {0};
    return ReadPeerToken(socketFD, &token) && APProcessSnapshotReadForAuditToken(&token, sizeof(token), output);
}

static bool ReadSnapshotForAuditToken(const void *tokenBytes, size_t length, APProcessSnapshot *parsed) {
    if (!tokenBytes || length != sizeof(audit_token_t)) return Reject(EINVAL);
    audit_token_t token;
    memcpy(&token, tokenBytes, sizeof(token));
    pid_t pid = (pid_t)token.val[5];
    if (pid <= 1) return Reject(EINVAL);
    // 该 SPI 由 SDK 的 libSystem 导出。按 token 查询时，内核校验 PID 与 pidversion，
    // 不能让已退出的对端借一个被重用的 PID 获得新进程的角色。缺失时绝不降级。
    typedef int (*PathForToken)(audit_token_t *, void *, uint32_t);
    PathForToken pathForToken = (PathForToken)dlsym(RTLD_DEFAULT, "proc_pidpath_audittoken");
    if (!pathForToken) return Reject(ENOTSUP);
    char path[AP_PROCESS_PATH_BYTES] = {0}, finalPath[AP_PROCESS_PATH_BYTES] = {0};
    char canonical[AP_PROCESS_PATH_BYTES] = {0};
    if (pathForToken(&token, path, sizeof(path)) <= 0 || !memchr(path, 0, sizeof(path))
        || !realpath(path, canonical) || !APProcessSnapshotRead(pid, parsed)
        || strcmp(canonical, parsed->executable) != 0) return Reject(ESTALE);
    if (token.val[1] != parsed->effectiveUID || token.val[2] != parsed->effectiveGID
        || token.val[3] != parsed->realUID || token.val[4] != parsed->realGID) return Reject(EACCES);
    if (pathForToken(&token, finalPath, sizeof(finalPath)) <= 0 || !memchr(finalPath, 0, sizeof(finalPath))
        || strcmp(path, finalPath) != 0) return Reject(ESTALE);
    return true;
}

bool APProcessSnapshotReadForAuditToken(const void *tokenBytes, size_t length, APProcessSnapshot *output) {
    if (!output) return Reject(EINVAL);
    memset(output, 0, sizeof(*output));
    APProcessSnapshot *parsed = calloc(1, sizeof(*parsed));
    if (!parsed) return false;
    bool success = ReadSnapshotForAuditToken(tokenBytes, length, parsed);
    if (success) memcpy(output, parsed, sizeof(*output));
    int error = errno;
    Wipe(parsed, sizeof(*parsed));
    free(parsed);
    errno = error;
    return success;
}

bool APProcessPeerMatches(int socketFD, const APProcessSnapshot *expected) {
    if (!expected) return Reject(EINVAL);
    APProcessSnapshot *peer = calloc(1, sizeof(*peer));
    if (!peer) return false;
    bool matches = APProcessPeerRead(socketFD, peer) && APProcessSnapshotEqual(peer, expected);
    int error = errno;
    Wipe(peer, sizeof(*peer));
    free(peer);
    errno = error;
    return matches;
}

bool APDaemonProcessIsSessionHost(const char *expectedExecutable) {
    if (!expectedExecutable || !expectedExecutable[0]) return Reject(EINVAL);
    APProcessSnapshot *own = calloc(1, sizeof(*own));
    if (!own) return false;
    char canonical[AP_PROCESS_PATH_BYTES] = {0};
    bool ok = realpath(expectedExecutable, canonical) && APProcessSnapshotRead(getpid(), own)
        && APProcessSnapshotIsRoot(own) && APProcessSnapshotHasTrustedExecutable(own)
        && !strcmp(canonical, own->executable) && own->arguments.count == 2
        && !strcmp(APProcessArgument(own, 1), "--session");
    Wipe(own, sizeof(*own)); free(own);
    return ok ? true : Reject(EACCES);
}

static bool ProtectedDirectory(const char *path, struct stat *metadata) {
    char canonical[AP_PROCESS_PATH_BYTES] = {0};
    if (!realpath(path, canonical) || strcmp(path, canonical)) return Reject(EACCES);
    int fd = open(canonical, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    if (fd < 0) return false;
    struct stat named;
    bool ok = fstat(fd, metadata) == 0 && lstat(canonical, &named) == 0
        && S_ISDIR(metadata->st_mode) && metadata->st_uid == 0 && (metadata->st_mode & S_IXUSR)
        && !(metadata->st_mode & (S_IWGRP | S_IWOTH))
        && named.st_dev == metadata->st_dev && named.st_ino == metadata->st_ino
        && named.st_mode == metadata->st_mode && named.st_uid == metadata->st_uid;
    close(fd);
    return ok ? true : Reject(EACCES);
}

static bool DaemonFiles(const char *root, APDaemonPeerSnapshot *output) {
    if (!root || root[0] != '/' || !realpath(root, output->installRoot)) return Reject(EINVAL);
    const char *prefix = !strcmp(output->installRoot, "/") ? "" : output->installRoot;
    const char *suffixes[] = {"", "/usr", "/usr/libexec"};
    for (unsigned index = 0; index < 3; ++index) {
        char path[AP_PROCESS_PATH_BYTES];
        int size = snprintf(path, sizeof(path), "%s%s", index ? prefix : output->installRoot, suffixes[index]);
        struct stat metadata;
        if (size < 0 || (size_t)size >= sizeof(path) || !ProtectedDirectory(path, &metadata)) return false;
        output->directoryDevices[index] = (uint64_t)metadata.st_dev;
        output->directoryInodes[index] = metadata.st_ino;
        output->directoryModes[index] = metadata.st_mode;
    }
    char path[AP_PROCESS_PATH_BYTES];
    int size = snprintf(path, sizeof(path), "%s/usr/libexec/apelind", prefix);
    if (size < 0 || (size_t)size >= sizeof(path) || !realpath(path, output->executable)
        || strcmp(path, output->executable)) return Reject(EACCES);
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return false;
    struct stat held, named;
    bool ok = fstat(fd, &held) == 0 && lstat(path, &named) == 0 && S_ISREG(held.st_mode)
        && held.st_uid == 0 && (held.st_mode & S_IXUSR) && !(held.st_mode & (S_IWGRP | S_IWOTH))
        && held.st_dev == named.st_dev && held.st_ino == named.st_ino
        && held.st_mode == named.st_mode && held.st_uid == named.st_uid && held.st_nlink > 0;
    close(fd);
    if (!ok) return Reject(EACCES);
    output->executableDevice = (uint64_t)held.st_dev;
    output->executableInode = held.st_ino;
    output->executableMode = held.st_mode;
    return true;
}

bool APDaemonPeerEqual(const APDaemonPeerSnapshot *a, const APDaemonPeerSnapshot *b) {
    if (!a || !b || a->auditToken[5] <= 1 || !a->auditToken[7] || b->auditToken[5] <= 1
        || !memchr(a->installRoot, 0, sizeof(a->installRoot)) || !a->installRoot[0]
        || !memchr(b->installRoot, 0, sizeof(b->installRoot))
        || !memchr(a->executable, 0, sizeof(a->executable)) || !a->executable[0]
        || !memchr(b->executable, 0, sizeof(b->executable))) return false;
    return !memcmp(a->auditToken, b->auditToken, sizeof(a->auditToken))
        && !strcmp(a->installRoot, b->installRoot) && !strcmp(a->executable, b->executable)
        && a->executableDevice == b->executableDevice && a->executableInode == b->executableInode
        && a->executableMode == b->executableMode
        && !memcmp(a->directoryDevices, b->directoryDevices, sizeof(a->directoryDevices))
        && !memcmp(a->directoryInodes, b->directoryInodes, sizeof(a->directoryInodes))
        && !memcmp(a->directoryModes, b->directoryModes, sizeof(a->directoryModes));
}

bool APDaemonPeerRead(int socketFD, const char *installRoot, APDaemonPeerSnapshot *output) {
    if (!output) return Reject(EINVAL);
    memset(output, 0, sizeof(*output));
    APDaemonPeerSnapshot *before = calloc(1, sizeof(*before)), *after = calloc(1, sizeof(*after));
    if (!before || !after) { free(before); free(after); return false; }
    audit_token_t token = {0}, finalToken = {0};
    typedef int (*PathForToken)(audit_token_t *, void *, uint32_t);
    PathForToken pathForToken = (PathForToken)dlsym(RTLD_DEFAULT, "proc_pidpath_audittoken");
    char path[AP_PROCESS_PATH_BYTES] = {0}, canonical[AP_PROCESS_PATH_BYTES] = {0};
    bool ok = pathForToken && ReadPeerToken(socketFD, &token)
        && token.val[1] == 0 && token.val[2] == 0 && token.val[3] == 0 && token.val[4] == 0 && token.val[7]
        && DaemonFiles(installRoot, before) && pathForToken(&token, path, sizeof(path)) > 0
        && memchr(path, 0, sizeof(path)) && realpath(path, canonical) && !strcmp(canonical, before->executable)
        && DaemonFiles(installRoot, after) && ReadPeerToken(socketFD, &finalToken)
        && !memcmp(&token, &finalToken, sizeof(token));
    if (ok) {
        memcpy(before->auditToken, &token, sizeof(token));
        memcpy(after->auditToken, &finalToken, sizeof(finalToken));
        memset(path, 0, sizeof(path));
        memset(canonical, 0, sizeof(canonical));
        ok = APDaemonPeerEqual(before, after) && pathForToken(&finalToken, path, sizeof(path)) > 0
            && memchr(path, 0, sizeof(path)) && realpath(path, canonical) && !strcmp(canonical, before->executable);
    }
    if (ok) memcpy(output, before, sizeof(*output));
    Wipe(before, sizeof(*before)); Wipe(after, sizeof(*after)); free(before); free(after);
    return ok ? true : Reject(EACCES);
}

bool APDaemonPeerMatches(int socketFD, const APDaemonPeerSnapshot *expected) {
    if (!expected || !memchr(expected->installRoot, 0, sizeof(expected->installRoot))) return Reject(EINVAL);
    APDaemonPeerSnapshot *current = calloc(1, sizeof(*current));
    if (!current) return false;
    bool ok = APDaemonPeerRead(socketFD, expected->installRoot, current) && APDaemonPeerEqual(expected, current);
    Wipe(current, sizeof(*current)); free(current);
    return ok ? true : Reject(ESTALE);
}

bool APDaemonPeerHasExited(const APDaemonPeerSnapshot *snapshot) {
    if (!snapshot || snapshot->auditToken[5] <= 1 || !snapshot->auditToken[7]) return false;
    typedef int (*PathForToken)(audit_token_t *, void *, uint32_t);
    PathForToken function = (PathForToken)dlsym(RTLD_DEFAULT, "proc_pidpath_audittoken");
    if (!function) return false;
    audit_token_t token; memcpy(&token, snapshot->auditToken, sizeof(token));
    char path[AP_PROCESS_PATH_BYTES] = {0};
    errno = 0;
    return function(&token, path, sizeof(path)) <= 0 && errno == ESRCH;
}
