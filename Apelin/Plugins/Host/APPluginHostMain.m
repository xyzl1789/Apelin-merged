// SPDX-License-Identifier: MIT
#import "APPluginHost.h"
#import "APPluginChannel.h"
#import "../Storage/APPluginArchive.h"
#include <errno.h>
#include <fcntl.h>
#include <os/log.h>
#include <poll.h>
#include <sys/resource.h>
static BOOL RenewCPUAllowance(void) {
    struct rusage usage; struct rlimit limit, actual;
    if (getrusage(RUSAGE_SELF, &usage) || getrlimit(RLIMIT_CPU, &limit)) return NO;
    uint64_t used = (uint64_t)usage.ru_utime.tv_sec + (uint64_t)usage.ru_stime.tv_sec + 2;
    if (used > UINT64_MAX - 8 || limit.rlim_max <= used) return NO;
    limit.rlim_cur = MIN(limit.rlim_max, used + 8);
    return !setrlimit(RLIMIT_CPU, &limit) && !getrlimit(RLIMIT_CPU, &actual) && actual.rlim_cur == limit.rlim_cur;
}
#include <sys/socket.h>
#include <sys/un.h>
#include <sysexits.h>
#include <unistd.h>

static os_log_t APPluginHostMainLog(void) {
    static os_log_t log;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ log = os_log_create("wiki.qaq.apelin", "PluginHost"); });
    return log;
}

static uint32_t ReadLength(const uint8_t *p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}
static APPluginRuntime *Load(NSData *data, id (^service)(NSDictionary *request)) {
    if (data.length < 12 || data.length > APPluginLoadLimit) return nil;
    const uint8_t *bytes = data.bytes;
    uint32_t manifestLength = ReadLength(bytes), sourceLength = ReadLength(bytes + 4), grantLength = ReadLength(bytes + 8);
    BOOL archived = manifestLength == 0;
    if (manifestLength > APPluginManifestLimit || !sourceLength ||
        sourceLength > (archived ? APPluginPanelArchiveLimit : APPluginSourceLimit) || !grantLength || grantLength > 4096 ||
        (uint64_t)manifestLength + sourceLength + grantLength + 12 != data.length) return nil;
    NSData *sourceBytes = [data subdataWithRange:NSMakeRange(12 + manifestLength, sourceLength)];
    NSData *manifestBytes;
    NSMutableDictionary *panelFiles = nil;
    if (archived) {
        panelFiles = [APPluginReadPackageZIP(sourceBytes, nil) mutableCopy];
        manifestBytes = panelFiles[@"manifest.json"];
        sourceBytes = panelFiles[@"backend.js"];
        [panelFiles removeObjectsForKeys:@[@"manifest.json", @"backend.js"]];
        if (!panelFiles.count || !manifestBytes || !sourceBytes) return nil;
    } else {
        manifestBytes = [data subdataWithRange:NSMakeRange(12, manifestLength)];
    }
    NSString *manifest = [[NSString alloc] initWithData:manifestBytes encoding:NSUTF8StringEncoding];
    NSString *source = [[NSString alloc] initWithData:sourceBytes encoding:NSUTF8StringEncoding];
    NSDictionary *grant = APPluginDecodeJSON([NSData dataWithBytes:bytes + 12 + manifestLength + sourceLength length:grantLength]);
    if (!manifest || !source || grant.count != 4 || !APPluginOnlyKeys(grant, @[@"identifier", @"digest", @"capabilities", @"revision"]) ||
        ![grant[@"revision"] isKindOfClass:NSString.class] || ![[NSUUID alloc] initWithUUIDString:grant[@"revision"]]) return nil;
    APPreparedPlugin *prepared = APPreparePluginWithPanelFiles(manifest, source, panelFiles ?: @{}, nil);
    if (!prepared || ![prepared.identifier isEqual:grant[@"identifier"]] || ![prepared.reviewDigest isEqual:grant[@"digest"]] ||
        ![prepared.requestedCapabilities isEqual:grant[@"capabilities"]]) return nil;
    APPluginRuntime *runtime = [[APPluginRuntime alloc] initWithPreparedPlugin:prepared];
    [runtime setNativeRequestHandler:^id(NSString *operation, NSDictionary *payload) {
        return service(@{@"kind": @"native", @"operation": operation, @"payload": payload});
    }];
    [runtime setConfigurationRequestHandler:^id(NSString *operation, NSDictionary *payload) {
        return service(@{@"kind": @"configuration", @"operation": operation, @"payload": payload});
    }];
    [runtime setPetRequestHandler:^id(NSString *operation, NSDictionary *payload) {
        return service(@{@"kind": @"pet", @"operation": operation, @"payload": payload});
    }];
    [runtime setLogHandler:^BOOL(NSString *level, NSString *message) {
        return [service(@{@"kind": @"log", @"level": level, @"message": message}) isEqual:@YES];
    }];
    [runtime setQuotaRefreshHandler:^NSDictionary *(NSDictionary *options) {
        id value = service(@{@"kind": @"quota.refresh", @"options": options});
        return [value isKindOfClass:NSDictionary.class] ? value : nil;
    }];
    return [runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:prepared.requestedCapabilities error:nil] ? runtime : nil;
}
static bool ParentAlive(void *context) {
    const APProcessSnapshot *parent = context;
    APProcessSnapshot current;
    return getppid() == parent->pid && APProcessSnapshotRead(parent->pid, &current) && APProcessSnapshotEqual(parent, &current);
}
int APPluginHostMain(void) {
    @autoreleasepool {
        os_log(APPluginHostMainLog(), "phase=entry");
        APProcessSnapshot own, parent;
        if (!APProcessSnapshotRead(getpid(), &own) || !APPluginChildRole(&own) || !APPluginChildExecutable(&own) ||
            !APProcessSnapshotRead(getppid(), &parent) || !APPluginMainRole(&parent) || !APPluginMainExecutable(&parent) ||
            !APPluginDistinctExecutables(&own, &parent)) {
            os_log_error(APPluginHostMainLog(), "phase=identity-rejected errno=%d", errno);
            return EX_NOPERM;
        }
        os_log(APPluginHostMainLog(), "phase=identity-accepted");
        // FD 3 仅发现本次私有端点。socketpair 的内核 peer 可能仍是 spawn 前的父进程，不能用它冒充子角色。
        struct sockaddr_un address = {0}; socklen_t size = sizeof(address);
        int socketType = 0; socklen_t optionSize = sizeof(socketType);
        if (getsockname(3, (struct sockaddr *)&address, &size) || address.sun_family != AF_UNIX ||
            size > sizeof(address) || !memchr(address.sun_path, 0, sizeof(address.sun_path)) || !address.sun_path[0] ||
            getsockopt(3, SOL_SOCKET, SO_TYPE, &socketType, &optionSize) || optionSize != sizeof(socketType) || socketType != SOCK_STREAM) {
            os_log_error(APPluginHostMainLog(), "phase=listener-fd-invalid errno=%d", errno);
            return EX_NOPERM;
        }
        close(3);
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) {
            os_log_error(APPluginHostMainLog(), "phase=socket errno=%d", errno);
            return EX_OSERR;
        }
        if (fcntl(fd, F_SETFD, FD_CLOEXEC) || connect(fd, (struct sockaddr *)&address, size) ||
            !APProcessPeerMatches(fd, &parent) || !ParentAlive(&parent)) {
            os_log_error(APPluginHostMainLog(), "phase=connect-or-peer errno=%d", errno);
            close(fd); return EX_NOPERM;
        }
        os_log(APPluginHostMainLog(), "phase=peer-authenticated");
        // 先认证，再收紧可用的进程资源上限；此之前不接收一字节清单／源码。
        bool limited = APPluginApplyResourceLimits(&own);
        uint8_t ready = limited ? 1 : 0;
        os_log(APPluginHostMainLog(), "phase=resource-limits ok=%d", limited);
        uint64_t deadline = APPluginMonotonicNS() + 4000000000ull;
        if (!APPluginSend(fd, &parent, APPluginReady, 1, [NSData dataWithBytes:&ready length:1], 1,
                          deadline, ParentAlive, &parent) || !limited) {
            os_log_error(APPluginHostMainLog(), "phase=ready-send-failed errno=%d", errno);
            close(fd); return EX_UNAVAILABLE;
        }
        os_log(APPluginHostMainLog(), "phase=ready-sent");
        __block uint64_t serviceSequence = 1, turnDeadline = deadline;
        const APProcessSnapshot *servicePeer = &parent;
        id (^service)(NSDictionary *) = ^id(NSDictionary *request) {
            if (serviceSequence == UINT64_MAX || !ParentAlive((void *)servicePeer)) return nil;
            NSData *body = APPluginEncodeJSON(request);
            uint64_t serviceDeadline = MIN(turnDeadline, APPluginMonotonicNS() + ([request[@"kind"] isEqual:@"quota.refresh"] ? 13000000000ull : 2500000000ull));
            if (!body || !APPluginSend(fd, servicePeer, APPluginServiceRequest, serviceSequence, body,
                                       APPluginJSONLimit, serviceDeadline, ParentAlive, (void *)servicePeer)) return nil;
            NSDictionary *reply = APPluginDecodeJSON(APPluginReceive(fd, servicePeer, APPluginServiceResult, serviceSequence,
                                            APPluginJSONLimit, serviceDeadline, ParentAlive, (void *)servicePeer));
            serviceSequence++;
            return reply.count == 1 && APPluginOnlyKeys(reply, @[@"value"]) ? reply[@"value"] : nil;
        };
        NSData *data = APPluginReceive(fd, &parent, APPluginLoad, 2, APPluginLoadLimit, deadline, ParentAlive, &parent);
        APPluginRuntime *runtime = data ? Load(data, service) : nil;
        os_log(APPluginHostMainLog(), "phase=load completed=%d", runtime != nil);
        data = nil;
        NSData *loaded = runtime ? APPluginEncodeJSON(@{@"tools": runtime.toolDescriptors, @"hooks": runtime.hookEvents}) : nil;
        if (!loaded || !APPluginSend(fd, &parent, APPluginLoaded, 2, loaded, APPluginJSONLimit, deadline, ParentAlive, &parent)) {
            os_log_error(APPluginHostMainLog(), "phase=loaded-send-failed errno=%d", errno);
            [runtime stop]; close(fd); return EX_DATAERR;
        }
        os_log(APPluginHostMainLog(), "phase=loaded-sent");
        uint64_t sequence = 3;
        while (sequence < UINT64_MAX && runtime.isRunning) {
            @autoreleasepool {
                // 每个宿主只接一种请求包形状；工具与钩子由严格的 kind 区分，非任意方法分派。
                // 空闲不执行 JS，不按十秒寿命退出；先等认证父请求，首字节后整帧仍限四秒。
                struct pollfd pending = {.fd = fd, .events = POLLIN};
                int status = 0;
                while (ParentAlive(&parent) && APProcessPeerMatches(fd, &parent) && (status = poll(&pending, 1, 250)) == 0) {}
                if (status < 0 && errno == EINTR) continue;
                if (status <= 0 || !(pending.revents & POLLIN)) break;
                deadline = APPluginMonotonicNS() + 4000000000ull;
                NSData *request = APPluginReceive(fd, &parent, APPluginRequest, sequence, APPluginJSONLimit, deadline, ParentAlive, &parent);
                turnDeadline = APPluginMonotonicNS() + 14000000000ull;
                NSDictionary *value = APPluginDecodeJSON(request);
                if (value.count != 3 || !APPluginOnlyKeys(value, @[@"kind", @"name", @"payload"]) ||
                    !APPluginText(value[@"name"], 128, NO) || !APPluginText(value[@"payload"], APPluginJSONLimit, NO) ||
                    ![@[@"tool", @"hook", @"uiSnapshot", @"ui", @"uiMessage", @"tick", @"configuration", @"petAction"] containsObject:value[@"kind"]] || !RenewCPUAllowance()) break;
                NSError *failure = nil;
                NSDictionary *result;
                if ([value[@"kind"] isEqual:@"tool"]) result = [runtime callTool:value[@"name"] argumentsJSON:value[@"payload"] error:&failure];
                else if ([value[@"kind"] isEqual:@"hook"]) result = [runtime runHook:value[@"name"] payloadJSON:value[@"payload"] error:&failure];
                else if ([value[@"kind"] isEqual:@"ui"]) result = [runtime runUIAction:value[@"name"] requestJSON:value[@"payload"] error:&failure];
                else if ([value[@"kind"] isEqual:@"uiMessage"]) result = [runtime runUIPanelMessage:value[@"name"] payloadJSON:value[@"payload"] error:&failure];
                else if ([value[@"kind"] isEqual:@"petAction"] && [value[@"payload"] isEqual:@"{}"]) result = [runtime invokePetAction:value[@"name"] error:&failure];
                else if ([value[@"kind"] isEqual:@"tick"] && [value[@"name"] isEqual:@"tick"] && [value[@"payload"] isEqual:@"{}"]) result = [runtime tick:&failure];
                else if ([value[@"kind"] isEqual:@"configuration"] && [value[@"name"] isEqual:@"changed"]) result = [runtime configurationChangedJSON:value[@"payload"] error:&failure];
                else if ([value[@"kind"] isEqual:@"uiSnapshot"] && [value[@"name"] isEqual:@"snapshot"] && [value[@"payload"] isEqual:@"{}"]) result = [runtime uiSnapshot:&failure];
                else result = nil;
                NSData *response = APPluginEncodeJSON(result ?: @{@"hostError": @(failure ? failure.code : APPluginScriptFailed)});
                // 执行不能借“接收时的十秒空闲期”延期；主应用还有独立的整轮四秒监督。
                deadline = APPluginMonotonicNS() + 1000000000ull;
                if (!response || !APPluginSend(fd, &parent, APPluginResult, sequence, response, APPluginJSONLimit,
                                               deadline, ParentAlive, &parent) || !result) break;
                sequence++;
            }
        }
        [runtime revoke]; [runtime stop]; close(fd);
        return EX_OK;
    }
}
