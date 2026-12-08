// SPDX-License-Identifier: MIT
#import "APPluginHost.h"
#import "APPluginChannel.h"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <os/log.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

NSErrorDomain const APPluginHostErrorDomain = @"com.xyzl.apelin.plugin-host";
static os_log_t APPluginHostClientLog(void) {
    static os_log_t log;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ log = os_log_create("wiki.qaq.apelin", "PluginHost"); });
    return log;
}
static BOOL Reject(NSError **error, APPluginHostError code) {
    if (error) {
        NSString *text = @"独立插件宿主通信失败，实例已撤销；没有在主应用中执行。";
        switch (code) {
            case APPluginHostIdentity: text = @"插件宿主的内核身份、角色或应用文件权限不符合要求。"; break;
            case APPluginHostResourceLimit: text = @"插件宿主超过资源预算，或无法取得资源证据，实例已撤销。"; break;
            case APPluginHostCancelled: text = @"插件实例已撤销或请求已取消。"; break;
            case APPluginHostExited: text = @"插件宿主已经退出；不会根据旧授权自动重启。"; break;
            case APPluginHostStopped: text = @"插件宿主未启动、已停止或已尝试启动过。"; break;
            case APPluginHostTransport: break;
        }
        *error = [NSError errorWithDomain:APPluginHostErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: text}];
    }
    return NO;
}
typedef struct {
    int socket, directory;
    char path[AP_PROCESS_PATH_BYTES];
    struct stat directoryStat, socketStat;
} APListener;
static bool SameNode(struct stat a, struct stat b) { return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode && a.st_uid == b.st_uid; }
static void CloseListener(APListener *value) {
    if (value->socket >= 0) { close(value->socket); value->socket = -1; }
    if (value->directory < 0) return;
    struct stat current, named;
    if (!fstat(value->directory, &current) && SameNode(current, value->directoryStat) &&
        !lstat(value->path, &named) && SameNode(named, value->directoryStat)) {
        if (!fstatat(value->directory, "s", &named, AT_SYMLINK_NOFOLLOW) && S_ISSOCK(named.st_mode) &&
            SameNode(named, value->socketStat)) unlinkat(value->directory, "s", 0);
        // 只删除这一次已核对的空目录，不跟随替换对象，不扫历史临时目录。
        rmdir(value->path);
    }
    close(value->directory); value->directory = -1;
}
static bool OpenListener(APListener *value) {
    memset(value, 0, sizeof(*value)); value->socket = value->directory = -1;
    // 系统短临时目录，不是 bootstrap 数据路径；不持久化解析后的名字。
    strcpy(value->path, "/private/var/tmp/xyzl-plugin-XXXXXX");
    if (!mkdtemp(value->path)) return false;
    char canonical[AP_PROCESS_PATH_BYTES]; struct stat named;
    if (!realpath(value->path, canonical) || lstat(value->path, &named) || !S_ISDIR(named.st_mode) ||
        named.st_uid != getuid() || (named.st_mode & 077)) return false;
    value->directory = open(canonical, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (value->directory < 0 || fstat(value->directory, &value->directoryStat) || !SameNode(named, value->directoryStat)) return false;
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    if (snprintf(address.sun_path, sizeof(address.sun_path), "%s/s", value->path) >= (int)sizeof(address.sun_path)) return false;
    address.sun_len = sizeof(address);
    value->socket = socket(AF_UNIX, SOCK_STREAM, 0);
    struct stat bound;
    if (value->socket < 0 || fcntl(value->socket, F_SETFD, FD_CLOEXEC) ||
        bind(value->socket, (struct sockaddr *)&address, sizeof(address)) ||
        fstatat(value->directory, "s", &value->socketStat, AT_SYMLINK_NOFOLLOW) || !S_ISSOCK(value->socketStat.st_mode) ||
        fchmodat(value->directory, "s", 0600, AT_SYMLINK_NOFOLLOW) ||
        fstatat(value->directory, "s", &bound, AT_SYMLINK_NOFOLLOW) ||
        bound.st_dev != value->socketStat.st_dev || bound.st_ino != value->socketStat.st_ino ||
        !S_ISSOCK(bound.st_mode) || bound.st_uid != getuid() || (bound.st_mode & 077) ||
        listen(value->socket, 4) || fcntl(value->socket, F_SETFL, O_NONBLOCK)) return false;
    value->socketStat = bound;
    return true;
}
static pid_t Spawn(int listening, const char *executable, const APProcessSnapshot *own) {
    if (!executable || !own) { errno = EINVAL; return -1; }
    int inherited = fcntl(listening, F_DUPFD_CLOEXEC, 10);
    if (inherited < 0) return -1;
    posix_spawn_file_actions_t actions; posix_spawnattr_t attributes;
    int error = posix_spawn_file_actions_init(&actions);
    if (error) { close(inherited); errno = error; return -1; }
    error = posix_spawnattr_init(&attributes);
    if (error) { posix_spawn_file_actions_destroy(&actions); close(inherited); errno = error; return -1; }
    for (int fd = 0; fd < 3 && !error; ++fd) error = posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd ? O_WRONLY : O_RDONLY, 0);
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, inherited, 3);
    if (!error) error = posix_spawn_file_actions_addclose(&actions, inherited);
    sigset_t every, none; sigfillset(&every); sigemptyset(&none);
    if (!error) error = posix_spawnattr_setsigdefault(&attributes, &every);
    if (!error) error = posix_spawnattr_setsigmask(&attributes, &none);
    if (!error) error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);
    char *arguments[] = {(char *)executable, "--plugin-host", NULL};
    // 不继承 HOME、凭据、DYLD 插入库、服务端口或任意命令环境。
    char *environment[] = {"PATH=/usr/bin:/bin", "TMPDIR=/private/var/tmp", "JSC_useJIT=false", NULL};
    pid_t pid = -1;
    if (!error) error = posix_spawn(&pid, executable, &actions, &attributes, arguments, environment);
    posix_spawnattr_destroy(&attributes); posix_spawn_file_actions_destroy(&actions); close(inherited);
    if (error) { errno = error; return -1; }
    return pid;
}
static void Length(NSMutableData *data, NSUInteger length) {
    uint32_t big = CFSwapInt32HostToBig((uint32_t)length); [data appendBytes:&big length:4];
}
static NSData *LoadBytes(APPreparedPlugin *prepared, APPluginRecord *record) {
    NSData *manifest = [prepared.ap_manifestJSON dataUsingEncoding:NSUTF8StringEncoding];
    NSData *source = [prepared.ap_entrySource dataUsingEncoding:NSUTF8StringEncoding];
    NSData *grant = APPluginEncodeJSON(@{@"identifier": record.identifier, @"digest": record.reviewDigest,
        @"capabilities": record.requestedCapabilities, @"revision": record.authorizationRevision});
    if (!manifest || manifest.length > APPluginManifestLimit || !source || source.length > APPluginSourceLimit || !grant || grant.length > 4096) return nil;
    // 有网页时传审核过的整包；普通插件沿用清单、脚本两个区段。
    NSData *archive = prepared.ap_panelArchive;
    if (archive && (!archive.length || archive.length > APPluginPanelArchiveLimit)) return nil;
    NSMutableData *value = [NSMutableData data];
    Length(value, archive ? 0 : manifest.length);
    Length(value, archive ? archive.length : source.length);
    Length(value, grant.length);
    if (!archive) [value appendData:manifest];
    [value appendData:archive ?: source];
    [value appendData:grant];
    return value.copy;
}
@interface APPluginHostClient () {
    APPluginStore *_store;
    APPluginRecord *_record;
    NSRecursiveLock *_lock;
    atomic_bool _revoked;
    pid_t _owner, _pid;
    int _fd;
    BOOL _owned, _attempted;
    APProcessSnapshot _child;
    uint64_t _sequence, _started;
    APPluginHostError _fault;
    NSArray *_tools, *_events;
    APPluginQuotaRefreshHandler _quotaRefreshHandler;
    APPluginNativeRequestHandler _nativeRequestHandler;
    APPluginConfigurationRequestHandler _configurationRequestHandler;
    APPluginLogHandler _logHandler;
    APPluginPetRequestHandler _petRequestHandler;
    APPreparedPlugin *_prepared;
    uint64_t _usageCPU, _usageAt;
    uint64_t _serviceSequence;
}
- (BOOL)ap_guard;
@end
static bool Guard(void *context) { return [(__bridge APPluginHostClient *)context ap_guard]; }
static bool APPluginHostExecutablePath(const APProcessSnapshot *own, char output[AP_PROCESS_PATH_BYTES]) {
#ifdef AP_PLUGIN_HOST_TEST
    return own && APProcessExecutable(own) && snprintf(output, AP_PROCESS_PATH_BYTES, "%s", APProcessExecutable(own)) < AP_PROCESS_PATH_BYTES;
#else
    (void)own;
    NSString *host = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"ApelinPluginHost"];
    return host && realpath(host.fileSystemRepresentation, output) != NULL;
#endif
}
@implementation APPluginHostClient
- (instancetype)initWithStore:(APPluginStore *)store record:(APPluginRecord *)record {
    if ((self = [super init])) {
        _store = store; _record = record; _lock = [NSRecursiveLock new]; atomic_init(&_revoked, false);
        _owner = getpid(); _pid = -1; _fd = -1; _tools = @[]; _events = @[]; _fault = APPluginHostTransport; _serviceSequence = 1;
    }
    return self;
}
- (void)setQuotaRefreshHandler:(APPluginQuotaRefreshHandler)handler {
    [_lock lock];
    _quotaRefreshHandler = [handler copy];
    [_lock unlock];
}
- (void)setNativeRequestHandler:(APPluginNativeRequestHandler)handler { [_lock lock]; _nativeRequestHandler = [handler copy]; [_lock unlock]; }
- (void)setConfigurationRequestHandler:(APPluginConfigurationRequestHandler)handler { [_lock lock]; _configurationRequestHandler = [handler copy]; [_lock unlock]; }
- (void)setLogHandler:(APPluginLogHandler)handler { [_lock lock]; _logHandler = [handler copy]; [_lock unlock]; }
- (void)setPetRequestHandler:(APPluginPetRequestHandler)handler { [_lock lock]; _petRequestHandler = [handler copy]; [_lock unlock]; }
- (NSArray *)toolDescriptors { [_lock lock]; NSArray *value = _tools.copy; [_lock unlock]; return value; }
- (NSArray *)hookEvents { [_lock lock]; NSArray *value = _events.copy; [_lock unlock]; return value; }
- (NSString *)toolDescriptorsJSON {
    [_lock lock];
    NSData *bytes = APPluginEncodeJSON(@{@"tools": _tools});
    NSString *value = bytes ? [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding] : @"{\"tools\":[]}";
    [_lock unlock]; return value;
}
- (BOOL)ap_guard {
    if (_owner != getpid() || atomic_load(&_revoked)) { _fault = APPluginHostCancelled; return NO; }
    if (!_owned || _pid <= 1) { _fault = APPluginHostExited; return NO; }
    int status; pid_t result;
    do { result = waitpid(_pid, &status, WNOHANG); } while (result < 0 && errno == EINTR);
    if (result == _pid) {
        int exitCode = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
        int signalNumber = WIFSIGNALED(status) ? WTERMSIG(status) : 0;
        os_log_error(APPluginHostClientLog(), "phase=child-exit exit=%d signal=%d", exitCode, signalNumber);
        _owned = NO; _pid = -1; _fault = APPluginHostExited; return NO;
    }
    if (result < 0 && errno == ECHILD) {
        os_log_error(APPluginHostClientLog(), "phase=child-already-reaped");
        _owned = NO; _pid = -1; _fault = APPluginHostExited; return NO;
    }
    if (result < 0) { _fault = APPluginHostResourceLimit; return NO; }
    typedef int (*Usage)(pid_t, int, rusage_info_t *);
    Usage usage = dlsym(RTLD_DEFAULT, "proc_pid_rusage");
    struct rusage_info_v2 info = {0};
    uint64_t now = APPluginMonotonicNS();
    // 采样监督不是 JS 堆硬上限；I/O 等待以 20 ms 轮询，空闲由主应用约一秒复核，不是硬实时。
    // 瞬时分配仍可能超过阈值或先被 OS 杀掉。
    if (!usage || usage(_pid, RUSAGE_INFO_V2, (rusage_info_t *)&info) || info.ri_phys_footprint > 256ull * 1024 * 1024 ||
        !now || now < _started || UINT64_MAX - info.ri_user_time < info.ri_system_time) { _fault = APPluginHostResourceLimit; return NO; }
    // 长寿命不等于无预算：滚动一秒检查 CPU 增量，每轮 JS 另有累计 50ms 与整轮墙钟上限。
    uint64_t cpu = info.ri_user_time + info.ri_system_time;
    if (_usageAt && (cpu < _usageCPU || now < _usageAt || (now - _usageAt >= NSEC_PER_SEC && cpu - _usageCPU > NSEC_PER_SEC))) {
        _fault = APPluginHostResourceLimit; return NO;
    }
    if (!_usageAt || now - _usageAt >= NSEC_PER_SEC) { _usageAt = now; _usageCPU = cpu; }
    return YES;
}
- (BOOL)ap_stop {
    atomic_store(&_revoked, true); _tools = @[]; _events = @[];
    _nativeRequestHandler = nil; _configurationRequestHandler = nil; _logHandler = nil; _petRequestHandler = nil; _quotaRefreshHandler = nil;
    if (_fd >= 0) { close(_fd); _fd = -1; }
    if (!_owned || _pid <= 1) return YES;
    if (_owner != getpid()) return NO;
    // 未回收的直接子进程 PID 不会被复用。先 waitpid，再发信号；ECHILD 时绝不向这个 PID 发信号。
    int status; pid_t result;
    do { result = waitpid(_pid, &status, WNOHANG); } while (result < 0 && errno == EINTR);
    if (result == _pid || (result < 0 && errno == ECHILD)) { _owned = NO; _pid = -1; return YES; }
    if (result < 0) return NO;
    if (kill(_pid, SIGKILL) && errno != ESRCH) return NO;
    uint64_t deadline = APPluginMonotonicNS() + 1000000000ull;
    do {
        do { result = waitpid(_pid, &status, WNOHANG); } while (result < 0 && errno == EINTR);
        if (result == _pid || (result < 0 && errno == ECHILD)) { _owned = NO; _pid = -1; return YES; }
        if (result < 0) return NO;
        usleep(5000);
    } while (APPluginMonotonicNS() < deadline);
    return NO;
}
- (BOOL)ap_service:(NSDictionary *)service deadline:(uint64_t)deadline error:(NSError **)error {
    if (!service || ![_store validateRecord:_record error:error] || ![self ap_guard] || !APProcessPeerMatches(_fd, &_child)) return NO;
    NSString *kind = service[@"kind"];
    id (^work)(void) = nil;
    uint64_t allowance = 2000000000ull;
    if ([kind isEqual:@"native"] && service.count == 3 && APPluginOnlyKeys(service, @[@"kind", @"operation", @"payload"]) &&
        APPluginNativeOperation(service[@"operation"]) && [_record.requestedCapabilities containsObject:@"native"] &&
        [service[@"payload"] isKindOfClass:NSDictionary.class] && !service[@"payload"][@"pluginID"] &&
        !service[@"payload"][@"reviewDigest"] && !service[@"payload"][@"instanceID"]) {
        APPluginNativeRequestHandler handler = _nativeRequestHandler;
        if (handler) work = ^id { return handler(service[@"operation"], service[@"payload"]); };
    } else if ([kind isEqual:@"pet"] && service.count == 3 && APPluginOnlyKeys(service, @[@"kind", @"operation", @"payload"]) &&
               [_record.requestedCapabilities containsObject:@"pet.actions"] && [service[@"payload"] isKindOfClass:NSDictionary.class]) {
        NSDictionary *payload = service[@"payload"]; NSString *operation = service[@"operation"];
        BOOL registration = [operation isEqual:@"registerAction"] && APPluginOnlyKeys(payload, @[@"id", @"title", @"icon"]) &&
            APPluginText(payload[@"id"], 64, NO) && APPluginText(payload[@"title"], 256, NO) && (!payload[@"icon"] || APPluginText(payload[@"icon"], 128, YES));
        BOOL bubble = [operation isEqual:@"showBubble"] && APPluginOnlyKeys(payload, @[@"text", @"duration"]) && payload.count == 2 &&
            APPluginText(payload[@"text"], 4096, YES) && [payload[@"duration"] isKindOfClass:NSNumber.class] &&
            CFGetTypeID((__bridge CFTypeRef)payload[@"duration"]) != CFBooleanGetTypeID() &&
            [payload[@"duration"] doubleValue] >= 1.5 && [payload[@"duration"] doubleValue] <= 15;
        APPluginPetRequestHandler handler = _petRequestHandler;
        if ((registration || bubble) && handler) work = ^id { return handler(operation, payload); };
    } else if ([kind isEqual:@"configuration"] && service.count == 3 && APPluginOnlyKeys(service, @[@"kind", @"operation", @"payload"]) &&
               [service[@"operation"] isEqual:@"all"] && [service[@"payload"] isEqual:@{}]) {
        APPluginConfigurationRequestHandler handler = _configurationRequestHandler;
        APPreparedPlugin *prepared = _prepared;
        work = ^id { id value = handler ? handler(@"all", @{}) : @{}; return APPluginConfiguration(prepared.ap_manifest, value) ? value : nil; };
    } else if ([kind isEqual:@"log"] && service.count == 3 && APPluginOnlyKeys(service, @[@"kind", @"level", @"message"]) &&
               [@[@"info", @"warn", @"error"] containsObject:service[@"level"]] &&
               [service[@"message"] isKindOfClass:NSString.class] && [service[@"message"] lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 4096) {
        APPluginLogHandler handler = _logHandler;
        if (handler) work = ^id { return handler(service[@"level"], service[@"message"]) ? @YES : nil; };
    } else if ([kind isEqual:@"quota.refresh"] && service.count == 2 && APPluginOnlyKeys(service, @[@"kind", @"options"]) &&
               [_record.requestedCapabilities containsObject:@"quota.refresh"] && [service[@"options"] isKindOfClass:NSDictionary.class] &&
               APPluginOnlyKeys(service[@"options"], @[@"provider", @"accountID", @"storeID", @"chatID"])) {
        NSDictionary *options = service[@"options"];
        BOOL valid = (!options[@"provider"] || APPluginText(options[@"provider"], 64, NO)) &&
            (!options[@"accountID"] || APPluginText(options[@"accountID"], 256, NO)) &&
            (!options[@"storeID"] || APPluginText(options[@"storeID"], 256, NO)) && (!options[@"chatID"] || APPluginText(options[@"chatID"], 36, NO));
        APPluginQuotaRefreshHandler handler = _quotaRefreshHandler;
        if (valid && handler) work = ^id { return handler(options); };
        allowance = 12000000000ull;
    } else return NO;
    uint64_t serviceDeadline = MIN(deadline, APPluginMonotonicNS() + allowance);
    __block id result = nil;
    NSObject *gate = [NSObject new]; __block BOOL expired = NO;
    dispatch_semaphore_t completed = dispatch_semaphore_create(0);
    if (work) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            id value = nil;
            @synchronized (gate) { if (expired) { dispatch_semaphore_signal(completed); return; } }
            if (!atomic_load(&self->_revoked) && APPluginMonotonicNS() < serviceDeadline &&
                [self->_store validateRecord:self->_record error:nil] && APProcessPeerMatches(self->_fd, &self->_child)) value = work();
            @synchronized (gate) { if (!expired && !atomic_load(&self->_revoked) && APPluginMonotonicNS() < serviceDeadline) result = value; }
            dispatch_semaphore_signal(completed);
        }
    }); else dispatch_semaphore_signal(completed);
    while (dispatch_semaphore_wait(completed, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC))) {
        if (APPluginMonotonicNS() >= serviceDeadline || ![self ap_guard] || ![_store validateRecord:_record error:error] || !APProcessPeerMatches(_fd, &_child)) {
            @synchronized (gate) { expired = YES; } [self revoke]; return NO;
        }
    }
    if (![_store validateRecord:_record error:error] || ![self ap_guard] || !APProcessPeerMatches(_fd, &_child) || APPluginMonotonicNS() >= serviceDeadline) return NO;
    NSData *bytes = APPluginEncodeJSON(result ? @{@"value": result} : @{@"denied": @YES});
    return bytes && APPluginSend(_fd, &_child, APPluginServiceResult, _serviceSequence, bytes, APPluginJSONLimit, deadline, Guard, (__bridge void *)self);
}
- (NSData *)ap_receive:(APPluginOperation)expected sequence:(uint64_t)sequence deadline:(uint64_t)deadline error:(NSError **)error {
    NSUInteger services = 0;
    while (_serviceSequence < UINT64_MAX && APPluginMonotonicNS() < deadline) {
        APPluginOperation operation = 0; uint64_t receivedSequence = 0;
        NSData *frame = APPluginReceiveAny(_fd, &_child, APPluginJSONLimit, deadline, Guard, (__bridge void *)self, &operation, &receivedSequence);
        if (!frame) return nil;
        if (operation == expected && receivedSequence == sequence) return frame;
        if (operation != APPluginServiceRequest || receivedSequence != _serviceSequence || ++services > 64 ||
            ![self ap_service:APPluginDecodeJSON(frame) deadline:deadline error:error]) return nil;
        _serviceSequence++;
    }
    return nil;
}
- (BOOL)start:(NSError **)error {
    if (error) *error = nil;
    [_lock lock];
    @try {
        if (_attempted || atomic_load(&_revoked)) return Reject(error, APPluginHostStopped);
        _attempted = YES;
        APPreparedPlugin *prepared = [_store authorizedPluginForRecord:_record error:error];
        if (!prepared) return NO;
        _prepared = prepared;
        APProcessSnapshot own;
        char canonical[AP_PROCESS_PATH_BYTES], hostCanonical[AP_PROCESS_PATH_BYTES];
        NSString *bundle = NSBundle.mainBundle.executablePath;
        struct stat hostMetadata;
        if (!APProcessSnapshotRead(getpid(), &own) || !APProcessSnapshotIsMobile(&own) ||
            !APProcessSnapshotHasTrustedExecutable(&own) || !APPluginMainRole(&own) || !APPluginMainExecutable(&own) || !bundle ||
            !realpath(bundle.fileSystemRepresentation, canonical) || strcmp(canonical, own.executable) ||
            !APPluginHostExecutablePath(&own, hostCanonical) || stat(hostCanonical, &hostMetadata) || !S_ISREG(hostMetadata.st_mode) ||
            hostMetadata.st_uid != 0 || !(hostMetadata.st_mode & S_IXUSR) || (hostMetadata.st_mode & (S_IWGRP | S_IWOTH))) return Reject(error, APPluginHostIdentity);
        APListener listener;
        if (!OpenListener(&listener)) {
            int failure = errno;
            os_log_error(APPluginHostClientLog(), "phase=listener-open errno=%d", failure);
            CloseListener(&listener); return Reject(error, APPluginHostTransport);
        }
        _started = APPluginMonotonicNS(); uint64_t deadline = _started + 4000000000ull;
        _pid = Spawn(listener.socket, hostCanonical, &own); _owned = _pid > 1;
        if (!_owned) os_log_error(APPluginHostClientLog(), "phase=spawn errno=%d", errno);
        else os_log(APPluginHostClientLog(), "phase=spawned");
        while (_owned && APPluginMonotonicNS() < deadline && [self ap_guard]) {
            struct pollfd wait = {.fd = listener.socket, .events = POLLIN};
            int result = poll(&wait, 1, 20);
            if (result < 0 && errno == EINTR) continue;
            if (result < 0) {
                os_log_error(APPluginHostClientLog(), "phase=listener-poll errno=%d", errno);
                break;
            }
            if (!(wait.revents & POLLIN)) continue;
            int connection = accept(listener.socket, NULL, NULL);
            if (connection < 0) {
                if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
                    os_log_error(APPluginHostClientLog(), "phase=accept errno=%d", errno);
                continue;
            }
            APProcessSnapshot peer;
            // 先取内核对端、绑定本次 spawn 的直接子进程，再允许读任何帧。
            if (APProcessPeerRead(connection, &peer) && peer.pid == _pid && APPluginChildRole(&peer) &&
                APPluginChildExecutableMatches(&peer, hostCanonical)) {
                _child = peer; _fd = connection;
                os_log(APPluginHostClientLog(), "phase=peer-authenticated");
                break;
            }
            os_log_error(APPluginHostClientLog(), "phase=peer-rejected");
            close(connection);
        }
        CloseListener(&listener);
        if (_fd < 0) {
            os_log_error(APPluginHostClientLog(), "phase=accept-timeout child_fault=%ld", (long)_fault);
            [self ap_stop]; return Reject(error, _fault);
        }
        if (fcntl(_fd, F_SETFD, FD_CLOEXEC)) {
            os_log_error(APPluginHostClientLog(), "phase=connection-cloexec errno=%d", errno);
            [self ap_stop]; return Reject(error, _fault);
        }
        NSData *ready = APPluginReceive(_fd, &_child, APPluginReady, 1, 1, deadline, Guard, (__bridge void *)self);
        if (ready.length != 1 || ((const uint8_t *)ready.bytes)[0] != 1) {
            APPluginHostError code = ready.length == 1 ? APPluginHostResourceLimit : _fault;
            os_log_error(APPluginHostClientLog(), "phase=ready-receive length=%lu fault=%ld errno=%d", (unsigned long)ready.length, (long)code, errno);
            [self ap_stop]; return Reject(error, code);
        }
        os_log(APPluginHostClientLog(), "phase=ready");
        // 握手期间可能被停用或换包；发出任何源码之前再次复核。
        NSData *bytes = [_store validateRecord:_record error:error] ? LoadBytes(prepared, _record) : nil;
        if (!bytes) { [self ap_stop]; if (!error || !*error) Reject(error, APPluginHostTransport); return NO; }
        if (!APPluginSend(_fd, &_child, APPluginLoad, 2, bytes, APPluginLoadLimit, deadline, Guard, (__bridge void *)self)) {
            [self ap_stop]; return Reject(error, _fault);
        }
        NSDictionary *loaded = APPluginDecodeJSON([self ap_receive:APPluginLoaded sequence:2 deadline:deadline error:error]);
        BOOL valid = loaded.count == 2 && APPluginOnlyKeys(loaded, @[@"tools", @"hooks"]) && [loaded[@"tools"] isKindOfClass:NSArray.class] &&
            [loaded[@"hooks"] isKindOfClass:NSArray.class] && [loaded[@"tools"] count] <= APPluginToolLimit && [loaded[@"hooks"] count] <= 4;
        NSMutableSet *names = [NSMutableSet new];
        if (valid) for (id tool in loaded[@"tools"]) {
            if (![tool isKindOfClass:NSDictionary.class] || !APPluginText(tool[@"name"], 64, NO) ||
                ![tool[@"name"] hasPrefix:prepared.ap_toolPrefix] || [names containsObject:tool[@"name"]] ||
                ![tool[@"pluginID"] isEqual:_record.identifier] || ![tool[@"reviewDigest"] isEqual:_record.reviewDigest] ||
                ![tool[@"isReadOnly"] isEqual:@NO] || !APPluginSchema(tool[@"parameters"], 0)) { valid = NO; break; }
            [names addObject:tool[@"name"]];
        }
        if (valid) for (id event in loaded[@"hooks"]) if (![@[@"PreToolUse", @"PostToolUse", @"BeforePrompt", @"AfterTurn"] containsObject:event]) { valid = NO; break; }
        if (!valid || ![_store validateRecord:_record error:error]) {
            [self ap_stop]; if (!error || !*error) Reject(error, _fault); return NO;
        }
        _tools = [loaded[@"tools"] copy]; _events = [loaded[@"hooks"] copy]; _sequence = 3;
        return YES;
    } @finally { [_lock unlock]; }
}
- (NSString *)ap_request:(NSString *)kind name:(NSString *)name payload:(NSString *)payload error:(NSError **)error {
    if (error) *error = nil;
    [_lock lock];
    @try {
        if (!_sequence || _fd < 0 || _sequence == UINT64_MAX || ![self ap_guard]) { [self ap_stop]; Reject(error, _fault); return nil; }
        if (![_store validateRecord:_record error:error]) { [self ap_stop]; return nil; }
        if (!APPluginText(name, 128, NO) || !APPluginText(payload, APPluginJSONLimit, NO) || !APPluginParseJSON(payload, error)) {
            if (!error || !*error) APPluginReject(error, APPluginInvalidJSON);
            return nil;
        }
        NSData *body = APPluginEncodeJSON(@{@"kind": kind, @"name": name, @"payload": payload});
        if (!body) { APPluginReject(error, APPluginLimitExceeded); return nil; }
        BOOL offersQuota = [_record.requestedCapabilities containsObject:@"quota.refresh"];
        uint64_t deadline = APPluginMonotonicNS() + (offersQuota ? 15000000000ull : 4000000000ull);
        if (!APPluginSend(_fd, &_child, APPluginRequest, _sequence, body, APPluginJSONLimit, deadline, Guard, (__bridge void *)self)) {
            [self ap_stop]; Reject(error, _fault); return nil;
        }
        NSData *reply = [self ap_receive:APPluginResult sequence:_sequence deadline:deadline error:error];
        NSDictionary *value = APPluginDecodeJSON(reply);
        BOOL uiValid = YES;
        if ([kind isEqual:@"uiSnapshot"]) uiValid = APPluginUISnapshotObject(value, _record.identifier, _record.reviewDigest);
        else if ([kind isEqual:@"uiMessage"]) {
            NSData *encoded = value.count == 3 && APPluginOnlyKeys(value, @[@"pluginID", @"reviewDigest", @"result"]) ?
                [NSJSONSerialization dataWithJSONObject:value[@"result"] options:NSJSONWritingFragmentsAllowed error:nil] : nil;
            uiValid = value.count == 3 && APPluginOnlyKeys(value, @[@"pluginID", @"reviewDigest", @"result"]) &&
                [value[@"pluginID"] isEqual:_record.identifier] && [value[@"reviewDigest"] isEqual:_record.reviewDigest] &&
                encoded && encoded.length <= APPluginJSONLimit;
        } else if ([kind isEqual:@"ui"]) {
            uiValid = value.count == 2 && APPluginOnlyKeys(value, @[@"snapshot", @"response"]) &&
                APPluginUISnapshotObject(value[@"snapshot"], _record.identifier, _record.reviewDigest) && APPluginUIResponse(value[@"response"]);
        }
        if (!value || !uiValid || value[@"hostError"] || ![_store validateRecord:_record error:error] || ![self ap_guard]) {
            [self ap_stop]; if (!error || !*error) Reject(error, _fault); return nil;
        }
        _sequence++;
        return [[NSString alloc] initWithData:reply encoding:NSUTF8StringEncoding];
    } @finally { [_lock unlock]; }
}
- (NSString *)callTool:(NSString *)name argumentsJSON:(NSString *)arguments error:(NSError **)error {
    return [self ap_request:@"tool" name:name payload:arguments error:error];
}
- (NSString *)runHook:(NSString *)event payloadJSON:(NSString *)payload error:(NSError **)error {
    return [self ap_request:@"hook" name:event payload:payload error:error];
}
- (NSString *)readUISnapshot:(NSError **)error {
    return [self ap_request:@"uiSnapshot" name:@"snapshot" payload:@"{}" error:error];
}
- (NSString *)invokeUI:(NSString *)surface target:(NSString *)target revision:(uint64_t)revision payloadJSON:(NSString *)payload error:(NSError **)error {
    if (error) *error = nil;
    NSDictionary *input = APPluginParseJSON(payload, error);
    if (![_record.requestedCapabilities containsObject:@"ui.register"] || revision >= 1000000000 ||
        !APPluginText(surface, 32, NO) || !APPluginText(target, 64, NO) ||
        !APPluginUIInput(input, surface)) {
        APPluginReject(error, APPluginInvalidJSON); return nil;
    }
    NSData *data = APPluginEncodeJSON(@{@"target": target, @"revision": @(revision), @"input": input});
    if (!data) { APPluginReject(error, APPluginLimitExceeded); return nil; }
    NSString *request = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return [self ap_request:@"ui" name:surface payload:request error:error];
}
- (NSString *)invokeUIPanelMessage:(NSString *)method payloadJSON:(NSString *)payload error:(NSError **)error {
    if (error) *error = nil;
    if (!APPluginText(method, 64, NO) || !APPluginText(payload, APPluginJSONLimit, NO) || !APPluginParseJSON(payload, error)) {
        if (!error || !*error) APPluginReject(error, APPluginInvalidJSON);
        return nil;
    }
    return [self ap_request:@"uiMessage" name:method payload:payload error:error];
}
- (NSString *)invokePetAction:(NSString *)identifier error:(NSError **)error { return [self ap_request:@"petAction" name:identifier payload:@"{}" error:error]; }
- (NSString *)tick:(NSError **)error { return [self ap_request:@"tick" name:@"tick" payload:@"{}" error:error]; }
- (NSString *)configurationChangedJSON:(NSString *)configuration error:(NSError **)error {
    NSDictionary *value = APPluginParseJSON(configuration, error);
    if (!APPluginConfiguration(_prepared.ap_manifest, value)) { APPluginReject(error, APPluginInvalidJSON); return nil; }
    return [self ap_request:@"configuration" name:@"changed" payload:configuration error:error];
}
- (BOOL)validateRunning:(NSError **)error {
    if (error) *error = nil;
    [_lock lock];
    @try {
        if (![self ap_guard] || (_sequence && !APProcessPeerMatches(_fd, &_child))) { [self ap_stop]; return Reject(error, _fault); }
        if (![_store validateRecord:_record error:error]) { [self ap_stop]; return NO; }
        return YES;
    } @finally { [_lock unlock]; }
}
- (BOOL)isRevoked { return atomic_load(&_revoked); }
- (void)revoke { atomic_store(&_revoked, true); }
- (BOOL)stop:(NSError **)error {
    if (error) *error = nil;
    [self revoke]; [_lock lock];
    BOOL stopped = [self ap_stop]; [_lock unlock];
    return stopped ? YES : Reject(error, APPluginHostResourceLimit);
}
- (void)dealloc { [self stop:nil]; }
@end
