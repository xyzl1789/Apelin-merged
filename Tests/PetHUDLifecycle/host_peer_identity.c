// 只在项目夹具内模拟 root 展示源和 mobile HUD；不启动或访问生产服务。
#include "ProcessIdentity.h"
#include "PetControl.h"
#include <errno.h>
#include <poll.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
extern int posix_spawnattr_set_uid_np(posix_spawnattr_t *, uid_t);
extern int posix_spawnattr_set_gid_np(posix_spawnattr_t *, gid_t);
extern int posix_spawnattr_set_groups_np(posix_spawnattr_t *, int, gid_t *, uid_t);
static unsigned checks;
static char protectedPaths[4][4096];
static struct stat original[4];
static unsigned changed;
static void Restore(void) {
    while (changed) {
        unsigned i = --changed; struct stat current;
        if (!lstat(protectedPaths[i], &current) && current.st_dev == original[i].st_dev && current.st_ino == original[i].st_ino) {
            chown(protectedPaths[i], original[i].st_uid, original[i].st_gid);
            chmod(protectedPaths[i], original[i].st_mode & 07777);
        }
    }
}
static void Require(int ok, const char *why) {
    ++checks;
    if (!ok) { fprintf(stderr, "跨 UID 认证夹具失败：%s（errno=%d）\n", why, errno); exit(1); }
}
static void InstallRoot(const char *executable, char root[4096]) {
    const char *suffix = "/usr/libexec/apelind";
    size_t length = strlen(executable), tail = strlen(suffix);
    Require(length > tail && !strcmp(executable + length - tail, suffix), "测试程序必须在夹具固定相对位置");
    memcpy(root, executable, length - tail); root[length - tail] = 0;
}
// 夹具保护独立栈帧，避免优化器把多组路径数组内联到主函数；生产读取器仍用原门禁。
static __attribute__((noinline)) void ProtectFixture(const char *root) {
    char cwd[4096], expected[4096];
    Require(getcwd(cwd, sizeof(cwd)) && realpath("install", expected) && !strcmp(root, expected), "只改变本次工作目录内 install 夹具");
    size_t prefix = strlen(cwd);
    Require(!strncmp(root, cwd, prefix) && !strcmp(root + prefix, "/install"), "夹具不可经链接指向项目外");
    const char *suffix[] = {"", "/usr", "/usr/libexec", "/usr/libexec/apelind"};
    atexit(Restore);
    for (unsigned i = 0; i < 4; ++i) {
        int length = snprintf(protectedPaths[i], sizeof(protectedPaths[i]), "%s%s", root, suffix[i]);
        Require(length > 0 && (size_t)length < sizeof(protectedPaths[i]) && !lstat(protectedPaths[i], &original[i]) &&
            (i == 3 ? S_ISREG(original[i].st_mode) : S_ISDIR(original[i].st_mode)), "只保护明确的普通文件或目录");
        Require(!chown(protectedPaths[i], 0, 0), "夹具临时 root 所有");
        changed = i + 1;
        Require(!chmod(protectedPaths[i], 0755), "夹具不可被非 root 修改");
    }
}
static int Accept(APPetEndpoint *endpoint) {
    struct pollfd p = {.fd = endpoint->socketFD, .events = POLLIN};
    Require(poll(&p, 1, 3000) == 1, "项目夹具连接及时到达");
    int fd = APPetEndpointAccept(endpoint); Require(fd >= 0, "接收项目夹具对端"); return fd;
}
static __attribute__((noinline)) void Server(const char *root) {
    Require(getuid() == 501 && geteuid() == 501, "exec 前已降为 mobile");
    char executable[4096];
    Require(snprintf(executable, sizeof(executable), "%s/usr/libexec/apelind", root) > 0 &&
        !APDaemonProcessIsSessionHost(executable), "mobile 角色不得冒充 root 会话宿主");
    APPetEndpoint endpoint;
    Require(!APPetEndpointOpenMobile(&endpoint, "cross-endpoint"), "mobile 不能借后台连接入口提权");
    Require(APPetEndpointOpen(&endpoint, "cross-endpoint", true) && APPetEndpointListen(&endpoint), "mobile 持有项目内单例端点");
    Require(write(3, "R", 1) == 1, "通知测试父进程就绪"); close(3);
    APDaemonPeerSnapshot *peer = calloc(1, sizeof(*peer)), *wrong = calloc(1, sizeof(*wrong));
    Require(peer && wrong, "只在堆上分配后台身份");
    for (unsigned i = 0; i < 12; ++i) {
        int fd = Accept(&endpoint);
        Require(APDaemonPeerRead(fd, root, peer) && APDaemonPeerMatches(fd, peer), "mobile 核验 root 审计代次和受保护程序");
        Require(!APDaemonPeerHasExited(peer), "存活源不能伪装为退出");
        memcpy(wrong, peer, sizeof(*wrong)); wrong->auditToken[7]++;
        Require(!APDaemonPeerMatches(fd, wrong), "错误 PID 代次拒绝");
        memcpy(wrong, peer, sizeof(*wrong)); wrong->executableInode++;
        Require(!APDaemonPeerMatches(fd, wrong), "错误执行文件身份拒绝");
        memset(wrong, 0x5a, sizeof(*wrong));
        Require(!APDaemonPeerRead(fd, "/does-not-exist-pet-fixture", wrong), "错误安装来源拒绝");
        const unsigned char *bytes = (const void *)wrong; unsigned nonzero = 0;
        for (size_t j = 0; j < sizeof(*wrong); ++j) nonzero |= bytes[j];
        Require(!nonzero, "失败输出不得遗留旧身份");
        uint32_t operation = 0; size_t length = 0; char body[8] = {0};
        Require(APPetDaemonReceiveMessage(fd, peer, &operation, body, sizeof(body), &length), "root 到 mobile 真实认证收帧");
        uint32_t expected = i % 3 == 0 ? AP_PET_QUERY : i % 3 == 1 ? AP_PET_MIRROR : AP_PET_HEARTBEAT;
        Require(operation == expected && (expected == AP_PET_MIRROR ? length == 2 && !memcmp(body, "{}", 2) : length == 0), "无新增操作码或权限字段");
        Require(APPetDaemonReply(fd, peer, operation, true), "有界应答并等最终认证完成"); close(fd);
    }
    free(peer); free(wrong); APPetEndpointClose(&endpoint);
    Require(!unlink("cross-endpoint/control.sock") && !unlink("cross-endpoint/singleton.lock") && !rmdir("cross-endpoint"), "只回收本次项目内夹具");
    printf("mobile 展示端：%u 项跨 UID 断言通过。\n", checks);
}
int main(int argc, char **argv) {
    alarm(35);
    char executable[4096], root[4096];
    Require(realpath(argv[0], executable) != NULL, "本次签名程序路径"); InstallRoot(executable, root);
    if (argc == 2 && !strcmp(argv[1], "--fixture-hud")) { Server(root); return 0; }
    Require(argc == 1 && getuid() == 0 && geteuid() == 0, "root 只运行本次项目夹具");
    ProtectFixture(root);
    int control[2]; Require(!pipe(control), "就绪管道");
    posix_spawnattr_t attributes; posix_spawn_file_actions_t actions;
    Require(!posix_spawnattr_init(&attributes) && !posix_spawn_file_actions_init(&actions), "启动参数");
    gid_t group = 501;
    Require(!posix_spawnattr_set_groups_np(&attributes, 1, &group, 501) &&
        !posix_spawnattr_set_gid_np(&attributes, 501) && !posix_spawnattr_set_uid_np(&attributes, 501), "降为全部 mobile 凭据");
    Require(!posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT) &&
        !posix_spawn_file_actions_adddup2(&actions, control[1], 3) &&
        !posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDOUT_FILENO) &&
        !posix_spawn_file_actions_adddup2(&actions, STDERR_FILENO, STDERR_FILENO), "只传测试通知和诊断 FD");
    char *arguments[] = {executable, "--fixture-hud", NULL}; char *environment[] = {"PATH=/usr/bin:/bin", NULL};
    pid_t child = -1; Require(!posix_spawn(&child, executable, &actions, &attributes, arguments, environment), "只启动测试程序的 mobile 子角色");
    posix_spawnattr_destroy(&attributes); posix_spawn_file_actions_destroy(&actions); close(control[1]);
    char ready = 0; Require(read(control[0], &ready, 1) == 1 && ready == 'R', "子角色就绪"); close(control[0]);
    APProcessSnapshot *peer = calloc(1, sizeof(*peer)); Require(peer != NULL, "堆分配 HUD 身份");
    for (unsigned i = 0; i < 12; ++i) {
        APPetEndpoint endpoint;
        Require(APPetEndpointOpenMobile(&endpoint, "cross-endpoint"), "root 只打开既有 mobile 端点");
        Require(!APPetEndpointListen(&endpoint), "root 不能取得 mobile 单例监听权");
        int fd = APPetEndpointConnect(&endpoint); APPetEndpointClose(&endpoint);
        Require(fd >= 0 && APProcessPeerRead(fd, peer) && APProcessSnapshotIsMobile(peer) && APProcessPeerMatches(fd, peer), "root 核验完整 mobile 凭据及代次");
        APProcessSnapshotFields fields; Require(APProcessSnapshotGetFields(peer, &fields) && fields.pid == child, "只接纳本次测试子角色");
        bool answered = false;
        if (i % 3 == 0) Require(APPetControlRequest(fd, peer, AP_PET_QUERY, &answered) && answered, "真实查询及最终内核复核");
        else if (i % 3 == 1) Require(APPetMirrorRequest(fd, peer, "{}", 2), "有界镜像传输");
        else Require(APPetHeartbeatRequest(fd, peer), "连续认证心跳");
        close(fd);
    }
    free(peer); int status = 0;
    Require(waitpid(child, &status, 0) == child && WIFEXITED(status) && !WEXITSTATUS(status), "回收本次测试子角色");
    printf("root 展示源：%u 项跨 UID 断言通过；未触碰生产端点或系统服务。\n", checks);
    return 0;
}
