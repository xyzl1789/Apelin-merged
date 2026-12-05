// SPDX-License-Identifier: MIT
#import "APPluginHost.h"
#import "APPluginChannel.h"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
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
static BOOL Reject(NSError **error, APPluginHostError code) {
    if (error) {
        NSString *text = @"独立插件宿主通信失败，实例已撤销；没有在主应用中执行。";
        switch (code) {
            case APPluginHostIdentity: text = @"插件宿主的内核身份、角色或应用文件权限不符合要求。"; break;
            case APPluginHostIsolationUnavailable: text = @"本系统无法确认独立插件隔离已生效，已拒绝执行。"; break;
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
static pid_t Spawn(int listening, const APProcessSnapshot *own) {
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
    char *arguments[] = {(char *)own->executable, "--plugin-host", NULL};
    // 不继承 HOME、凭据、DYLD 插入库、服务端口或任意命令环境。
    char *environment[] = {"PATH=/usr/bin:/bin", "TMPDIR=/private/var/tmp", "JSC_useJIT=false", NULL};
    pid_t pid = -1;
    if (!error) error = posix_spawn(&pid, own->executable, &actions, &attributes, arguments, environment);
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
    uint64_t _serviceSequence;
}
- (BOOL)ap_guard;
@end
static bool Guard(void *context) { return [(__bridge APPluginHostClient *)context ap_guard]; }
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
    if (result == _pid || (result < 0 && errno == ECHILD)) { _owned = NO; _pid = -1; _fault = APPluginHostExited; return NO; }
    if (result < 0) { _fault = APPluginHostResourceLimit; return NO; }
    typedef int (*Usage)(pid_t, int, rusage_info_t *);
    Usage usage = dlsym(RTLD_DEFAULT, "proc_pid_rusage");
    struct rusage_info_v2 info = {0};
    uint64_t now = APPluginMonotonicNS();
    // 采样监督不是 JS 堆硬上限；I/O 等待以 20 ms 轮询，空闲由主应用约一秒复核，不是硬实时。
    // 瞬时分配仍可能超过阈值或先被 OS 杀掉。
    if (!usage || usage(_pid, RUSAGE_INFO_V2, (rusage_info_t *)&info) || info.ri_phys_footprint > 256ull * 1024 * 1024 ||
        info.ri_user_time > 8000000000ull || info.ri_system_time > 8000000000ull - MIN(info.ri_user_time, 8000000000ull) ||
        !now || now < _started || now - _started > 30000000000ull) { _fault = APPluginHostResourceLimit; return NO; }
    return YES;
}
- (BOOL)ap_stop {
    atomic_store(&_revoked, true); _tools = @[]; _events = @[];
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
- (BOOL)start:(NSError **)error {
    if (error) *error = nil;
    [_lock lock];
    @try {
        if (_attempted || atomic_load(&_revoked)) return Reject(error, APPluginHostStopped);
        _attempted = YES;
        APPreparedPlugin *prepared = [_store authorizedPluginForRecord:_record error:error];
        if (!prepared) return NO;
        APProcessSnapshot own;
        char canonical[AP_PROCESS_PATH_BYTES]; NSString *bundle = NSBundle.mainBundle.executablePath;
        if (!APProcessSnapshotRead(getpid(), &own) || !APProcessSnapshotIsMobile(&own) ||
            !APProcessSnapshotHasTrustedExecutable(&own) || !APPluginMainRole(&own) || !bundle ||
            !realpath(bundle.fileSystemRepresentation, canonical) || strcmp(canonical, own.executable)) return Reject(error, APPluginHostIdentity);
        APListener listener;
        if (!OpenListener(&listener)) { CloseListener(&listener); return Reject(error, APPluginHostTransport); }
        _started = APPluginMonotonicNS(); uint64_t deadline = _started + 4000000000ull;
        _pid = Spawn(listener.socket, &own); _owned = _pid > 1;
        while (_owned && APPluginMonotonicNS() < deadline && [self ap_guard]) {
            struct pollfd wait = {.fd = listener.socket, .events = POLLIN};
            int result = poll(&wait, 1, 20);
            if (result < 0 && errno == EINTR) continue;
            if (result < 0) break;
            if (!(wait.revents & POLLIN)) continue;
            int connection = accept(listener.socket, NULL, NULL);
            if (connection < 0) continue;
            APProcessSnapshot peer;
            // 先取内核对端、绑定本次 spawn 的直接子进程，再允许读任何帧。
            if (APProcessPeerRead(connection, &peer) && peer.pid == _pid && APPluginChildRole(&peer) &&
                APPluginSameExecutable(&own, &peer)) { _child = peer; _fd = connection; break; }
            close(connection);
        }
        CloseListener(&listener);
        if (_fd < 0 || fcntl(_fd, F_SETFD, FD_CLOEXEC)) { [self ap_stop]; return Reject(error, _fault); }
        NSData *ready = APPluginReceive(_fd, &_child, APPluginReady, 1, 1, deadline, Guard, (__bridge void *)self);
        if (ready.length != 1 || ((const uint8_t *)ready.bytes)[0] != 1) {
            APPluginHostError code = ready.length == 1 ? APPluginHostIsolationUnavailable : _fault;
            [self ap_stop]; return Reject(error, code);
        }
        // 握手期间可能被停用或换包；发出任何源码之前再次复核。
        NSData *bytes = [_store validateRecord:_record error:error] ? LoadBytes(prepared, _record) : nil;
        if (!bytes) { [self ap_stop]; if (!error || !*error) Reject(error, APPluginHostTransport); return NO; }
        if (!APPluginSend(_fd, &_child, APPluginLoad, 2, bytes, APPluginLoadLimit, deadline, Guard, (__bridge void *)self)) {
            [self ap_stop]; return Reject(error, _fault);
        }
        NSDictionary *loaded = APPluginDecodeJSON(APPluginReceive(_fd, &_child, APPluginLoaded, 2, APPluginJSONLimit, deadline, Guard, (__bridge void *)self));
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
        BOOL offersQuota = [kind isEqual:@"tool"] && [_record.requestedCapabilities containsObject:@"quota.refresh"];
        uint64_t deadline = APPluginMonotonicNS() + (offersQuota ? 15000000000ull : 4000000000ull);
        NSUInteger serviceCount = 0;
        if (!APPluginSend(_fd, &_child, APPluginRequest, _sequence, body, APPluginJSONLimit, deadline, Guard, (__bridge void *)self)) {
            [self ap_stop]; Reject(error, _fault); return nil;
        }
        NSData *reply = nil;
        while (!reply && _serviceSequence < UINT64_MAX) {
            APPluginOperation operation = 0;
            uint64_t serviceSequence = 0;
            NSData *frame = APPluginReceiveAny(_fd, &_child, APPluginJSONLimit, deadline, Guard,
                                               (__bridge void *)self, &operation, &serviceSequence);
            if (!frame) break;
            if (operation == APPluginResult && serviceSequence == _sequence) { reply = frame; break; }
            if (operation != APPluginServiceRequest || serviceSequence != _serviceSequence ||
                !offersQuota || !_quotaRefreshHandler || ++serviceCount > 8 ||
                ![_store validateRecord:_record error:error]) break;
            NSDictionary *service = APPluginDecodeJSON(frame);
            if (service.count != 2 || !APPluginOnlyKeys(service, @[@"kind", @"options"]) ||
                ![service[@"kind"] isEqual:@"quota.refresh"] || ![service[@"options"] isKindOfClass:NSDictionary.class] ||
                !APPluginOnlyKeys(service[@"options"], @[@"provider", @"accountID", @"storeID", @"chatID"])) break;
            NSDictionary *options = service[@"options"];
            if ((options[@"provider"] && !APPluginText(options[@"provider"], 64, NO)) ||
                (options[@"accountID"] && !APPluginText(options[@"accountID"], 256, NO)) ||
                (options[@"storeID"] && !APPluginText(options[@"storeID"], 256, NO)) ||
                (options[@"chatID"] && !APPluginText(options[@"chatID"], 36, NO))) break;
            NSDictionary *serviceResult = _quotaRefreshHandler(options);
            NSData *serviceBytes = serviceResult ? APPluginEncodeJSON(serviceResult) : nil;
            if (!serviceBytes || ![_store validateRecord:_record error:error] || !APPluginSend(_fd, &_child, APPluginServiceResult, _serviceSequence, serviceBytes,
                                               APPluginJSONLimit, deadline, Guard, (__bridge void *)self)) break;
            _serviceSequence++;
        }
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
    BOOL toggle = [surface isEqual:@"settingsToggle"];
    if (![_record.requestedCapabilities containsObject:@"ui.register"] || revision >= 1000000000 ||
        !APPluginText(surface, 32, NO) || !APPluginText(target, 64, NO) ||
        !APPluginOnlyKeys(input, toggle ? @[@"value"] : @[]) ||
        (toggle && (input.count != 1 || CFGetTypeID((__bridge CFTypeRef)input[@"value"]) != CFBooleanGetTypeID()))) {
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
- (BOOL)validateRunning:(NSError **)error {
    if (error) *error = nil;
    [_lock lock];
    @try {
        if (![self ap_guard] || (_sequence && !APProcessPeerMatches(_fd, &_child))) { [self ap_stop]; return Reject(error, _fault); }
        if (![_store validateRecord:_record error:error]) { [self ap_stop]; return NO; }
        return YES;
    } @finally { [_lock unlock]; }
}
- (void)revoke { atomic_store(&_revoked, true); }
- (BOOL)stop:(NSError **)error {
    if (error) *error = nil;
    [self revoke]; [_lock lock];
    BOOL stopped = [self ap_stop]; [_lock unlock];
    return stopped ? YES : Reject(error, APPluginHostResourceLimit);
}
- (void)dealloc { [self stop:nil]; }
@end
