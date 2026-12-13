#pragma once
#include <stdbool.h>
#include <stdint.h>
#include "../ProcessIdentity/ProcessIdentity.h"

// 只提供传输和单例资源，不授予角色权限。调用方须先验证完整内核角色与可信可执行文件。
// 反向通道只领取后台签发的一次性动作 ID／点击序号，或该票据的固定审批决定与四位选项掩码。
// 不传命令、PID、自由文本、会话 ID、设备所有者证据或任意权限字段。
enum { AP_PET_QUERY = 1, AP_PET_STOP = 2, AP_PET_MIRROR = 3, AP_PET_HEARTBEAT = 4,
       AP_PET_ACTION_PULL = 5, AP_PET_ACTION_ACK = 6, AP_PET_APPROVAL_PULL = 7,
       AP_PET_DEADLINE_MS = 800, AP_PET_MIRROR_MAX_BYTES = 65536,
       AP_PET_ACTION_CLICK_BYTES = 24, AP_PET_ACTION_ACK_BYTES = 32,
       AP_PET_APPROVAL_RESPONSE_BYTES = 32 };
enum { AP_PET_ACTION_REQUESTED = 1, AP_PET_ACTION_CONFIRMED = 2,
       AP_PET_ACTION_UNCONFIRMED = 3, AP_PET_ACTION_REJECTED = 4 };
// 此本地结构从不直接上网；线上逐字节编码UUID与网络字节序序号。
typedef struct { uint8_t identifier[16]; uint64_t sequence; } APPetHUDClick;
enum { AP_PET_APPROVAL_DENY = 1, AP_PET_APPROVAL_ONCE = 2,
       AP_PET_APPROVAL_SESSION = 3, AP_PET_APPROVAL_ANSWER = 4 };
// 后台只将决定解释为已持有票据的请求；不把本结构直接序列化。
typedef struct { APPetHUDClick click; uint32_t decision; uint32_t optionMask; } APPetHUDApprovalResponse;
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
// 只连接现有 mobile 插件端点。与窗口端点分开，帧仅在核实各自的对端后传输。
enum { AP_PET_PLUGIN_MAX_BYTES = 16384 };
int APPetPluginConnect(const char *directory);
bool APPetPluginExchange(int fd, const APProcessSnapshot *host, const void *request, size_t size,
                         void *reply, size_t capacity, size_t *length, uint32_t timeoutMS);
bool APPetPluginReceive(int fd, const APDaemonPeerSnapshot *daemon, void *body, size_t capacity, size_t *length);
bool APPetPluginReply(int fd, const APDaemonPeerSnapshot *daemon, const void *body, size_t length);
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
// 每次新建既有端点连接；整次收发共用800ms且完整正文后再次核验内核对端。
bool APPetActionPullRequest(int fd, const APProcessSnapshot *peer, APPetHUDClick *click, bool *hasClick);
bool APPetActionAckRequest(int fd, const APProcessSnapshot *peer, const APPetHUDClick *click, uint32_t outcome);
// 仅认证后台源可领取；NULL表示本次没有点击。只有成功应答后调用方才消费队列。
bool APPetDaemonActionReply(int fd, const APDaemonPeerSnapshot *peer, const APPetHUDClick *click);
bool APPetActionDecodeAck(const void *body, size_t length, APPetHUDClick *click, uint32_t *outcome);
// 独立固定格式；只验证线格式，不授予批准权限。编码／解码失败时清空输出。
bool APPetApprovalEncodeResponse(const APPetHUDApprovalResponse *response, void *body, size_t length);
bool APPetApprovalDecodeResponse(const void *body, size_t length, APPetHUDApprovalResponse *response);
bool APPetApprovalPullRequest(int fd, const APProcessSnapshot *peer, APPetHUDApprovalResponse *response, bool *hasResponse);
bool APPetDaemonApprovalReply(int fd, const APDaemonPeerSnapshot *peer, const APPetHUDApprovalResponse *response);
#ifdef __cplusplus
}
#endif
