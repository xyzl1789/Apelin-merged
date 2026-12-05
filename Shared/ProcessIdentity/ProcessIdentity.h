#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

// 仅本机 ABI，不作为 socket 报文；绝不发送指针、路径或这些结构的原始内存。
// 参数长度和数量有硬上限；读不到全部参数时拒绝，不能按进程名猜角色。
enum { AP_PROCESS_MAX_ARGUMENTS = 64, AP_PROCESS_ARGUMENT_BYTES = 32768, AP_PROCESS_PATH_BYTES = 4096 };

typedef struct {
    uint32_t count;
    uint32_t used;
    uint32_t offsets[AP_PROCESS_MAX_ARGUMENTS];
    char bytes[AP_PROCESS_ARGUMENT_BYTES];
} APProcessArguments;

typedef struct {
    int32_t pid;
    uint32_t effectiveUID, effectiveGID, realUID, realGID, savedUID, savedGID;
    uint64_t startedAtSeconds;
    uint32_t startedAtMicroseconds;
    uint64_t executableDevice, executableInode;
    uint32_t executableOwner, executableMode;
    char executable[AP_PROCESS_PATH_BYTES];
    APProcessArguments arguments;
} APProcessSnapshot;

// Swift 只投影这份小型标量，绝不通过 pointee 读取大型导入结构的值访问器。
typedef struct {
    int32_t pid;
    uint32_t argumentCount;
    uint64_t startedAtSeconds;
    uint32_t startedAtMicroseconds;
} APProcessSnapshotFields;

#ifdef __cplusplus
extern "C" {
#endif

// 解码 KERN_PROCARGS2 的 argc、内核执行路径、补齐 NUL、argv 区域；不读取或保存环境变量。
// 失败先清空输出，避免调用者使用上次成功的快照。
bool APProcessArgumentsDecode(const void *bytes, size_t length, APProcessArguments *output);
const char *APProcessArgument(const APProcessSnapshot *snapshot, uint32_t index);
const char *APProcessExecutable(const APProcessSnapshot *snapshot);
// 仅投影已经建立的内核证据；不是另一条身份构造或认证入口。
bool APProcessSnapshotGetFields(const APProcessSnapshot *snapshot, APProcessSnapshotFields *output);

// 从内核读取启动时间、全部六个 UID/GID、规范化路径和真实 argv，前后复核身份。
// argv[0] 须为规范化后匹配内核执行路径的绝对路径；空值或伪造值拒绝。
// 不枚举进程，不发信号，不启动进程；PID 0、1 或不完整读取一律拒绝。
bool APProcessSnapshotRead(pid_t pid, APProcessSnapshot *output);
// 审计 token 必须来自内核（XPC 对端或 socket），不是报文中的用户字段。
// 校验 PID 代次、凭据与路径；缺失 SPI 时失败关闭。固定长度并允许未对齐的输入。
bool APProcessSnapshotReadForAuditToken(const void *tokenBytes, size_t length, APProcessSnapshot *output);
bool APProcessSnapshotEqual(const APProcessSnapshot *left, const APProcessSnapshot *right);
bool APProcessSnapshotIsMobile(const APProcessSnapshot *snapshot);
bool APProcessSnapshotHasTrustedExecutable(const APProcessSnapshot *snapshot);
// 仅 PID 已不存在或内核启动时间已变化时证明原实例退出；权限/读取错误不等于退出。
bool APProcessSnapshotHasExited(const APProcessSnapshot *snapshot);

// 必须在任何 recv/报文解码前调用。只接受已连接的 AF_UNIX/SOCK_STREAM。
// LOCAL_PEERTOKEN + LOCAL_PEERPID 来自内核；proc_pidpath_audittoken 同时校验 PID 代次，
// 再与当前完整快照核对。接口缺失或查询失败一律拒绝，不回退到同 UID 或同路径。
bool APProcessPeerRead(int socketFD, APProcessSnapshot *output);
bool APProcessPeerMatches(int socketFD, const APProcessSnapshot *expected);

#ifdef __cplusplus
}
#endif
