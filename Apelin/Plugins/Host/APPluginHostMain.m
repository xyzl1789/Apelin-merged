// SPDX-License-Identifier: MIT
#import "APPluginHost.h"
#import "APPluginChannel.h"
#import "../Storage/APPluginArchive.h"
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sysexits.h>
#include <unistd.h>

static uint32_t ReadLength(const uint8_t *p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}
static APPluginRuntime *Load(NSData *data) {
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
    return [runtime activateEnabled:YES approvedDigest:prepared.reviewDigest capabilities:prepared.requestedCapabilities error:nil] ? runtime : nil;
}
static bool ParentAlive(void *context) {
    const APProcessSnapshot *parent = context;
    APProcessSnapshot current;
    return getppid() == parent->pid && APProcessSnapshotRead(parent->pid, &current) && APProcessSnapshotEqual(parent, &current);
}
int APPluginHostMain(void) {
    @autoreleasepool {
        APProcessSnapshot own, parent;
        if (!APProcessSnapshotRead(getpid(), &own) || !APPluginChildRole(&own) ||
            !APProcessSnapshotRead(getppid(), &parent) || !APPluginMainRole(&parent) ||
            !APPluginSameExecutable(&own, &parent)) return EX_NOPERM;
        // FD 3 仅发现本次私有端点。socketpair 的内核 peer 可能仍是 spawn 前的父进程，不能用它冒充子角色。
        struct sockaddr_un address = {0}; socklen_t size = sizeof(address);
        int socketType = 0; socklen_t optionSize = sizeof(socketType);
        if (getsockname(3, (struct sockaddr *)&address, &size) || address.sun_family != AF_UNIX ||
            size > sizeof(address) || !memchr(address.sun_path, 0, sizeof(address.sun_path)) || !address.sun_path[0] ||
            getsockopt(3, SOL_SOCKET, SO_TYPE, &socketType, &optionSize) || optionSize != sizeof(socketType) || socketType != SOCK_STREAM) return EX_NOPERM;
        close(3);
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return EX_OSERR;
        if (fcntl(fd, F_SETFD, FD_CLOEXEC) || connect(fd, (struct sockaddr *)&address, size) ||
            !APProcessPeerMatches(fd, &parent) || !ParentAlive(&parent)) { close(fd); return EX_NOPERM; }
        // 先认证，再隔离，然后才向主应用发原生门禁结果；此之前不接收一字节清单／源码。
        bool isolated = APPluginApplyIsolation(&own);
        uint8_t ready = isolated ? 1 : 0;
        uint64_t deadline = APPluginMonotonicNS() + 4000000000ull;
        if (!APPluginSend(fd, &parent, APPluginReady, 1, [NSData dataWithBytes:&ready length:1], 1,
                          deadline, ParentAlive, &parent) || !isolated) { close(fd); return EX_UNAVAILABLE; }
        NSData *data = APPluginReceive(fd, &parent, APPluginLoad, 2, APPluginLoadLimit, deadline, ParentAlive, &parent);
        APPluginRuntime *runtime = data ? Load(data) : nil;
        data = nil;
        NSData *loaded = runtime ? APPluginEncodeJSON(@{@"tools": runtime.toolDescriptors, @"hooks": runtime.hookEvents}) : nil;
        if (!loaded || !APPluginSend(fd, &parent, APPluginLoaded, 2, loaded, APPluginJSONLimit, deadline, ParentAlive, &parent)) {
            [runtime stop]; close(fd); return EX_DATAERR;
        }
        uint64_t sequence = 3;
        __block uint64_t serviceSequence = 1;
        const APProcessSnapshot *servicePeer = &parent;
        [runtime setQuotaRefreshHandler:^NSDictionary *(NSDictionary *options) {
            if (!options || serviceSequence == UINT64_MAX) return nil;
            NSDictionary *request = @{ @"kind": @"quota.refresh", @"options": options };
            NSData *body = APPluginEncodeJSON(request);
            uint64_t serviceDeadline = APPluginMonotonicNS() + 14000000000ull;
            if (!body || !APPluginSend(fd, servicePeer, APPluginServiceRequest, serviceSequence, body,
                                       APPluginJSONLimit, serviceDeadline, ParentAlive, (void *)servicePeer)) return nil;
            NSData *reply = APPluginReceive(fd, servicePeer, APPluginServiceResult, serviceSequence,
                                            APPluginJSONLimit, serviceDeadline, ParentAlive, (void *)servicePeer);
            NSDictionary *result = APPluginDecodeJSON(reply);
            serviceSequence++;
            return result;
        }];
        while (sequence < UINT64_MAX && runtime.isRunning) {
            @autoreleasepool {
                // 每个宿主只接一种请求包形状；工具与钩子由严格的 kind 区分，非任意方法分派。
                deadline = APPluginMonotonicNS() + 10000000000ull;
                NSData *request = APPluginReceive(fd, &parent, APPluginRequest, sequence, APPluginJSONLimit, deadline, ParentAlive, &parent);
                NSDictionary *value = APPluginDecodeJSON(request);
                if (value.count != 3 || !APPluginOnlyKeys(value, @[@"kind", @"name", @"payload"]) ||
                    !APPluginText(value[@"name"], 128, NO) || !APPluginText(value[@"payload"], APPluginJSONLimit, NO) ||
                    ![@[@"tool", @"hook", @"uiSnapshot", @"ui", @"uiMessage"] containsObject:value[@"kind"]]) break;
                NSError *failure = nil;
                NSDictionary *result;
                if ([value[@"kind"] isEqual:@"tool"]) result = [runtime callTool:value[@"name"] argumentsJSON:value[@"payload"] error:&failure];
                else if ([value[@"kind"] isEqual:@"hook"]) result = [runtime runHook:value[@"name"] payloadJSON:value[@"payload"] error:&failure];
                else if ([value[@"kind"] isEqual:@"ui"]) result = [runtime runUIAction:value[@"name"] requestJSON:value[@"payload"] error:&failure];
                else if ([value[@"kind"] isEqual:@"uiMessage"]) result = [runtime runUIPanelMessage:value[@"name"] payloadJSON:value[@"payload"] error:&failure];
                else if ([value[@"name"] isEqual:@"snapshot"] && [value[@"payload"] isEqual:@"{}"]) result = [runtime uiSnapshot:&failure];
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
