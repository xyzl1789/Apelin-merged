#include "PetControl.h"
#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

// 项目内纯编码及真实本地 socket 夹具。不连接生产端点，不冒充 root 后台身份。
static unsigned checks;
static void Require(bool ok, const char *why) {
    ++checks;
    if (!ok) { fprintf(stderr, "桌宠审批线格式失败：%s（errno=%d）\n", why, errno); exit(1); }
}
static bool Zero(const void *bytes, size_t length) {
    const unsigned char *data = bytes;
    for (size_t i = 0; i < length; ++i) if (data[i]) return false;
    return true;
}
static APPetHUDApprovalResponse Sample(void) {
    APPetHUDApprovalResponse result = {0};
    for (size_t i = 0; i < 16; ++i) result.click.identifier[i] = (uint8_t)(i + 1);
    result.click.sequence = 0x010203040506ULL;
    result.decision = AP_PET_APPROVAL_ANSWER; result.optionMask = 5;
    return result;
}
static void Codec(void) {
    APPetHUDApprovalResponse sample = Sample(), result;
    uint8_t wire[AP_PET_APPROVAL_RESPONSE_BYTES];
    Require(sizeof(wire) == 32, "线上长度固定，不发送本机结构填充");
    Require(APPetApprovalEncodeResponse(&sample, wire, sizeof(wire)), "合法回复编码");
    Require(!memcmp(wire, sample.click.identifier, 16) && wire[18] == 1 && wire[23] == 6 &&
            wire[24] == 0 && wire[27] == 4 && wire[31] == 5, "UUID、序号、决定与选项用明确网络字节序");
    Require(APPetApprovalDecodeResponse(wire, sizeof(wire), &result) &&
            result.click.sequence == sample.click.sequence && result.optionMask == 5 &&
            result.decision == AP_PET_APPROVAL_ANSWER && !memcmp(result.click.identifier, sample.click.identifier, 16),
            "合法回复逐字段往返");
    for (uint32_t decision = 0; decision <= 6; ++decision) {
        for (uint32_t mask = 0; mask <= 31; ++mask) {
            sample.decision = decision; sample.optionMask = mask;
            bool valid = decision >= 1 && decision <= 4 && (decision == 4 ? mask > 0 && mask < 16 : mask == 0);
            memset(wire, 0x5a, sizeof(wire));
            Require(APPetApprovalEncodeResponse(&sample, wire, sizeof(wire)) == valid, "未知决定、空答案和掩码越界编码拒绝");
            if (!valid) Require(Zero(wire, sizeof(wire)), "编码失败不遗留原输出");
            // 手工写入畸形字段，不能只靠编码端拒绝。
            sample = Sample(); Require(APPetApprovalEncodeResponse(&sample, wire, sizeof(wire)), "准备解码负向夹具");
            uint32_t value = htonl(decision); memcpy(wire + 24, &value, 4);
            value = htonl(mask); memcpy(wire + 28, &value, 4);
            memset(&result, 0x5a, sizeof(result));
            Require(APPetApprovalDecodeResponse(wire, sizeof(wire), &result) == valid, "解码独立拒绝未知决定和多余位");
            if (!valid) Require(Zero(&result, sizeof(result)), "解码失败清空包括旧票据在内的全部输出");
        }
    }
    sample = Sample();
    for (size_t length = 0; length <= sizeof(wire) + 1; ++length) {
        if (length == sizeof(wire)) continue;
        memset(&result, 0x5a, sizeof(result));
        Require(!APPetApprovalDecodeResponse(wire, length, &result) && Zero(&result, sizeof(result)), "长度不足或多余字节均拒绝");
    }
    for (unsigned test = 0; test < 3; ++test) {
        sample = Sample();
        if (test == 0) memset(sample.click.identifier, 0, 16);
        if (test == 1) sample.click.sequence = 0;
        if (test == 2) sample.click.sequence = 9007199254740992ULL;
        memset(wire, 0x5a, sizeof(wire));
        Require(!APPetApprovalEncodeResponse(&sample, wire, sizeof(wire)) && Zero(wire, sizeof(wire)), "空票据及非法序号不能编码");
    }
}

typedef struct { int fd; APProcessSnapshot *peer; bool ok, has; APPetHUDApprovalResponse response; } Client;
static void *Pull(void *pointer) {
    Client *client = pointer;
    client->ok = APPetApprovalPullRequest(client->fd, client->peer, &client->response, &client->has);
    return NULL;
}
static bool ReadAll(int fd, void *bytes, size_t length) {
    for (size_t offset = 0; offset < length;) {
        struct pollfd input = {.fd = fd, .events = POLLIN};
        if (poll(&input, 1, 2000) <= 0) return false;
        ssize_t count = recv(fd, (char *)bytes + offset, length - offset, 0);
        if (count < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (count <= 0) return false;
        offset += (size_t)count;
    }
    return true;
}
static void ClientWire(void) {
    for (unsigned test = 0; test < 13; ++test) {
        int sockets[2]; Require(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0, "仅创建本地测试 socket");
        APProcessSnapshot *peer = calloc(1, sizeof(*peer)); Require(peer != NULL, "完整进程快照放堆上");
        Require(APProcessPeerRead(sockets[0], peer), "用真实内核证据核验测试对端");
        Client client = {.fd = sockets[0], .peer = peer}; pthread_t thread;
        Require(pthread_create(&thread, NULL, Pull, &client) == 0, "启动有界拉取线程");
        uint32_t header[4]; Require(ReadAll(sockets[1], header, sizeof(header)), "完整读取拉取请求");
        Require(ntohl(header[0]) == 0x41504844 && ntohl(header[1]) == 1 &&
                ntohl(header[2]) == AP_PET_APPROVAL_PULL && header[3] == 0, "拉取不携带会话、参数或自报权限");
        uint8_t wire[AP_PET_APPROVAL_RESPONSE_BYTES]; APPetHUDApprovalResponse sample = Sample();
        Require(APPetApprovalEncodeResponse(&sample, wire, sizeof(wire)), "准备合法回复");
        uint32_t length = sizeof(wire), operation = AP_PET_APPROVAL_PULL;
        if (test == 1) length = 0;
        if (test == 2) length--;
        if (test == 3) length++;
        if (test == 4) operation = AP_PET_ACTION_PULL;
        if (test == 5) memset(wire, 0, 16);
        if (test == 6) memset(wire + 16, 0, 8);
        if (test == 7) wire[27] = 0;
        if (test == 8) wire[31] = 16;
        if (test == 9) wire[27] = AP_PET_APPROVAL_ONCE;
        header[2] = htonl(operation); header[3] = htonl(length);
        if (test == 10) header[1] = htonl(99);
        if (test == 11) header[0] = 0;
        Require(send(sockets[1], header, sizeof(header), 0) == sizeof(header), "发送固定头夹具");
        if (test != 1 && test != 2 && test != 3 && test != 4 && test != 10 && test != 11) {
            size_t count = test == 12 ? 5 : sizeof(wire);
            Require(send(sockets[1], wire, count, 0) == (ssize_t)count, "发送回复字节或故意截断的片段");
        }
        Require(pthread_join(thread, NULL) == 0, "拉取线程在固定期限内结束");
        Require(client.ok == (test == 0 || test == 1), "客户端拒绝错误长度、版本、操作及畸形决定");
        Require(client.has == (test == 0), "只有完整合法回复才有待执行结果");
        if (test == 0) Require(client.response.optionMask == 5 && client.response.click.sequence == sample.click.sequence, "真实 socket 回复完整保留原字段");
        else Require(Zero(&client.response, sizeof(client.response)), "坏回复绝不泄漏半个旧批准");
        close(sockets[0]); close(sockets[1]); free(peer);
    }
    // 普通应用源即使内核身份真实，也不能通过后台专用接收入口领取审批答案。
    int sockets[2]; Require(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0, "创建拒绝夹具");
    APProcessSnapshot *peer = calloc(1, sizeof(*peer)); Require(peer && APProcessPeerRead(sockets[0], peer), "拒绝前先核验真实应用源");
    uint32_t words[] = {htonl(0x41504844), htonl(1), htonl(AP_PET_APPROVAL_PULL), 0};
    Require(send(sockets[1], words, sizeof(words), 0) == sizeof(words), "发送普通应用源拉取夹具");
    uint32_t operation = 99; size_t length = 99; unsigned char body[32];
    Require(!APPetControlReceiveMessage(sockets[0], peer, &operation, body, sizeof(body), &length) &&
            operation == 0 && length == 0, "普通来源不能继承后台审批权限");
    close(sockets[0]); close(sockets[1]); free(peer);
}
static void PetPluginWire(void) {
    const char request[] = "catalog";
    for (unsigned test = 0; test < 9; test++) {
        int pair[2];
        Require(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, "桌宠插件临时套接字");
        APProcessSnapshot *peer = calloc(1, sizeof(*peer));
        Require(peer && APProcessPeerRead(pair[0], peer), "桌宠插件测试对端的内核凭据");
        uint32_t header[] = {htonl(0x41505054), htonl(2), htonl(2)};
        if (test == 1) header[0] = htonl(0x41504844);
        if (test == 2) header[1] = htonl(1);
        if (test == 3) header[2] = htonl(AP_PET_PLUGIN_MAX_BYTES + 1);
        if (test == 4) header[2] = 0;
        if (test == 5) header[2] = htonl(5);
        if (test == 8) peer->startedAtSeconds++;
        if (test != 7) Require(send(pair[1], header, sizeof(header), 0) == sizeof(header), "写入专用方向头");
        if (test == 0 || test == 6) {
            ssize_t count = test == 0 ? 2 : 1;
            Require(send(pair[1], "{}", (size_t)count, 0) == count, "完整或截断的插件回复");
        }
        char reply[4] = {0}; size_t length = 99;
        bool ok = APPetPluginExchange(pair[0], peer, request, sizeof(request), reply, sizeof(reply), &length, 180);
        Require(ok == (test == 0), "只接受同一对端按时发来的完整回复");
        Require(length == (test ? 0 : 2), "拒绝时不交出半帧");
        if (test == 0) {
            Require(!memcmp(reply, "{}", 2), "完整交付插件响应");
            char sent[sizeof(request)] = {0};
            Require(ReadAll(pair[1], header, sizeof(header)) && ntohl(header[0]) == 0x41505054 &&
                    ntohl(header[1]) == 1 && ntohl(header[2]) == sizeof(request), "请求和回复方向不能相同");
            Require(ReadAll(pair[1], sent, sizeof(sent)) && !memcmp(sent, request, sizeof(sent)), "单次写入请求");
            Require(recv(pair[1], sent, 1, 0) == 0, "收齐后释放写端");
        } else if (test == 8) {
            struct pollfd readable = {.fd = pair[1], .events = POLLIN};
            Require(poll(&readable, 1, 0) == 0, "身份不符时不写入请求");
        }
        close(pair[0]); close(pair[1]); free(peer);
    }
}
int main(void) {
    alarm(20);
    Codec(); ClientWire(); PetPluginWire();
    printf("桌宠审批与插件客户端真实 socket 回归：%u 项断言通过；后台身份真实往返仍需单独验证。\n", checks);
    return 0;
}
