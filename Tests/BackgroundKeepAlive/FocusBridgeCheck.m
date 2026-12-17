// 在进程内替换系统调用执行生产客户端，不创建通道、不操作设备。
#import <Foundation/Foundation.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/sysctl.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <poll.h>
#import <errno.h>
#import <limits.h>

static int scenario, closedCount, received;
static NSData *payload;
static int MockPIDPath(int pid, void *buffer, uint32_t length) {
    const char *path = pid == 4242 ? "/System/Library/CoreServices/SpringBoard.app/SpringBoard" : "/usr/bin/other";
    if (strlen(path) + 1 > length) return 0;
    strcpy(buffer, path); return (int)strlen(path);
}
static int MockSysctl(int *name, u_int count, void *old, size_t *size, void *newValue, size_t newSize) {
    (void)name; (void)count; (void)newValue; (void)newSize;
    if (!old) { *size = sizeof(struct kinfo_proc); return 0; }
    struct kinfo_proc process = {0};
    process.kp_proc.p_pid = 4242; process.kp_proc.p_stat = SRUN;
    strcpy(process.kp_proc.p_comm, "SpringBoard");
    memcpy(old, &process, sizeof(process)); *size = sizeof(process); return 0;
}
static char *MockRealpath(const char *path, char *result) { strcpy(result, path); return result; }
static int MockStat(const char *path, struct stat *st) { (void)path; memset(st, 0, sizeof(*st)); st->st_mode = S_IFREG | 0755; return 0; }
static int MockLstat(const char *path, struct stat *st) {
    (void)path; memset(st, 0, sizeof(*st));
    if (scenario == 1) { errno = ENOENT; return -1; }
    st->st_mode = S_IFSOCK | (scenario == 2 ? 0666 : 0600); st->st_uid = 501; return 0;
}
static int MockSocket(int domain, int type, int protocol) { (void)domain; (void)type; (void)protocol; return 42; }
static int MockFcntl(int fd, int command, ...) { (void)fd; (void)command; return 0; }
static int MockConnect(int fd, const struct sockaddr *address, socklen_t size) { (void)fd; (void)address; (void)size; return 0; }
static int MockPeer(int fd, uid_t *uid, gid_t *gid) { (void)fd; *uid = 501; *gid = 501; return 0; }
static int MockSockopt(int fd, int level, int option, void *value, socklen_t *size) {
    (void)fd; (void)level; (void)option; *(pid_t *)value = scenario == 3 ? 5555 : 4242; *size = sizeof(pid_t); return 0;
}
static int MockPoll(struct pollfd *fds, nfds_t count, int timeout) {
    (void)count; (void)timeout; fds[0].revents = fds[0].events; return scenario == 4 ? 0 : 1;
}
static ssize_t MockRecv(int fd, void *bytes, size_t capacity, int flags) {
    (void)fd; (void)flags;
    if (received) return 0;
    received++;
    size_t count = MIN(payload.length, capacity); memcpy(bytes, payload.bytes, count); return (ssize_t)count;
}
static int MockClose(int fd) { (void)fd; closedCount++; return 0; }

#define proc_pidpath MockPIDPath
#define sysctl MockSysctl
#define realpath MockRealpath
#define stat(path, output) MockStat(path, output)
#define lstat MockLstat
#define socket MockSocket
#define fcntl MockFcntl
#define connect MockConnect
#define getpeereid MockPeer
#define getsockopt MockSockopt
#define poll MockPoll
#define recv MockRecv
#define close MockClose
#import "../../Packages/ApelinDiagnostics/Vendor/icli/Sources/IcliLaunchPrivate/FocusBridge.m"
#undef proc_pidpath
#undef sysctl
#undef realpath
#undef stat
#undef MockStat
#undef lstat
#undef socket
#undef fcntl
#undef connect
#undef getpeereid
#undef getsockopt
#undef poll
#undef recv
#undef close

static void Check(int kind, NSString *json, NSString *expectedReason, BOOL verified) {
    scenario = kind; received = closedCount = 0; payload = [json dataUsingEncoding:NSUTF8StringEncoding];
    char *raw = icli_focus_bridge_json();
    if (kind == 1) { NSCAssert(raw == NULL, @"缺桥才允许旧路径"); return; }
    NSCAssert(raw != NULL, @"已存在的通道不能因失败而静默回退");
    NSDictionary *result = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:raw length:strlen(raw)] options:0 error:nil];
    free(raw);
    NSCAssert([result[@"verified"] boolValue] == verified, @"验证结果与预期不符");
    if (expectedReason) NSCAssert([result[@"reason"] isEqual:expectedReason], @"错误分类应保留");
    if (kind != 2) NSCAssert(closedCount == 1, @"成功和失败都必须关闭本次连接");
}
int main(void) {
    @autoreleasepool {
        NSString *valid = @"{\"version\":1,\"verified\":true,\"bundle_id\":\"com.apple.springboard\",\"pid\":4242}";
        Check(0, valid, nil, YES);
        Check(1, valid, nil, NO);
        Check(2, valid, @"untrusted_endpoint", NO);
        Check(3, valid, @"peer_identity_mismatch", NO);
        Check(4, valid, @"response_timeout", NO);
        Check(0, @"{", @"invalid_response", NO);
        Check(0, @"{\"version\":2}", @"invalid_response", NO);
        Check(0, @"{\"version\":1,\"verified\":false}", @"focus_unavailable", NO);
        Check(0, @"{\"version\":1,\"verified\":true,\"bundle_id\":\"com.apple.springboard\",\"pid\":0}", @"process_identity_mismatch", NO);
        Check(0, @"{\"version\":1,\"verified\":true,\"bundle_id\":\"com.apple.springboard\",\"pid\":5555}", @"process_identity_mismatch", NO);
        Check(0, @"{\"version\":1,\"verified\":true,\"bundle_id\":\"com.apple.springboard\",\"pid\":4242.5}", @"process_identity_mismatch", NO);
        Check(0, [@"x" stringByPaddingToLength:1024 withString:@"x" startingAtIndex:0], @"invalid_response_size", NO);
        puts("前台客户端 12 组检查通过：对端身份、超时、畸形报文、旧协议、PID 与连接清理");
    }
    return 0;
}
