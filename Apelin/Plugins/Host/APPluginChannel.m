// SPDX-License-Identifier: MIT
#import "APPluginChannel.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

uint64_t APPluginMonotonicNS(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) || now.tv_sec < 0) return 0;
    return (uint64_t)now.tv_sec * 1000000000ull + (uint64_t)now.tv_nsec;
}
static void Put32(uint8_t *p, uint32_t value) {
    for (int i = 3; i >= 0; --i) { p[i] = value & 255; value >>= 8; }
}
static uint32_t Get32(const uint8_t *p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}
static void Header(uint8_t *p, APPluginOperation operation, uint64_t sequence, uint32_t length) {
    memset(p, 0, APPluginFrameHeaderSize);
    memcpy(p, "APLG", 4); p[4] = 1; p[5] = operation;
    Put32(p + 8, (uint32_t)(sequence >> 32)); Put32(p + 12, (uint32_t)sequence); Put32(p + 16, length);
}
bool APPluginDecodeHeader(const uint8_t *p, APPluginOperation operation, uint64_t sequence,
                          uint32_t limit, uint32_t *length) {
    if (length) *length = 0;
    if (!p || !length || !sequence || operation < APPluginReady || operation > APPluginServiceResult ||
        memcmp(p, "APLG", 4) || p[4] != 1 || p[5] != operation || p[6] || p[7] ||
        Get32(p + 8) != (uint32_t)(sequence >> 32) || Get32(p + 12) != (uint32_t)sequence ||
        Get32(p + 20) || Get32(p + 16) > limit || limit > APPluginLoadLimit) return false;
    *length = Get32(p + 16); return true;
}
static bool Check(int fd, const APProcessSnapshot *peer, uint64_t deadline, APPluginGuard guard, void *context) {
    uint64_t now = APPluginMonotonicNS();
    return now && now < deadline && peer && (!guard || guard(context)) && APProcessPeerMatches(fd, peer);
}
static bool Transfer(int fd, const APProcessSnapshot *peer, void *bytes, size_t length, bool writing,
                     uint64_t deadline, APPluginGuard guard, void *context) {
    uint8_t *cursor = bytes;
    while (length) {
        if (!Check(fd, peer, deadline, guard, context)) return false;
        struct pollfd p = {.fd = fd, .events = writing ? POLLOUT : POLLIN};
        int result = poll(&p, 1, 20);
        if (result < 0 && errno == EINTR) continue;
        if (result < 0 || (p.revents & (POLLERR | POLLNVAL))) return false;
        if (!result) continue;
        // 不把 poll 可读当成身份凭证；每次 recv 前重验内核对端。
        if (!Check(fd, peer, deadline, guard, context)) return false;
        ssize_t count = writing ? send(fd, cursor, length, MSG_DONTWAIT) : recv(fd, cursor, length, MSG_DONTWAIT);
        if (count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        if (count <= 0) return false;
        cursor += count; length -= (size_t)count;
    }
    return Check(fd, peer, deadline, guard, context);
}
BOOL APPluginSend(int fd, const APProcessSnapshot *peer, APPluginOperation operation, uint64_t sequence,
                  NSData *body, uint32_t limit, uint64_t deadline, APPluginGuard guard, void *context) {
    if (!body || body.length > limit || limit > APPluginLoadLimit || !sequence ||
        operation < APPluginReady || operation > APPluginServiceResult || !Check(fd, peer, deadline, guard, context)) return NO;
    int one = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one))) return NO;
    uint8_t header[APPluginFrameHeaderSize]; Header(header, operation, sequence, (uint32_t)body.length);
    return Transfer(fd, peer, header, sizeof(header), true, deadline, guard, context) &&
        Transfer(fd, peer, (void *)body.bytes, body.length, true, deadline, guard, context);
}
NSData *APPluginReceiveAny(int fd, const APProcessSnapshot *peer, uint32_t limit, uint64_t deadline,
                            APPluginGuard guard, void *context, APPluginOperation *operation, uint64_t *sequence) {
    if (operation) *operation = 0;
    if (sequence) *sequence = 0;
    uint8_t header[APPluginFrameHeaderSize];
    if (!Check(fd, peer, deadline, guard, context) ||
        !Transfer(fd, peer, header, sizeof(header), false, deadline, guard, context)) return nil;
    APPluginOperation decodedOperation = (APPluginOperation)header[5];
    uint64_t decodedSequence = ((uint64_t)Get32(header + 8) << 32) | Get32(header + 12);
    uint32_t length = 0;
    if (!decodedSequence || !APPluginDecodeHeader(header, decodedOperation, decodedSequence, limit, &length)) return nil;
    NSMutableData *body = [NSMutableData dataWithLength:length];
    if (!Transfer(fd, peer, body.mutableBytes, length, false, deadline, guard, context)) return nil;
    if (operation) *operation = decodedOperation;
    if (sequence) *sequence = decodedSequence;
    return body.copy;
}

NSData *APPluginReceive(int fd, const APProcessSnapshot *peer, APPluginOperation operation, uint64_t sequence,
                        uint32_t limit, uint64_t deadline, APPluginGuard guard, void *context) {
    uint8_t header[APPluginFrameHeaderSize]; uint32_t length = 0;
    if (!Check(fd, peer, deadline, guard, context) ||
        !Transfer(fd, peer, header, sizeof(header), false, deadline, guard, context) ||
        !Check(fd, peer, deadline, guard, context) ||
        !APPluginDecodeHeader(header, operation, sequence, limit, &length)) return nil;
    NSMutableData *body = [NSMutableData dataWithLength:length];
    if (!Transfer(fd, peer, body.mutableBytes, length, false, deadline, guard, context)) return nil;
    return body.copy;
}
NSData *APPluginEncodeJSON(NSDictionary *value) {
    if (![NSJSONSerialization isValidJSONObject:value]) return nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingSortedKeys error:nil];
    return data.length <= APPluginJSONLimit && APPluginDecodeJSON(data) ? data : nil;
}
NSDictionary *APPluginDecodeJSON(NSData *bytes) {
    if (!bytes || bytes.length > APPluginJSONLimit) return nil;
    NSString *text = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
    id value = text ? APPluginParseJSON(text, nil) : nil;
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}
bool APPluginMainRole(const APProcessSnapshot *p) {
    if (!p || !p->arguments.count) return false;
    for (uint32_t i = 1; i < p->arguments.count; ++i) {
        const char *argument = APProcessArgument(p, i);
        if (!argument || !strncmp(argument, "--pet-", 6) || !strncmp(argument, "--plugin-host", 13)) return false;
    }
    return true;
}
bool APPluginChildRole(const APProcessSnapshot *p) {
    const char *argument = p ? APProcessArgument(p, 1) : NULL;
    return p && p->arguments.count == 2 && argument && !strcmp(argument, "--plugin-host");
}
#ifndef AP_PLUGIN_HOST_TEST
static bool ExecutableBasenameIs(const APProcessSnapshot *p, const char *expected) {
    const char *path = APProcessExecutable(p);
    const char *slash = path ? strrchr(path, '/') : NULL;
    return path && slash && expected && !strcmp(slash + 1, expected);
}
#endif
bool APPluginMainExecutable(const APProcessSnapshot *p) {
#ifdef AP_PLUGIN_HOST_TEST
    return p && APProcessSnapshotIsMobile(p) && APProcessSnapshotHasTrustedExecutable(p);
#else
    return p && APProcessSnapshotIsMobile(p) && APProcessSnapshotHasTrustedExecutable(p) && ExecutableBasenameIs(p, "Apelin");
#endif
}
bool APPluginChildExecutable(const APProcessSnapshot *p) {
#ifdef AP_PLUGIN_HOST_TEST
    return p && APProcessSnapshotIsMobile(p) && APProcessSnapshotHasTrustedExecutable(p);
#else
    return p && APProcessSnapshotIsMobile(p) && APProcessSnapshotHasTrustedExecutable(p) && ExecutableBasenameIs(p, "ApelinPluginHost");
#endif
}
bool APPluginChildExecutableMatches(const APProcessSnapshot *p, const char *expected) {
#ifdef AP_PLUGIN_HOST_TEST
    return p && APProcessSnapshotIsMobile(p) && APProcessSnapshotHasTrustedExecutable(p) && expected && APProcessExecutable(p);
#else
    return p && APProcessSnapshotIsMobile(p) && APProcessSnapshotHasTrustedExecutable(p) && expected &&
        APProcessExecutable(p) && !strcmp(APProcessExecutable(p), expected);
#endif
}
bool APPluginDistinctExecutables(const APProcessSnapshot *left, const APProcessSnapshot *right) {
    return left && right && left->pid != right->pid && APProcessSnapshotIsMobile(left) && APProcessSnapshotIsMobile(right) &&
        APProcessSnapshotHasTrustedExecutable(left) && APProcessSnapshotHasTrustedExecutable(right) &&
#ifdef AP_PLUGIN_HOST_TEST
        true;
#else
        (left->executableDevice != right->executableDevice || left->executableInode != right->executableInode ||
         strcmp(left->executable, right->executable) != 0);
#endif
}
