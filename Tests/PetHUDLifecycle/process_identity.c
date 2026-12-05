#include "ProcessIdentity.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach/message.h>
#include <poll.h>
#include <pthread.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;
static unsigned assertions;

static void Require(bool condition, const char *message) {
    ++assertions;
    if (!condition) {
        fprintf(stderr, "桌宠进程基础层失败：%s（errno=%d）\n", message, errno);
        exit(1);
    }
}

static void Append(char *bytes, size_t *length, const char *value) {
    size_t size = strlen(value) + 1;
    memcpy(bytes + *length, value, size);
    *length += size;
}

static void TestArguments(void) {
    char bytes[256] = {0};
    int count = 4;
    memcpy(bytes, &count, sizeof(count));
    size_t length = sizeof(count);
    Append(bytes, &length, "/kernel/executable");
    bytes[length++] = 0;
    bytes[length++] = 0;
    Append(bytes, &length, "argv0");
    Append(bytes, &length, "--pet-hud-touch");
    Append(bytes, &length, "");
    Append(bytes, &length, "");
    size_t argumentEnd = length;
    Append(bytes, &length, "PRIVATE_ENV=不得保留环境变量");
    APProcessSnapshot value = {0};
    Require(APProcessArgumentsDecode(bytes, length, &value.arguments), "读取 argc 指定的全部参数");
    Require(value.arguments.count == 4, "不能把环境变量当 argv");
    Require(!strcmp(APProcessArgument(&value, 0), "argv0"), "内核执行路径不是 argv0");
    Require(!strcmp(APProcessArgument(&value, 1), "--pet-hud-touch"), "参数不能被空格拆开");
    Require(!strcmp(APProcessArgument(&value, 2), "") && !strcmp(APProcessArgument(&value, 3), ""), "保留末尾与中间的空参数");
    Require(APProcessArgument(&value, 4) == NULL, "拒绝越界参数");
    Require(memmem(value.arguments.bytes, value.arguments.used, "PRIVATE_ENV", 11) == NULL, "不保存环境变量");
    Require(!APProcessArgumentsDecode(bytes, argumentEnd - 1, &value.arguments), "缺少参数末尾 NUL 必须拒绝");
    Require(value.arguments.count == 0 && value.arguments.used == 0, "失败不能残留上次参数");
    Require(!APProcessArgumentsDecode(NULL, length, &value.arguments), "空缓冲拒绝");
    Require(!APProcessArgumentsDecode(bytes, sizeof(int), &value.arguments), "截断 argc 后数据拒绝");
    Require(!APProcessArgumentsDecode(bytes, AP_PROCESS_ARGUMENT_BYTES + 1, &value.arguments), "过大输入先拒绝再访问");
    for (int invalid = -1; invalid <= 0; ++invalid) {
        memcpy(bytes, &invalid, sizeof(invalid));
        Require(!APProcessArgumentsDecode(bytes, length, &value.arguments), "非法 argc 拒绝");
    }
    count = AP_PROCESS_MAX_ARGUMENTS + 1;
    memcpy(bytes, &count, sizeof(count));
    Require(!APProcessArgumentsDecode(bytes, length, &value.arguments), "参数过多拒绝");
    count = 1;
    memcpy(bytes, &count, sizeof(count));
    bytes[sizeof(count)] = 0;
    Require(!APProcessArgumentsDecode(bytes, length, &value.arguments), "空内核执行路径拒绝");
    memset(bytes + sizeof(count), 'a', sizeof(bytes) - sizeof(count));
    Require(!APProcessArgumentsDecode(bytes, sizeof(bytes), &value.arguments), "无执行路径终止符拒绝");
    Require(!APProcessArgumentsDecode(bytes, sizeof(bytes), NULL), "空输出拒绝");
    value.arguments.count = 1;
    value.arguments.used = 1;
    value.arguments.offsets[0] = AP_PROCESS_ARGUMENT_BYTES;
    Require(APProcessArgument(&value, 0) == NULL, "损坏偏移不能越界");
    value.arguments.offsets[0] = 0;
    value.arguments.bytes[0] = 'x';
    Require(APProcessArgument(&value, 0) == NULL, "损坏参数不能越界找终止符");
}

static bool AllZero(const void *bytes, size_t length) {
    const unsigned char *cursor = bytes;
    for (size_t index = 0; index < length; ++index) if (cursor[index]) return false;
    return true;
}

struct SmallStackWork {
    const APProcessSnapshot *expected;
    APProcessSnapshot *observed;
    const char *arguments;
    int fd;
};

static void *SmallStackRead(void *context) {
    struct SmallStackWork *work = context;
    // 不在此线程声明大型结构，也不在工作线程修改主线程的断言计数。
    for (unsigned pass = 0; pass < 8; ++pass) {
        if (!APProcessArgumentsDecode(work->arguments, AP_PROCESS_ARGUMENT_BYTES, &work->observed->arguments)
            || work->observed->arguments.count != 2) return (void *)"小栈读取上限参数失败";
        if (APProcessArgumentsDecode(work->arguments, AP_PROCESS_ARGUMENT_BYTES - 1, &work->observed->arguments)
            || !AllZero(&work->observed->arguments, sizeof(work->observed->arguments)))
            return (void *)"参数部分解码失败后必须完整清空";
        if (!APProcessSnapshotRead(work->expected->pid, work->observed)
            || !APProcessSnapshotEqual(work->expected, work->observed)) return (void *)"小栈真实 PID 读取不一致";
        APProcessSnapshotFields fields;
        if (!APProcessSnapshotGetFields(work->observed, &fields) || fields.pid != work->expected->pid
            || fields.argumentCount != work->expected->arguments.count
            || fields.startedAtSeconds != work->expected->startedAtSeconds
            || fields.startedAtMicroseconds != work->expected->startedAtMicroseconds)
            return (void *)"小栈标量投影未保留完整身份";
        if (work->fd >= 0) {
            if (!APProcessPeerRead(work->fd, work->observed)
                || !APProcessSnapshotEqual(work->expected, work->observed)
                || !APProcessPeerMatches(work->fd, work->expected)) return (void *)"小栈真实 socket 认证失败";
            audit_token_t token = {0};
            socklen_t size = sizeof(token);
            if (getsockopt(work->fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) != 0 || size != sizeof(token)
                || !APProcessSnapshotReadForAuditToken(&token, sizeof(token), work->observed)
                || !APProcessSnapshotEqual(work->expected, work->observed)) return (void *)"小栈审计 token 读取失败";
            token.val[1] ^= 1;
            if (APProcessSnapshotReadForAuditToken(&token, sizeof(token), work->observed)
                || !AllZero(work->observed, sizeof(*work->observed))) return (void *)"认证后置失败不能残留部分身份";
        }
        if (APProcessSnapshotRead(1, work->observed) || !AllZero(work->observed, sizeof(*work->observed)))
            return (void *)"小栈读取失败不能残留旧快照";
    }
    return NULL;
}

static void TestSmallStack(const APProcessSnapshot *expected, int fd) {
    APProcessSnapshot *observed = calloc(1, sizeof(*observed));
    char *arguments = calloc(1, AP_PROCESS_ARGUMENT_BYTES);
    Require(observed && arguments, "小栈测试数据由堆持有");
    int count = 2;
    memcpy(arguments, &count, sizeof(count));
    size_t length = sizeof(count);
    Append(arguments, &length, "/kernel/executable");
    arguments[length++] = 0;
    Append(arguments, &length, "argv0");
    memset(arguments + length, 'x', AP_PROCESS_ARGUMENT_BYTES - length - 1);
    struct SmallStackWork work = {expected, observed, arguments, fd};
    pthread_attr_t attributes;
    Require(pthread_attr_init(&attributes) == 0, "初始化小栈线程属性");
    Require(pthread_attr_setstacksize(&attributes, 64 * 1024) == 0, "回归线程固定为 64 KiB，不扩大生产线程栈");
    Require(pthread_attr_setguardsize(&attributes, (size_t)getpagesize()) == 0, "保留小栈保护页");
    pthread_t thread;
    Require(pthread_create(&thread, &attributes, SmallStackRead, &work) == 0, "启动独立小栈回归线程");
    Require(pthread_attr_destroy(&attributes) == 0, "回收小栈线程属性");
    void *failure = NULL;
    Require(pthread_join(thread, &failure) == 0, "等待小栈回归结束");
    Require(failure == NULL, failure ? (const char *)failure : "小栈认证回归通过");
    free(arguments);
    free(observed);
}

static void TestSelf(APProcessSnapshot *self, int argc, char **argv) {
    Require(APProcessSnapshotRead(getpid(), self), "真实内核启动时间、参数与执行路径读取");
    Require(self->pid == getpid() && self->startedAtSeconds > 0 && self->startedAtMicroseconds < 1000000, "真实 PID 和启动时间有效");
    Require(self->arguments.count == (uint32_t)argc, "内核 argc 与当前进程一致");
    for (int index = 0; index < argc; ++index) Require(!strcmp(APProcessArgument(self, index), argv[index]), "内核 argv 逐项一致");
    char path[AP_PROCESS_PATH_BYTES];
    Require(realpath(argv[0], path) && !strcmp(path, APProcessExecutable(self)), "先规范化再比对真实执行路径");
    Require(self->effectiveUID == geteuid() && self->realUID == getuid(), "真实凭据不是调用者提供");
    APProcessSnapshotFields fields;
    Require(sizeof(fields) <= 32, "标量投影必须保持小型结构");
    Require(APProcessSnapshotGetFields(self, &fields) && fields.pid == self->pid
            && fields.argumentCount == self->arguments.count && fields.startedAtSeconds == self->startedAtSeconds
            && fields.startedAtMicroseconds == self->startedAtMicroseconds, "投影只读取已有快照的身份字段");
    Require(!APProcessSnapshotGetFields(self, NULL), "空投影输出拒绝");
    Require(!APProcessSnapshotGetFields(NULL, &fields) && AllZero(&fields, sizeof(fields)), "投影失败完整清空标量输出");
    APProcessSnapshot again;
    Require(APProcessSnapshotRead(getpid(), &again) && APProcessSnapshotEqual(self, &again), "连续读取同一身份一致");
    APProcessSnapshot altered = *self;
    ++altered.startedAtSeconds;
    Require(!APProcessSnapshotEqual(self, &altered), "拒绝 PID 重用的不同启动秒");
    altered = *self; altered.startedAtMicroseconds ^= 1;
    Require(!APProcessSnapshotEqual(self, &altered), "拒绝不同启动微秒");
    altered = *self; ++altered.executableInode;
    Require(!APProcessSnapshotEqual(self, &altered), "拒绝路径相同但文件被替换");
    altered = *self; ++altered.executableDevice;
    Require(!APProcessSnapshotEqual(self, &altered), "拒绝不同设备上的文件");
    altered = *self; altered.arguments.bytes[0] ^= 1;
    Require(!APProcessSnapshotEqual(self, &altered), "拒绝伪造角色参数");
    altered = *self; ++altered.savedUID;
    Require(!APProcessSnapshotEqual(self, &altered), "拒绝残留 saved UID");
    altered = *self; ++altered.executableMode;
    Require(!APProcessSnapshotEqual(self, &altered), "拒绝执行文件权限变化");
    for (int invalid = -1; invalid <= 1; ++invalid) {
        altered = *self;
        Require(!APProcessSnapshotRead(invalid, &altered) && altered.pid == 0, "非法 PID 拒绝并清空旧快照");
    }
    altered = *self;
    Require(!APProcessSnapshotRead(INT_MAX, &altered) && altered.pid == 0, "不存在的 PID 不按路径猜测");
    altered = *self;
    altered.effectiveUID = altered.realUID = altered.savedUID = 501;
    altered.effectiveGID = altered.realGID = altered.savedGID = 501;
    Require(APProcessSnapshotIsMobile(&altered), "所有凭据都是 mobile 才通过");
    altered.savedUID = 0;
    Require(!APProcessSnapshotIsMobile(&altered), "saved root 不放行");
    altered = *self; altered.executableOwner = 0; altered.executableMode = S_IFREG | 0755;
    Require(APProcessSnapshotHasTrustedExecutable(&altered), "只信 root 所有且不允许他人写入的执行文件");
    altered.executableMode |= S_IWGRP;
    Require(!APProcessSnapshotHasTrustedExecutable(&altered), "组可写不可信");
    altered.executableMode = S_IFREG | 0755; altered.executableOwner = 501;
    Require(!APProcessSnapshotHasTrustedExecutable(&altered), "mobile 所有的同名样本不成为生产可信应用");
}

static void TestAuditGeneration(int fd) {
    audit_token_t token = {0};
    socklen_t size = sizeof(token);
    Require(getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0 && size == sizeof(token), "审计身份由内核而非报文提供");
    typedef int (*PathForToken)(audit_token_t *, void *, uint32_t);
    PathForToken pathForToken = (PathForToken)dlsym(RTLD_DEFAULT, "proc_pidpath_audittoken");
    Require(pathForToken != NULL, "本系统提供按 PID 代次验证的路径接口");
    char path[AP_PROCESS_PATH_BYTES] = {0};
    Require(pathForToken(&token, path, sizeof(path)) > 0, "真实审计 token 可对应当前对端");
    APProcessSnapshot direct = {0}, peer = {0};
    Require(APProcessSnapshotReadForAuditToken(&token, sizeof(token), &direct), "XPC 共用读取器接受真实内核 token");
    Require(APProcessPeerRead(fd, &peer) && APProcessSnapshotEqual(&direct, &peer), "socket 与 audit token 入口建立相同完整身份");
    unsigned char unaligned[sizeof(token) + 1];
    memcpy(unaligned + 1, &token, sizeof(token));
    Require(APProcessSnapshotReadForAuditToken(unaligned + 1, sizeof(token), &direct), "未对齐的审计 token 先复制后读取");
    Require(!APProcessSnapshotReadForAuditToken(NULL, sizeof(token), &direct) && direct.pid == 0, "空 token 拒绝且不保留旧身份");
    Require(!APProcessSnapshotReadForAuditToken(&token, sizeof(token) - 1, &direct) && direct.pid == 0, "截断 token 拒绝");
    Require(!APProcessSnapshotReadForAuditToken(&token, sizeof(token) + 1, &direct), "超长 token 拒绝");
    Require(!APProcessSnapshotReadForAuditToken(&token, sizeof(token), NULL), "空输出拒绝");
    audit_token_t forged = token;
    forged.val[1] ^= 1;
    Require(!APProcessSnapshotReadForAuditToken(&forged, sizeof(forged), &direct) && direct.pid == 0, "凭据与内核进程不同必须拒绝");
    forged = token;
    forged.val[5] = 1;
    Require(!APProcessSnapshotReadForAuditToken(&forged, sizeof(forged), &direct), "系统保留 PID 拒绝");
    token.val[7] ^= 0x40000000u;
    Require(pathForToken(&token, path, sizeof(path)) <= 0, "PID 不变但代次伪造时内核必须拒绝");
    Require(!APProcessSnapshotReadForAuditToken(&token, sizeof(token), &direct) && direct.pid == 0, "XPC 共用读取器拒绝伪造代次并清空身份");
}

static struct sockaddr_un Address(void) {
    struct sockaddr_un address = {0};
    address.sun_family = AF_UNIX;
    address.sun_len = sizeof(address);
    strlcpy(address.sun_path, "peer.sock", sizeof(address.sun_path));
    return address;
}

static int Socket(void) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    Require(fd >= 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, "测试 socket 不泄漏给子进程");
    struct timeval timeout = {2, 0};
    Require(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) == 0, "限制测试读取等待");
    Require(setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) == 0, "限制测试写入等待");
    return fd;
}

static int PeerChild(void) {
    // 本分支只测试进程证据，绝不进入真正 HUD 或 UIApplicationMain。
    alarm(8);
    int fd = Socket();
    struct sockaddr_un address = Address();
    Require(connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0, "真实子进程连接测试 socket");
    APProcessSnapshot parent, peer;
    Require(APProcessSnapshotRead(getppid(), &parent), "子进程读取真实父进程身份");
    Require(APProcessPeerRead(fd, &peer), "客户端通过 audit token 校验服务端 PID 代次");
    Require(APProcessSnapshotEqual(&parent, &peer) && APProcessPeerMatches(fd, &parent), "客户端必须绑定完整父进程身份");
    char byte = 'R';
    Require(send(fd, &byte, 1, 0) == 1, "校验后才发送测试报文");
    Require(recv(fd, &byte, 1, 0) == 1 && byte == 'Q', "收到测试退出指令");
    close(fd);
    return 0;
}

static void TestPeer(const APProcessSnapshot *self, const char *role, const char *instance, const char *spoofedZero) {
    struct sockaddr_un address = Address();
    int server = Socket();
    Require(bind(server, (struct sockaddr *)&address, sizeof(address)) == 0 && listen(server, 1) == 0, "创建项目临时目录内的测试端点");
    Require(chmod("peer.sock", 0600) == 0, "测试端点只有当前用户访问");
    Require(setenv("AP_PET_IDENTITY_PROBE_CHILD", "1", 1) == 0, "标记只运行测试子分支");
    const char *executable = APProcessExecutable(self);
    char *args[] = {(char *)(spoofedZero ? spoofedZero : executable), (char *)role, "--pet-instance", (char *)instance, NULL};
    if (!instance) args[2] = NULL;
    pid_t child = 0;
    Require(posix_spawn(&child, executable, NULL, NULL, args, environ) == 0, "启动同一个测试可执行文件的独立角色");
    unsetenv("AP_PET_IDENTITY_PROBE_CHILD");
    struct pollfd ready = {server, POLLIN, 0};
    Require(poll(&ready, 1, 4000) == 1, "真实连接有等待上限");
    int fd = accept(server, NULL, NULL);
    Require(fd >= 0, "接受独立子进程连接");
    APProcessSnapshot expected, peer;
    if (spoofedZero) {
        Require(!APProcessSnapshotRead(child, &expected) && expected.pid == 0, "空或伪造 argv0 不能让角色参数错位后冒充应用");
        Require(!APProcessPeerRead(fd, &peer) && peer.pid == 0, "真实 socket 对端也必须拒绝伪造 argv0");
    } else {
        Require(APProcessSnapshotRead(child, &expected), "父进程读取子进程的完整内核身份");
        Require(!APProcessSnapshotHasExited(&expected), "仍在握手的真实子进程不能算已退出");
        Require(APProcessPeerRead(fd, &peer), "服务端解码前核对真实 audit token 和 PID 代次");
        TestAuditGeneration(fd);
        TestSmallStack(&expected, fd);
        Require(APProcessSnapshotEqual(&expected, &peer) && APProcessPeerMatches(fd, &expected), "服务端绑定明确实例而非同 UID");
        Require(!APProcessPeerMatches(fd, self), "同执行文件和同 UID 的另一个进程必须拒绝");
        Require(!strcmp(APProcessArgument(&peer, 1), role), "不同角色参数真实可见");
        Require(peer.arguments.count == (instance ? 4u : 2u), "角色参数数量完整");
        if (instance) Require(!strcmp(APProcessArgument(&peer, 3), instance), "本次实例 UUID 逐字节绑定");
        APProcessSnapshot stale = expected;
        stale.startedAtMicroseconds ^= 1;
        Require(!APProcessPeerMatches(fd, &stale), "PID 相同但启动时间不符不得发送停止");
    }
    // 拒绝分支也仅对已知的测试子进程做测试协议收尾；生产控制路径不能读取其请求。
    char byte = 0;
    Require(recv(fd, &byte, 1, 0) == 1 && byte == 'R', "只回收测试握手，不交给任何生产请求处理器");
    byte = 'Q';
    Require(send(fd, &byte, 1, 0) == 1, "测试子进程合作退出，不发进程信号");
    int status = 0;
    while (waitpid(child, &status, 0) < 0) Require(errno == EINTR, "只回收自己创建的子进程");
    Require(WIFEXITED(status) && WEXITSTATUS(status) == 0, "测试子进程完成双向校验");
    if (!spoofedZero) Require(APProcessSnapshotHasExited(&expected), "合作退出并回收后内核明确证明原实例结束");
    Require(!APProcessPeerMatches(fd, &expected), "已退出对端不能再用旧 socket 身份");
    Require(!APProcessPeerRead(fd, &peer) && peer.pid == 0, "退出读取失败必须清空快照");
    close(fd); close(server);
    Require(unlink("peer.sock") == 0, "只移除项目临时测试端点");
}

static void TestInvalidPeers(void) {
    APProcessSnapshot output;
    memset(&output, 0x7f, sizeof(output));
    Require(!APProcessPeerRead(-1, &output) && output.pid == 0, "无效 fd 拒绝并清空快照");
    int fd = open("/dev/null", O_RDONLY);
    Require(fd >= 0 && !APProcessPeerRead(fd, &output), "普通文件不是对端 socket");
    close(fd);
    fd = Socket();
    Require(!APProcessPeerRead(fd, &output), "未连接 socket 拒绝");
    close(fd);
    int pair[2];
    Require(socketpair(AF_UNIX, SOCK_DGRAM, 0, pair) == 0, "创建反例数据报 socket");
    Require(!APProcessPeerRead(pair[0], &output), "不接受非 stream 的协议替换");
    close(pair[0]); close(pair[1]);
}

int main(int argc, char **argv) {
    if (getenv("AP_PET_IDENTITY_PROBE_CHILD")) return PeerChild();
    alarm(30);
    TestArguments();
    APProcessSnapshot self;
    TestSelf(&self, argc, argv);
    TestSmallStack(&self, -1);
    TestInvalidPeers();
    TestPeer(&self, "--pet-hud-touch", "6D49A16C-C13A-4DB9-9629-A39BC0930944", NULL);
    TestPeer(&self, "--pet-hud", "501D2D8F-7F3A-45D6-B3ED-46ECB5E026A1", NULL);
    TestPeer(&self, "--plugin-host", NULL, NULL);
    TestPeer(&self, "--pet-hud-invalid", NULL, NULL);
    TestPeer(&self, "--plugin-host", NULL, "伪造可执行名");
    TestPeer(&self, "--pet-hud-touch", "6D49A16C-C13A-4DB9-9629-A39BC0930944", "");
    printf("桌宠内核身份与双向 socket 基础层：%u 项断言通过；只启动测试子进程，未启动真实 HUD。\n", assertions);
    return 0;
}
