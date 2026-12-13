#include "PetControl.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

static bool Refuse(int error) { errno = error; return false; }
static int64_t Milliseconds(void) {
    struct timespec value = {0};
    if (clock_gettime(CLOCK_MONOTONIC, &value)) return -1;
    return (int64_t)value.tv_sec * 1000 + value.tv_nsec / 1000000;
}
static bool Wait(int fd, short events, int64_t deadline) {
    for (;;) {
        int64_t now = Milliseconds();
        if (now < 0 || now >= deadline) return Refuse(ETIMEDOUT);
        struct pollfd item = {.fd = fd, .events = events};
        int result = poll(&item, 1, (int)(deadline - now));
        if (result < 0 && errno == EINTR) continue;
        if (!result) return Refuse(ETIMEDOUT);
        if (result < 0) return false;
        if (item.revents & events) return true;
        return Refuse(ECONNRESET);
    }
}
static bool Prepare(int fd) {
    int flags = fcntl(fd, F_GETFL);
    int yes = 1;
    return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0
        && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
        && setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes)) == 0;
}
static bool DirectoryMatches(const APPetEndpoint *e) {
    struct stat held, named;
    return e && e->directoryFD >= 0 && fstat(e->directoryFD, &held) == 0
        && lstat(e->directory, &named) == 0 && S_ISDIR(named.st_mode)
        && named.st_uid == e->ownerUID && (named.st_mode & 07777) == 0700
        && named.st_dev == held.st_dev && named.st_ino == held.st_ino
        && (uint64_t)held.st_dev == e->directoryDevice && held.st_ino == e->directoryInode;
}
void APPetEndpointInitialize(APPetEndpoint *e) {
    if (!e) return;
    memset(e, 0, sizeof(*e));
    e->directoryFD = e->lockFD = e->socketFD = -1;
}
void APPetEndpointClose(APPetEndpoint *e) {
    if (!e) return;
    if (e->socketFD >= 0) close(e->socketFD);
    if (e->lockFD >= 0) close(e->lockFD);
    if (e->directoryFD >= 0) close(e->directoryFD);
    // 保留端点名字；只能由下一次持有单例锁的监听者回收。旧关闭回调不能删除新端点。
    APPetEndpointInitialize(e);
}
// 生产目录均为绝对路径，相对目录供隔离的旧版传输夹具使用。
static const char *SocketName(const char *directory) {
    return directory[0] == '/' ? "pet-hud.sock" : "control.sock";
}
static const char *LockName(const APPetEndpoint *e) {
    return e->directory[0] == '/' ? "pet-hud.lock" : "singleton.lock";
}
static bool EndpointOpen(APPetEndpoint *e, const char *directory, bool create, uid_t owner) {
    if (!e || !directory || !*directory || strlen(directory) >= sizeof(e->directory)) return Refuse(EINVAL);
    APPetEndpointInitialize(e);
    e->ownerUID = owner;
    // sockaddr_un 的路径保留输入拼写，允许项目内相对测试路径；所有权限判断先 realpath。
    int length = snprintf(e->socketPath, sizeof(e->socketPath), "%s/%s", directory, SocketName(directory));
    if (length < 0 || (size_t)length >= sizeof(e->socketPath)) return Refuse(ENAMETOOLONG);
    char canonical[PATH_MAX];
    if (!realpath(directory, canonical)) {
        if (!create || errno != ENOENT) return false;
        // 一次只建立最后一级，不创建或改权限于已有的父级。
        char parent[PATH_MAX];
        if (strlen(directory) >= sizeof(parent)) return Refuse(ENAMETOOLONG);
        strlcpy(parent, directory, sizeof(parent));
        char *slash = strrchr(parent, '/');
        if (slash) { if (slash == parent) slash[1] = 0; else *slash = 0; }
        else strlcpy(parent, ".", sizeof(parent));
        char resolvedParent[PATH_MAX];
        if (!realpath(parent, resolvedParent)) return false;
        if (mkdir(directory, 0700) && errno != EEXIST) return false;
        if (!realpath(directory, canonical)) return false;
    }
    struct stat named, held;
    if (lstat(directory, &named) || !S_ISDIR(named.st_mode) || named.st_uid != owner
        || (named.st_mode & 07777) != 0700) return Refuse(EACCES);
    int fd = open(canonical, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return false;
    if (fstat(fd, &held) || held.st_dev != named.st_dev || held.st_ino != named.st_ino) {
        close(fd); return Refuse(ESTALE);
    }
    e->directoryFD = fd;
    e->directoryDevice = (uint64_t)held.st_dev; e->directoryInode = held.st_ino;
    strlcpy(e->directory, directory, sizeof(e->directory));
    if (!DirectoryMatches(e)) { APPetEndpointClose(e); return Refuse(ESTALE); }
    return true;
}
bool APPetEndpointOpen(APPetEndpoint *e, const char *directory, bool create) {
    return EndpointOpen(e, directory, create, getuid());
}
bool APPetEndpointOpenMobile(APPetEndpoint *e, const char *directory) {
    if (getuid() != 0 || geteuid() != 0) return Refuse(EACCES);
    return EndpointOpen(e, directory, false, 501);
}
static bool LockMatches(const APPetEndpoint *e) {
    struct stat held, named;
    return DirectoryMatches(e) && e->lockFD >= 0 && fstat(e->lockFD, &held) == 0
        && fstatat(e->directoryFD, LockName(e), &named, AT_SYMLINK_NOFOLLOW) == 0
        && S_ISREG(held.st_mode) && S_ISREG(named.st_mode) && held.st_uid == getuid()
        && (held.st_mode & 07777) == 0600 && held.st_nlink == 1
        && named.st_dev == held.st_dev && named.st_ino == held.st_ino;
}
static bool Address(const APPetEndpoint *e, struct sockaddr_un *address) {
    if (!DirectoryMatches(e)) return Refuse(ESTALE);
    memset(address, 0, sizeof(*address));
    address->sun_family = AF_UNIX;
    if (strlcpy(address->sun_path, e->socketPath, sizeof(address->sun_path)) >= sizeof(address->sun_path)) return Refuse(ENAMETOOLONG);
    address->sun_len = (uint8_t)(offsetof(struct sockaddr_un, sun_path) + strlen(address->sun_path) + 1);
    return true;
}
bool APPetEndpointListen(APPetEndpoint *e) {
    if (!e || e->ownerUID != getuid() || e->lockFD >= 0 || e->socketFD >= 0 || !DirectoryMatches(e)) return Refuse(EINVAL);
    e->lockFD = openat(e->directoryFD, LockName(e), O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (!LockMatches(e)) return Refuse(EACCES);
    if (flock(e->lockFD, LOCK_EX | LOCK_NB)) return false;
    // 只有持锁者可以回收上次崩溃留下的 socket；普通文件和链接一律保持原样并拒绝。
    struct stat old;
    if (!fstatat(e->directoryFD, SocketName(e->directory), &old, AT_SYMLINK_NOFOLLOW)) {
        if (!S_ISSOCK(old.st_mode) || old.st_uid != getuid() || (old.st_mode & 07777) != 0600) return Refuse(EACCES);
        if (!LockMatches(e) || unlinkat(e->directoryFD, SocketName(e->directory), 0)) return false;
    } else if (errno != ENOENT) return false;
    struct sockaddr_un address;
    if (!Address(e, &address)) return false;
    e->socketFD = socket(AF_UNIX, SOCK_STREAM, 0);
    if (e->socketFD < 0 || !Prepare(e->socketFD)) return false;
    if (bind(e->socketFD, (struct sockaddr *)&address, address.sun_len)) return false;
    if (!LockMatches(e) || fchmodat(e->directoryFD, SocketName(e->directory), 0600, AT_SYMLINK_NOFOLLOW)) return false;
    return listen(e->socketFD, 4) == 0;
}
static int ConnectNamed(APPetEndpoint *e, const char *name) {
    struct sockaddr_un address;
    if (!e || !Address(e, &address)) return -1;
    int length = snprintf(address.sun_path, sizeof(address.sun_path), "%s/%s", e->directory, name);
    if (length < 0 || (size_t)length >= sizeof(address.sun_path)) { errno = ENAMETOOLONG; return -1; }
    address.sun_len = (uint8_t)(offsetof(struct sockaddr_un, sun_path) + length + 1);
    struct stat named;
    if (fstatat(e->directoryFD, name, &named, AT_SYMLINK_NOFOLLOW)) return -1;
    if (!S_ISSOCK(named.st_mode) || named.st_uid != e->ownerUID || (named.st_mode & 07777) != 0600) { errno = EACCES; return -1; }
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (!Prepare(fd)) { int error = errno; close(fd); errno = error; return -1; }
    int result = connect(fd, (struct sockaddr *)&address, address.sun_len);
    if (result && errno == EINPROGRESS && Wait(fd, POLLOUT, Milliseconds() + AP_PET_DEADLINE_MS)) {
        int error = 0; socklen_t size = sizeof(error);
        if (!getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) && size == sizeof(error)) {
            errno = error; result = error ? -1 : 0;
        }
    }
    if (result || !DirectoryMatches(e)) { int error = result ? errno : ESTALE; close(fd); errno = error; return -1; }
    return fd; // 不读取任何字节，调用方先用内核证据验证角色。
}
int APPetEndpointConnect(APPetEndpoint *e) {
    return e ? ConnectNamed(e, SocketName(e->directory)) : -1;
}
int APPetPluginConnect(const char *directory) {
    APPetEndpoint endpoint;
    if (!APPetEndpointOpenMobile(&endpoint, directory)) return -1;
    int fd = ConnectNamed(&endpoint, "plugin-host.sock"), error = errno;
    APPetEndpointClose(&endpoint);
    errno = error;
    return fd;
}
int APPetEndpointAccept(APPetEndpoint *e) {
    if (!e || e->socketFD < 0 || !LockMatches(e)) { errno = ESTALE; return -1; }
    int fd = accept(e->socketFD, NULL, NULL);
    if (fd >= 0 && !Prepare(fd)) { int error = errno; close(fd); errno = error; return -1; }
    return fd;
}

// 显式网络字节序的四个整数；不发送本机结构、指针或进程证据。
static bool Transfer(int fd, void *bytes, size_t length, bool writing, int64_t deadline) {
    size_t offset = 0;
    while (offset < length) {
        if (!Wait(fd, writing ? POLLOUT : POLLIN, deadline)) return false;
        ssize_t count = writing ? send(fd, (char *)bytes + offset, length - offset, 0)
                                : recv(fd, (char *)bytes + offset, length - offset, 0);
        if (count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        if (count <= 0) return Refuse(ECONNRESET);
        offset += (size_t)count;
    }
    return true;
}
static bool MatchPeer(int fd, const APProcessSnapshot *peer, const APDaemonPeerSnapshot *daemon) {
    if (!!peer == !!daemon) return Refuse(EINVAL);
    return daemon ? APDaemonPeerMatches(fd, daemon) : APProcessPeerMatches(fd, peer);
}
static bool ReadVerifiedFrame(int fd, const APProcessSnapshot *peer, const APDaemonPeerSnapshot *daemon,
                              uint32_t words[4], int64_t deadline) {
    if (!MatchPeer(fd, peer, daemon)) return Refuse(EACCES);
    if (!Prepare(fd) || !Transfer(fd, words, 16, false, deadline)) return false;
    // 在解释操作码之前再次取证，拒绝退出、exec、凭据或角色变化后的旧连接。
    if (!MatchPeer(fd, peer, daemon)) return Refuse(ESTALE);
    for (size_t index = 0; index < 4; ++index) words[index] = ntohl(words[index]);
    if (words[0] != 0x41504844 || words[1] != 1 ||
        (words[2] != AP_PET_QUERY && words[2] != AP_PET_STOP &&
         words[2] != AP_PET_MIRROR && words[2] != AP_PET_HEARTBEAT &&
         words[2] != AP_PET_ACTION_PULL && words[2] != AP_PET_ACTION_ACK &&
         words[2] != AP_PET_APPROVAL_PULL)) return Refuse(EPROTO);
    return true;
}
static bool WriteVerifiedFrame(int fd, const APProcessSnapshot *peer, const APDaemonPeerSnapshot *daemon,
                               uint32_t operation, uint32_t value, int64_t deadline) {
    if (operation != AP_PET_QUERY && operation != AP_PET_STOP &&
        operation != AP_PET_MIRROR && operation != AP_PET_HEARTBEAT &&
        operation != AP_PET_ACTION_PULL && operation != AP_PET_ACTION_ACK &&
        operation != AP_PET_APPROVAL_PULL) return Refuse(EINVAL);
    if (!MatchPeer(fd, peer, daemon)) return Refuse(EACCES);
    uint32_t words[] = {htonl(0x41504844), htonl(1), htonl(operation), htonl(value)};
    return Prepare(fd) && Transfer(fd, words, sizeof(words), true, deadline);
}
static bool ReadFrame(int fd, const APProcessSnapshot *peer, uint32_t words[4], int64_t deadline) {
    return ReadVerifiedFrame(fd, peer, NULL, words, deadline);
}
static bool WriteFrame(int fd, const APProcessSnapshot *peer, uint32_t operation, uint32_t value, int64_t deadline) {
    return WriteVerifiedFrame(fd, peer, NULL, operation, value, deadline);
}
bool APPetControlReceive(int fd, const APProcessSnapshot *peer, uint32_t *operation) {
    if (!operation) return Refuse(EINVAL);
    *operation = 0;
    uint32_t words[4] = {0};
    if (!ReadFrame(fd, peer, words, Milliseconds() + AP_PET_DEADLINE_MS)) return false;
    if (words[3] || (words[2] != AP_PET_QUERY && words[2] != AP_PET_STOP && words[2] != AP_PET_HEARTBEAT)) return Refuse(EPROTO);
    *operation = words[2]; return true;
}
// 应答后保持服务端端点，直到客户端完成最终内核身份复核并半关闭写端。
// Darwin 在对端立即 close 后可能撤回 LOCAL_PEERTOKEN；不能靠省略复核或固定延时规避。
// 这里只等 EOF，不解释第二条报文；额外字节和不释放写端都在同一应答期限内拒绝。
static bool WaitForPeerRelease(int fd, int64_t deadline) {
    for (;;) {
        if (!Wait(fd, POLLIN, deadline)) return false;
        unsigned char extra = 0;
        ssize_t count = recv(fd, &extra, sizeof(extra), 0);
        if (count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        if (count < 0) return false;
        return count == 0 ? true : Refuse(EPROTO);
    }
}
// 专用帧与主应用 RPC、窗口控制帧互不兼容。长度和方向字段在复核对端后才解释。
static bool PluginFrame(int fd, const APProcessSnapshot *host, const APDaemonPeerSnapshot *daemon,
                        void *body, size_t size, size_t *received, int64_t deadline) {
    bool writing = received == NULL;
    if (received) *received = 0;
    if (!body || !size || (writing && size > AP_PET_PLUGIN_MAX_BYTES)) return Refuse(EMSGSIZE);
    if (!MatchPeer(fd, host, daemon) || !Prepare(fd)) return false;
    uint32_t direction = (writing == (host != NULL)) ? 1 : 2;
    uint32_t words[] = {htonl(0x41505054), htonl(direction), htonl((uint32_t)size)};
    if (!Transfer(fd, words, sizeof(words), writing, deadline) || !MatchPeer(fd, host, daemon)) return false;
    if (ntohl(words[0]) != 0x41505054 || ntohl(words[1]) != direction) return Refuse(EPROTO);
    size_t count = ntohl(words[2]);
    if (!count || count > AP_PET_PLUGIN_MAX_BYTES || count > size) return Refuse(EMSGSIZE);
    if (!Transfer(fd, body, count, writing, deadline)) return false;
    if (!writing) {
        if (!MatchPeer(fd, host, daemon)) return Refuse(ESTALE);
        *received = count;
    }
    return true;
}
bool APPetPluginExchange(int fd, const APProcessSnapshot *host, const void *request, size_t size,
                         void *reply, size_t capacity, size_t *length, uint32_t timeoutMS) {
    if (!length) return Refuse(EINVAL);
    *length = 0;
    if (!timeoutMS || timeoutMS > 6000 || !reply || !capacity) return Refuse(EINVAL);
    int64_t deadline = Milliseconds() + timeoutMS;
    if (!PluginFrame(fd, host, NULL, (void *)request, size, NULL, deadline) ||
        !PluginFrame(fd, host, NULL, reply, capacity, length, deadline)) return false;
    return shutdown(fd, SHUT_WR) == 0;
}
bool APPetPluginReceive(int fd, const APDaemonPeerSnapshot *daemon, void *body, size_t capacity, size_t *length) {
    if (!length) return Refuse(EINVAL);
    return PluginFrame(fd, NULL, daemon, body, capacity, length, Milliseconds() + AP_PET_DEADLINE_MS);
}
bool APPetPluginReply(int fd, const APDaemonPeerSnapshot *daemon, const void *body, size_t length) {
    int64_t deadline = Milliseconds() + AP_PET_DEADLINE_MS;
    return PluginFrame(fd, NULL, daemon, (void *)body, length, NULL, deadline) && WaitForPeerRelease(fd, deadline);
}

bool APPetControlReply(int fd, const APProcessSnapshot *peer, uint32_t operation, bool ready) {
    int64_t deadline = Milliseconds() + AP_PET_DEADLINE_MS;
    return WriteFrame(fd, peer, operation, ready ? 1 : 0, deadline) && WaitForPeerRelease(fd, deadline);
}
bool APPetControlRequest(int fd, const APProcessSnapshot *peer, uint32_t operation, bool *ready) {
    if (!ready || (operation != AP_PET_QUERY && operation != AP_PET_STOP)) return Refuse(EINVAL);
    *ready = false;
    int64_t deadline = Milliseconds() + AP_PET_DEADLINE_MS;
    uint32_t words[4] = {0};
    if (!WriteFrame(fd, peer, operation, 0, deadline) || !ReadFrame(fd, peer, words, deadline)) return false;
    if (words[2] != operation || words[3] > 1) return Refuse(EPROTO);
    if (shutdown(fd, SHUT_WR)) return false; // 最终 ReadFrame 身份复核完成后才释放对端。
    *ready = words[3] != 0; return true;
}
static bool ReceiveMessage(int fd, const APProcessSnapshot *peer, const APDaemonPeerSnapshot *daemon,
                           uint32_t *operation, void *body, size_t capacity, size_t *length) {
    if (!operation || !length) return Refuse(EINVAL);
    *operation = 0; *length = 0;
    int64_t deadline = Milliseconds() + AP_PET_DEADLINE_MS;
    uint32_t words[4] = {0};
    if (!ReadVerifiedFrame(fd, peer, daemon, words, deadline)) return false;
    if (words[2] == AP_PET_MIRROR || words[2] == AP_PET_ACTION_ACK) {
        size_t count = words[3];
        if (words[2] == AP_PET_ACTION_ACK && (!daemon || count != AP_PET_ACTION_ACK_BYTES)) return Refuse(EPROTO);
        if (!body || count == 0 || count > AP_PET_MIRROR_MAX_BYTES || count > capacity) return Refuse(EMSGSIZE);
        if (!MatchPeer(fd, peer, daemon) || !Transfer(fd, body, count, false, deadline)) return false;
        if (!MatchPeer(fd, peer, daemon)) return Refuse(ESTALE);
        *length = count;
    } else if (words[3] || ((words[2] == AP_PET_ACTION_PULL || words[2] == AP_PET_APPROVAL_PULL) && !daemon)) return Refuse(EPROTO);
    *operation = words[2];
    return true;
}
bool APPetControlReceiveMessage(int fd, const APProcessSnapshot *peer, uint32_t *operation,
                               void *body, size_t capacity, size_t *length) {
    return ReceiveMessage(fd, peer, NULL, operation, body, capacity, length);
}
bool APPetDaemonReceiveMessage(int fd, const APDaemonPeerSnapshot *peer, uint32_t *operation,
                              void *body, size_t capacity, size_t *length) {
    return ReceiveMessage(fd, NULL, peer, operation, body, capacity, length);
}
bool APPetDaemonReply(int fd, const APDaemonPeerSnapshot *peer, uint32_t operation, bool ready) {
    int64_t deadline = Milliseconds() + AP_PET_DEADLINE_MS;
    return WriteVerifiedFrame(fd, NULL, peer, operation, ready ? 1 : 0, deadline) && WaitForPeerRelease(fd, deadline);
}
bool APPetHeartbeatRequest(int fd, const APProcessSnapshot *peer) {
    int64_t deadline = Milliseconds() + AP_PET_DEADLINE_MS;
    uint32_t words[4] = {0};
    if (!WriteFrame(fd, peer, AP_PET_HEARTBEAT, 0, deadline) || !ReadFrame(fd, peer, words, deadline)) return false;
    if (words[2] != AP_PET_HEARTBEAT || words[3] > 1) return Refuse(EPROTO);
    if (shutdown(fd, SHUT_WR)) return false;
    return words[3] != 0;
}

bool APPetMirrorRequest(int fd, const APProcessSnapshot *peer, const void *body, size_t length) {
    if (!body || !length || length > AP_PET_MIRROR_MAX_BYTES) return Refuse(EMSGSIZE);
    int64_t deadline = Milliseconds() + AP_PET_DEADLINE_MS;
    if (!WriteFrame(fd, peer, AP_PET_MIRROR, (uint32_t)length, deadline) ||
        !APProcessPeerMatches(fd, peer) || !Transfer(fd, (void *)body, length, true, deadline)) return false;
    uint32_t words[4] = {0};
    if (!ReadFrame(fd, peer, words, deadline) || words[2] != AP_PET_MIRROR || words[3] > 1) return Refuse(EPROTO);
    if (shutdown(fd, SHUT_WR)) return false;
    return words[3] ? true : Refuse(EPROTO);
}

static bool ValidClick(const APPetHUDClick *click) {
    if (!click || !click->sequence || click->sequence > 9007199254740991ULL) return false;
    uint8_t combined = 0;
    for (size_t i = 0; i < 16; ++i) combined |= click->identifier[i];
    return combined != 0;
}
static void EncodeClick(const APPetHUDClick *click, uint8_t bytes[24]) {
    memcpy(bytes, click->identifier, 16);
    for (size_t i = 0; i < 8; ++i) bytes[16 + i] = (uint8_t)(click->sequence >> (56 - i * 8));
}
static bool DecodeClick(const uint8_t bytes[24], APPetHUDClick *click) {
    APPetHUDClick value = {0};
    memcpy(value.identifier, bytes, 16);
    for (size_t i = 0; i < 8; ++i) value.sequence = (value.sequence << 8) | bytes[16 + i];
    if (!ValidClick(&value)) return Refuse(EPROTO);
    *click = value; return true;
}
bool APPetActionDecodeAck(const void *body, size_t length, APPetHUDClick *click, uint32_t *outcome) {
    if (!body || length != AP_PET_ACTION_ACK_BYTES || !click || !outcome) return Refuse(EINVAL);
    memset(click, 0, sizeof(*click)); *outcome = 0;
    const uint8_t *bytes = body;
    uint32_t value = 0, reserved = 0;
    memcpy(&value, bytes + 24, 4); memcpy(&reserved, bytes + 28, 4); value = ntohl(value);
    if (reserved || value < AP_PET_ACTION_REQUESTED || value > AP_PET_ACTION_REJECTED || !DecodeClick(bytes, click)) return Refuse(EPROTO);
    *outcome = value; return true;
}
bool APPetActionPullRequest(int fd, const APProcessSnapshot *peer, APPetHUDClick *click, bool *hasClick) {
    if (!click || !hasClick) return Refuse(EINVAL);
    memset(click, 0, sizeof(*click)); *hasClick = false;
    int64_t deadline = Milliseconds() + AP_PET_DEADLINE_MS;
    uint32_t words[4] = {0}; uint8_t bytes[AP_PET_ACTION_CLICK_BYTES] = {0};
    if (!WriteFrame(fd, peer, AP_PET_ACTION_PULL, 0, deadline) || !ReadFrame(fd, peer, words, deadline)) return false;
    if (words[2] != AP_PET_ACTION_PULL || (words[3] != 0 && words[3] != sizeof(bytes))) return Refuse(EPROTO);
    if (words[3] && (!APProcessPeerMatches(fd, peer) || !Transfer(fd, bytes, sizeof(bytes), false, deadline))) return false;
    // 正文读完后最后一次内核复核，不能将header核验当作正文的执行许可。
    if (!APProcessPeerMatches(fd, peer)) return Refuse(ESTALE);
    APPetHUDClick value = {0};
    if (words[3] && !DecodeClick(bytes, &value)) return false;
    if (shutdown(fd, SHUT_WR)) return false;
    *click = value; *hasClick = words[3] != 0; return true;
}
bool APPetDaemonActionReply(int fd, const APDaemonPeerSnapshot *peer, const APPetHUDClick *click) {
    if (click && !ValidClick(click)) return Refuse(EINVAL);
    int64_t deadline = Milliseconds() + AP_PET_DEADLINE_MS;
    uint8_t bytes[AP_PET_ACTION_CLICK_BYTES] = {0};
    if (click) EncodeClick(click, bytes);
    if (!WriteVerifiedFrame(fd, NULL, peer, AP_PET_ACTION_PULL, click ? sizeof(bytes) : 0, deadline)) return false;
    if (click && (!APDaemonPeerMatches(fd, peer) || !Transfer(fd, bytes, sizeof(bytes), true, deadline))) return false;
    if (!APDaemonPeerMatches(fd, peer)) return Refuse(ESTALE);
    return WaitForPeerRelease(fd, deadline);
}
bool APPetApprovalEncodeResponse(const APPetHUDApprovalResponse *response, void *body, size_t length) {
    if (!body || length != AP_PET_APPROVAL_RESPONSE_BYTES) return Refuse(EINVAL);
    memset(body, 0, length);
    if (!response || !ValidClick(&response->click) ||
        response->decision < AP_PET_APPROVAL_DENY || response->decision > AP_PET_APPROVAL_ANSWER ||
        (response->decision == AP_PET_APPROVAL_ANSWER
            ? response->optionMask == 0 || response->optionMask > 15
            : response->optionMask != 0)) return Refuse(EINVAL);
    uint8_t *bytes = body;
    EncodeClick(&response->click, bytes);
    uint32_t decision = htonl(response->decision), mask = htonl(response->optionMask);
    memcpy(bytes + 24, &decision, 4); memcpy(bytes + 28, &mask, 4);
    return true;
}
bool APPetApprovalDecodeResponse(const void *body, size_t length, APPetHUDApprovalResponse *response) {
    if (!response) return Refuse(EINVAL);
    memset(response, 0, sizeof(*response));
    if (!body || length != AP_PET_APPROVAL_RESPONSE_BYTES) return Refuse(EINVAL);
    const uint8_t *bytes = body;
    APPetHUDApprovalResponse value = {0};
    uint32_t decision = 0, mask = 0;
    memcpy(&decision, bytes + 24, 4); memcpy(&mask, bytes + 28, 4);
    value.decision = ntohl(decision); value.optionMask = ntohl(mask);
    if (!DecodeClick(bytes, &value.click) ||
        value.decision < AP_PET_APPROVAL_DENY || value.decision > AP_PET_APPROVAL_ANSWER ||
        (value.decision == AP_PET_APPROVAL_ANSWER
            ? value.optionMask == 0 || value.optionMask > 15
            : value.optionMask != 0)) return Refuse(EPROTO);
    *response = value;
    return true;
}
bool APPetApprovalPullRequest(int fd, const APProcessSnapshot *peer, APPetHUDApprovalResponse *response, bool *hasResponse) {
    if (!response || !hasResponse) return Refuse(EINVAL);
    memset(response, 0, sizeof(*response)); *hasResponse = false;
    int64_t deadline = Milliseconds() + AP_PET_DEADLINE_MS;
    uint32_t words[4] = {0}; uint8_t bytes[AP_PET_APPROVAL_RESPONSE_BYTES] = {0};
    if (!WriteFrame(fd, peer, AP_PET_APPROVAL_PULL, 0, deadline) || !ReadFrame(fd, peer, words, deadline)) return false;
    if (words[2] != AP_PET_APPROVAL_PULL || (words[3] != 0 && words[3] != sizeof(bytes))) return Refuse(EPROTO);
    if (words[3] && (!APProcessPeerMatches(fd, peer) || !Transfer(fd, bytes, sizeof(bytes), false, deadline))) return false;
    if (!APProcessPeerMatches(fd, peer)) return Refuse(ESTALE);
    APPetHUDApprovalResponse value = {0};
    if (words[3] && !APPetApprovalDecodeResponse(bytes, sizeof(bytes), &value)) return false;
    if (shutdown(fd, SHUT_WR)) return false;
    *response = value; *hasResponse = words[3] != 0;
    return true;
}
bool APPetDaemonApprovalReply(int fd, const APDaemonPeerSnapshot *peer, const APPetHUDApprovalResponse *response) {
    uint8_t bytes[AP_PET_APPROVAL_RESPONSE_BYTES] = {0};
    if (response && !APPetApprovalEncodeResponse(response, bytes, sizeof(bytes))) return false;
    int64_t deadline = Milliseconds() + AP_PET_DEADLINE_MS;
    if (!WriteVerifiedFrame(fd, NULL, peer, AP_PET_APPROVAL_PULL, response ? sizeof(bytes) : 0, deadline)) return false;
    if (response && (!APDaemonPeerMatches(fd, peer) || !Transfer(fd, bytes, sizeof(bytes), true, deadline))) return false;
    if (!APDaemonPeerMatches(fd, peer)) return Refuse(ESTALE);
    return WaitForPeerRelease(fd, deadline);
}

bool APPetActionAckRequest(int fd, const APProcessSnapshot *peer, const APPetHUDClick *click, uint32_t outcome) {
    if (!ValidClick(click) || outcome < AP_PET_ACTION_REQUESTED || outcome > AP_PET_ACTION_REJECTED) return Refuse(EINVAL);
    int64_t deadline = Milliseconds() + AP_PET_DEADLINE_MS;
    uint8_t bytes[AP_PET_ACTION_ACK_BYTES] = {0}; EncodeClick(click, bytes);
    uint32_t value = htonl(outcome); memcpy(bytes + 24, &value, 4);
    uint32_t words[4] = {0};
    if (!WriteFrame(fd, peer, AP_PET_ACTION_ACK, sizeof(bytes), deadline) ||
        !APProcessPeerMatches(fd, peer) || !Transfer(fd, bytes, sizeof(bytes), true, deadline) ||
        !ReadFrame(fd, peer, words, deadline)) return false;
    if (words[2] != AP_PET_ACTION_ACK || words[3] != 1) return Refuse(EPROTO);
    if (!APProcessPeerMatches(fd, peer)) return Refuse(ESTALE);
    return shutdown(fd, SHUT_WR) == 0;
}
