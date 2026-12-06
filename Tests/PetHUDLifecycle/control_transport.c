#include "PetControl.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

// 只操作运行器创建的项目临时 cwd；不创建生产端点，不进入 UIKit 或任何主应用角色。
static atomic_uint assertions;
static void Require(bool value, const char *message) {
    atomic_fetch_add(&assertions, 1);
    if (!value) { fprintf(stderr, "桌宠控制基础层失败：%s（errno=%d）\n", message, errno); exit(1); }
}
static double Now(void) {
    struct timespec time;
    Require(clock_gettime(CLOCK_MONOTONIC, &time) == 0, "单调时钟可读");
    return time.tv_sec + (double)time.tv_nsec / 1e9;
}
static int Accept(APPetEndpoint *server) {
    struct pollfd poller = {.fd = server->socketFD, .events = POLLIN};
    Require(poll(&poller, 1, 2000) > 0, "测试连接及时到达");
    int fd = APPetEndpointAccept(server);
    Require(fd >= 0, "持有单例锁后接受测试连接");
    return fd;
}
static void TestEndpoint(void) {
    APPetEndpoint server, other;
    Require(APPetEndpointOpen(&server, "endpoint", true), "在项目内创建最后一级私有目录");
    Require(APPetEndpointListen(&server), "首次持锁监听成功");
    Require(fcntl(server.socketFD, F_GETFD) & FD_CLOEXEC, "监听 FD 不泄漏给子进程");
    Require(APPetEndpointOpen(&other, "endpoint", false), "第二个对象打开同一个目录");
    Require(!APPetEndpointListen(&other) && (errno == EWOULDBLOCK || errno == EAGAIN), "单例锁拒绝并发监听");
    APPetEndpointClose(&other);
    struct stat socketInfo;
    Require(lstat("endpoint/control.sock", &socketInfo) == 0 && S_ISSOCK(socketInfo.st_mode)
            && (socketInfo.st_mode & 0777) == 0600, "socket 只允许当前用户连接");
    APPetEndpointClose(&server);
    Require(server.socketFD == -1 && server.lockFD == -1 && server.directoryFD == -1, "关闭清空 FD 防止旧回调误用");
    Require(APPetEndpointOpen(&server, "endpoint", false) && APPetEndpointListen(&server), "持锁后回收上次遗留 socket");
    APPetEndpointClose(&server);
    Require(mkdir("wide", 0755) == 0, "创建错误权限夹具");
    Require(!APPetEndpointOpen(&server, "wide", false), "错误权限目录拒绝而非自动 chmod");
    Require(symlink("endpoint", "linked") == 0, "创建链接目录夹具");
    Require(!APPetEndpointOpen(&server, "linked", false), "最终目录符号链接拒绝");
    Require(!APPetEndpointOpen(&server, "missing", false) && errno == ENOENT, "只读发现不创建缺失目录");
    Require(access("missing", F_OK) < 0, "查询没有建立目录副作用");
    char longPath[200]; memset(longPath, 'a', sizeof(longPath) - 1); longPath[sizeof(longPath) - 1] = 0;
    Require(!APPetEndpointOpen(&server, longPath, true) && errno == ENAMETOOLONG, "socket 超长路径先拒绝");
    Require(mkdir("occupied", 0700) == 0, "建立占位夹具目录");
    int file = open("occupied/control.sock", O_WRONLY | O_CREAT | O_EXCL, 0600);
    Require(file >= 0 && write(file, "keep", 4) == 4, "建立不可回收的普通文件"); close(file);
    Require(APPetEndpointOpen(&server, "occupied", false) && !APPetEndpointListen(&server), "不覆盖 socket 名字上的普通文件");
    APPetEndpointClose(&server);
    Require(lstat("occupied/control.sock", &socketInfo) == 0 && S_ISREG(socketInfo.st_mode) && socketInfo.st_size == 4, "拒绝后原文件保持不变");
    Require(mkdir("lock-link", 0700) == 0 && symlink("../occupied/control.sock", "lock-link/singleton.lock") == 0, "建立伪造锁链接夹具");
    Require(APPetEndpointOpen(&server, "lock-link", false) && !APPetEndpointListen(&server), "锁文件不跟随链接");
    APPetEndpointClose(&server);
    Require(APPetEndpointOpen(&server, "endpoint", false), "准备目录替换夹具");
    Require(rename("endpoint", "endpoint-old") == 0 && mkdir("endpoint", 0700) == 0, "在 FD 打开后替换目录");
    Require(!APPetEndpointListen(&server), "名字不再对应已打开目录时拒绝监听");
    APPetEndpointClose(&server);
}

typedef struct {
    uint32_t operation;
    bool answer, ready;
    int rawCase;
    size_t mirrorBytes;
} Client;
static void *ClientMain(void *context) {
    Client *client = context;
    APPetEndpoint endpoint;
    Require(APPetEndpointOpen(&endpoint, "wire", false), "测试客户端打开端点");
    int fd = APPetEndpointConnect(&endpoint);
    Require(fd >= 0, "测试客户端连接");
    APPetEndpointClose(&endpoint);
    APProcessSnapshot peer;
    Require(APProcessPeerRead(fd, &peer), "客户端先读取内核对端");
    if (client->rawCase) {
        uint32_t words[] = {htonl(0x41504844), htonl(1), htonl(AP_PET_QUERY), 0};
        if (client->rawCase == 1) words[0] = 0;
        if (client->rawCase == 2) words[1] = htonl(99);
        if (client->rawCase == 3) words[2] = htonl(999);
        if (client->rawCase == 4) words[3] = htonl(1);
        if (client->rawCase == 6 || client->rawCase == 7) {
            Require(send(fd, words, sizeof(words), 0) == sizeof(words), "闭连负向夹具发送合法查询");
            struct pollfd input = {.fd = fd, .events = POLLIN};
            Require(poll(&input, 1, 1000) > 0, "闭连夹具收到真实应答");
            size_t offset = 0;
            while (offset < sizeof(words)) {
                ssize_t count = recv(fd, (char *)words + offset, sizeof(words) - offset, 0);
                if (count < 0 && (errno == EAGAIN || errno == EINTR)) continue;
                Require(count > 0, "闭连夹具读取完整固定应答");
                offset += (size_t)count;
            }
            if (client->rawCase == 6) usleep(1100000); // 不释放写端，服务器仍必须有界退出。
            else {
                Require(send(fd, "x", 1, 0) == 1, "已应答连接追加非法字节");
                usleep(50000);
            }
        } else if (client->rawCase == 5) {
            const char *bytes = (const char *)words;
            for (size_t index = 0; index < sizeof(words); ++index) {
                if (send(fd, bytes + index, 1, 0) != 1) break;
                usleep(90000);
            }
        } else {
            Require(send(fd, words, sizeof(words), 0) == sizeof(words), "发送固定畸形报文夹具");
            usleep(50000);
        }
    } else if (client->operation == AP_PET_MIRROR) {
        unsigned char bytes[AP_PET_MIRROR_MAX_BYTES];
        memset(bytes, 'S', sizeof(bytes));
        client->answer = APPetMirrorRequest(fd, &peer, bytes, client->mirrorBytes);
    } else if (client->operation == AP_PET_HEARTBEAT) {
        client->answer = APPetHeartbeatRequest(fd, &peer);
    } else {
        client->answer = APPetControlRequest(fd, &peer, client->operation, &client->ready);
    }
    close(fd);
    return NULL;
}
static void TestWire(void) {
    APPetEndpoint server;
    Require(APPetEndpointOpen(&server, "wire", true) && APPetEndpointListen(&server), "启动项目内协议测试端点");
    const uint32_t operations[] = {AP_PET_QUERY, AP_PET_STOP, AP_PET_HEARTBEAT};
    for (size_t index = 0; index < sizeof(operations) / sizeof(operations[0]); ++index) {
        uint32_t operation = operations[index];
        Client client = {.operation = operation};
        pthread_t thread;
        Require(pthread_create(&thread, NULL, ClientMain, &client) == 0, "启动测试传输线程");
        int fd = Accept(&server);
        APProcessSnapshot peer;
        Require(APProcessPeerRead(fd, &peer), "服务端读取真实 socket 对端");
        uint32_t received = 0;
        if (operation == AP_PET_HEARTBEAT) {
            size_t length = 99; unsigned char body = 0;
            Require(APPetControlReceiveMessage(fd, &peer, &received, &body, sizeof(body), &length)
                    && received == operation && length == 0, "心跳不携带快照正文");
        } else {
            Require(APPetControlReceive(fd, &peer, &received) && received == operation, "固定操作码往返");
        }
        Require(APPetControlReply(fd, &peer, received, true), "发送同操作的就绪/心跳应答");
        Require(pthread_join(thread, NULL) == 0 && client.answer &&
                (operation == AP_PET_HEARTBEAT || client.ready), "客户端核验版本、操作与状态");
        close(fd);
    }
    for (int invalid = 1; invalid <= 5; ++invalid) {
        Client client = {.rawCase = invalid}; pthread_t thread;
        Require(pthread_create(&thread, NULL, ClientMain, &client) == 0, "启动坏报文夹具线程");
        int fd = Accept(&server); APProcessSnapshot peer;
        Require(APProcessPeerRead(fd, &peer), "坏报文也必须先校验内核对端");
        uint32_t operation = 999;
        double began = Now();
        Require(!APPetControlReceive(fd, &peer, &operation) && operation == 0, "坏魔数、版本、操作、保留位或慢读全部拒绝");
        double duration = Now() - began;
        if (invalid == 5) Require(duration >= .65 && duration < 1.5, "慢速分片不能重置整个报文的总时限");
        close(fd); Require(pthread_join(thread, NULL) == 0, "回收坏报文线程");
    }
    // 不省略最终身份复核；服务端等客户端半关闭写端，但慢客户端不能长期占用串行队列。
    for (int invalid = 6; invalid <= 7; ++invalid) {
        Client client = {.rawCase = invalid}; pthread_t thread;
        Require(pthread_create(&thread, NULL, ClientMain, &client) == 0, "启动闭连边界测试线程");
        int fd = Accept(&server); APProcessSnapshot peer; uint32_t operation = 0;
        Require(APProcessPeerRead(fd, &peer) && APPetControlReceive(fd, &peer, &operation), "闭连夹具仍先完成真实认证请求");
        double began = Now();
        bool replied = APPetControlReply(fd, &peer, operation, true);
        int error = errno;
        double duration = Now() - began;
        Require(!replied, "不释放写端或额外字节不能被当作完整交换");
        if (invalid == 6) {
            Require(error == ETIMEDOUT && duration >= .65 && duration < 1.5, "应答和等待释放共用八百毫秒期限");
        } else {
            Require(error == EPROTO && duration < .65, "额外字节立即拒绝，不解释第二条报文");
        }
        close(fd); Require(pthread_join(thread, NULL) == 0, "回收闭连负向夹具");
    }
    // 先发数据再尝试用错误身份读取；MSG_PEEK 证明鉴权失败没有消费一字节。
    Client raw = {.rawCase = 4}; pthread_t thread;
    Require(pthread_create(&thread, NULL, ClientMain, &raw) == 0, "启动身份错配夹具");
    int fd = Accept(&server); APProcessSnapshot peer;
    Require(APProcessPeerRead(fd, &peer), "取得身份错配前的真实快照");
    struct pollfd input = {.fd = fd, .events = POLLIN};
    Require(poll(&input, 1, 1000) > 0, "报文已在 socket 中等待");
    APProcessSnapshot wrong = peer; wrong.startedAtSeconds++;
    uint32_t operation = 5;
    Require(!APPetControlReceive(fd, &wrong, &operation) && operation == 0, "启动时间不符在解码前拒绝");
    char first;
    Require(recv(fd, &first, 1, MSG_PEEK) == 1 && first == 'A', "鉴权拒绝没有读取报文");
    close(fd); Require(pthread_join(thread, NULL) == 0, "回收错配线程");
    // 客户端不接受不同操作或非法布尔状态。
    for (int invalid = 0; invalid < 2; ++invalid) {
        Client client = {.operation = AP_PET_QUERY};
        Require(pthread_create(&thread, NULL, ClientMain, &client) == 0, "启动错误应答夹具");
        fd = Accept(&server);
        Require(APProcessPeerRead(fd, &peer) && APPetControlReceive(fd, &peer, &operation), "错误应答前先完成认证请求");
        uint32_t words[] = {htonl(0x41504844), htonl(1), htonl(invalid ? AP_PET_QUERY : AP_PET_STOP), htonl(invalid ? 2 : 1)};
        Require(send(fd, words, sizeof(words), 0) == sizeof(words), "发送错误应答");
        Require(pthread_join(thread, NULL) == 0 && !client.answer && !client.ready, "错误应答不能成为就绪证据"); close(fd);
    }
    // 真正传输镜像正文：正常包、边界大小与拒绝应答都不能被查询 API 混淆。
    for (size_t count = 64; count <= AP_PET_MIRROR_MAX_BYTES; count *= 1024) {
        Client client = {.operation = AP_PET_MIRROR, .mirrorBytes = count}; pthread_t mirrorThread;
        Require(pthread_create(&mirrorThread, NULL, ClientMain, &client) == 0, "启动镜像传输线程");
        int fd = Accept(&server); APProcessSnapshot peer;
        Require(APProcessPeerRead(fd, &peer), "镜像在接收前读取真实内核对端");
        uint32_t operation = 0; size_t length = 0; unsigned char body[AP_PET_MIRROR_MAX_BYTES];
        Require(APPetControlReceiveMessage(fd, &peer, &operation, body, sizeof(body), &length), "接收有界镜像正文");
        Require(operation == AP_PET_MIRROR && length == count && body[0] == 'S' && body[length - 1] == 'S', "镜像长度和完整字节未被截断");
        Require(APPetControlReply(fd, &peer, operation, true), "只读接收器确认镜像而非审批");
        Require(pthread_join(mirrorThread, NULL) == 0 && client.answer, "发送端核验镜像被接纳的专用应答"); close(fd);
    }
    for (uint32_t count = 0; count <= AP_PET_MIRROR_MAX_BYTES + 1; count += AP_PET_MIRROR_MAX_BYTES + 1) {
        APPetEndpoint endpoint;
        Require(APPetEndpointOpen(&endpoint, "wire", false), "打开长度拒绝测试端点");
        int sender = APPetEndpointConnect(&endpoint); APPetEndpointClose(&endpoint);
        Require(sender >= 0, "连接长度拒绝夹具");
        int fd = Accept(&server); APProcessSnapshot peer;
        Require(APProcessPeerRead(fd, &peer), "长度拒绝也先核对真实对端");
        uint32_t words[] = {htonl(0x41504844), htonl(1), htonl(AP_PET_MIRROR), htonl(count)};
        Require(send(sender, words, sizeof(words), 0) == sizeof(words), "发送零长或超大长度帧，不发送正文");
        unsigned char body[8]; size_t length = 9; uint32_t operation = 9;
        Require(!APPetControlReceiveMessage(fd, &peer, &operation, body, sizeof(body), &length)
                && length == 0 && operation == 0, "正文长度不合法时读取前拒绝并清空输出");
        close(sender); close(fd);
    }
    Client denied = {.operation = AP_PET_MIRROR, .mirrorBytes = 32}; pthread_t deniedThread;
    Require(pthread_create(&deniedThread, NULL, ClientMain, &denied) == 0, "启动拒绝应答镜像线程");
    int mirrorFD = Accept(&server); APProcessSnapshot mirrorPeer;
    Require(APProcessPeerRead(mirrorFD, &mirrorPeer), "拒绝应答前核对内核证据");
    unsigned char mirrorBody[32]; size_t mirrorLength = 0; uint32_t mirrorOperation = 0;
    Require(APPetControlReceiveMessage(mirrorFD, &mirrorPeer, &mirrorOperation, mirrorBody, sizeof(mirrorBody), &mirrorLength), "合法镜像可由业务层明确拒绝");
    Require(APPetControlReply(mirrorFD, &mirrorPeer, AP_PET_MIRROR, false), "业务拒绝镜像应答");
    Require(pthread_join(deniedThread, NULL) == 0 && !denied.answer, "拒绝镜像不被发送端当作接纳"); close(mirrorFD);
    APPetEndpointClose(&server);
}
int main(void) {
    alarm(20);
    atomic_init(&assertions, 0);
    TestEndpoint();
    TestWire();
    APProcessSnapshot self;
    Require(APProcessSnapshotRead(getpid(), &self), "读取退出取证的当前身份");
    Require(!APProcessSnapshotHasExited(&self), "仍存活的同一实例不算已退出");
    APProcessSnapshot old = self; old.startedAtSeconds++;
    Require(APProcessSnapshotHasExited(&old), "启动时间不同证明原实例已不在该 PID");
    Require(!APProcessSnapshotHasExited(NULL), "空身份不能证明退出");
    old = self; old.pid = 0;
    Require(!APProcessSnapshotHasExited(&old), "无效 PID 不能证明退出");
    printf("桌宠原生单例与协议回归通过：%u 项断言；未运行真实桌宠、主应用或系统服务。\n", atomic_load(&assertions));
    return 0;
}
