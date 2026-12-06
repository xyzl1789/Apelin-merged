#pragma once
#include <stdbool.h>
#include <stdint.h>
#include "../ProcessIdentity/ProcessIdentity.h"

// 只提供传输和单例资源，不授予角色权限。调用方须先验证完整内核角色与可信可执行文件。
// 协议仅查询、退出或推送只读展示镜像；没有审批、脚本或任意命令操作码。
enum { AP_PET_QUERY = 1, AP_PET_STOP = 2, AP_PET_MIRROR = 3, AP_PET_HEARTBEAT = 4,
       AP_PET_DEADLINE_MS = 800, AP_PET_MIRROR_MAX_BYTES = 65536 };
typedef struct {
    int directoryFD, lockFD, socketFD;
    uint64_t directoryDevice, directoryInode;
    uint32_t ownerUID;
    char directory[4096];
    char socketPath[104];
} APPetEndpoint;

#ifdef __cplusplus
extern "C" {
#endif
void APPetEndpointInitialize(APPetEndpoint *endpoint);
// directory 已有的父目录必须存在。最终目录不允许符号链接，所有者为当前用户且权限为 0700。
// 测试可传项目内相对目录；生产传系统短临时目录，不持久化解析后的 bootstrap 路径。
bool APPetEndpointOpen(APPetEndpoint *endpoint, const char *directory, bool create);
// root 宿主只能连接既有 mobile 目录；不能用此函数创建、改所有权或取得 HUD 单例锁。
bool APPetEndpointOpenMobile(APPetEndpoint *endpoint, const char *directory);
bool APPetEndpointListen(APPetEndpoint *endpoint);
int APPetEndpointConnect(APPetEndpoint *endpoint);
int APPetEndpointAccept(APPetEndpoint *endpoint);
void APPetEndpointClose(APPetEndpoint *endpoint);

// 每个连接只有一问一答，固定 16 字节、版本 1、保留位为零、总时限有界。
// 所有读写前及解码前都重新核对该 socket 的内核对端；不以同 UID 降级。
// 服务端在同一 800 ms 应答期限内等待客户端释放写端，才可安全关闭已认证端点。
// 请求函数在完整核验应答与内核身份后半关闭写端；每个 FD 仍只允许一问一答。
bool APPetControlRequest(int fd, const APProcessSnapshot *peer, uint32_t operation, bool *ready);
// 只续当前已接纳镜像的短租约，不发送或恢复任何快照正文。
bool APPetHeartbeatRequest(int fd, const APProcessSnapshot *peer);
bool APPetControlReceive(int fd, const APProcessSnapshot *peer, uint32_t *operation);
bool APPetControlReply(int fd, const APProcessSnapshot *peer, uint32_t operation, bool ready);
// mirror 的 header 第四项是正文长度；查询/停止仍须为零。长度核对后才接收，整包共用总时限。
bool APPetControlReceiveMessage(int fd, const APProcessSnapshot *peer, uint32_t *operation,
                               void *body, size_t capacity, size_t *length);
bool APPetMirrorRequest(int fd, const APProcessSnapshot *peer, const void *body, size_t length);
// 仅 HUD 接收后台展示源时使用；每个读写点仍以后台审计代次重新认证，没有通用校验回调。
bool APPetDaemonReceiveMessage(int fd, const APDaemonPeerSnapshot *peer, uint32_t *operation,
                              void *body, size_t capacity, size_t *length);
bool APPetDaemonReply(int fd, const APDaemonPeerSnapshot *peer, uint32_t operation, bool ready);
#ifdef __cplusplus
}
#endif
