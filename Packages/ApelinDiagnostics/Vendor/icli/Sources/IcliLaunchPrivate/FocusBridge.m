// Copyright (c) 2026 Apelin-merged contributors. SPDX-License-Identifier: MIT
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/sysctl.h>
#import <sys/stat.h>
#import <poll.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <limits.h>

extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);

static char *focusFailure(NSString *reason) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"bundle_id": @"", @"verified": @NO,
        @"source": @"springboard_focus", @"reason": reason} options:0 error:nil];
    return data ? strndup(data.bytes, data.length) : strdup("{}");
}

static BOOL focusSystemProcess(pid_t pid) {
    char path[PATH_MAX], actual[PATH_MAX], expected[PATH_MAX];
    const char *shell = "/System/Library/CoreServices/SpringBoard.app/SpringBoard";
    struct stat st;
    return pid > 0 && proc_pidpath(pid, path, sizeof(path)) > 0 && realpath(path, actual) &&
        realpath(shell, expected) && strcmp(actual, expected) == 0 && stat(actual, &st) == 0 &&
        S_ISREG(st.st_mode) && st.st_uid == 0 && (st.st_mode & 0022) == 0;
}

static pid_t focusShellPID(void) {
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL};
    size_t length = 0;
    if (sysctl(mib, 3, NULL, &length, NULL, 0) != 0 || length > 16 * 1024 * 1024) return 0;
    length += 64 * sizeof(struct kinfo_proc);
    struct kinfo_proc *rows = calloc(1, length);
    if (!rows) return 0;
    pid_t result = 0;
    if (sysctl(mib, 3, rows, &length, NULL, 0) == 0) {
        for (size_t i = 0; i < length / sizeof(*rows); i++) {
            if (rows[i].kp_proc.p_stat != SZOMB && strcmp(rows[i].kp_proc.p_comm, "SpringBoard") == 0 &&
                focusSystemProcess(rows[i].kp_proc.p_pid)) { result = rows[i].kp_proc.p_pid; break; }
        }
    }
    free(rows);
    return result;
}

static BOOL focusWait(int fd, short events, NSTimeInterval deadline) {
    while (true) {
        NSTimeInterval left = deadline - NSProcessInfo.processInfo.systemUptime;
        if (left <= 0) return NO;
        struct pollfd item = {.fd = fd, .events = events};
        int result = poll(&item, 1, (int)(left * 1000) + 1);
        if (result < 0 && errno == EINTR) continue;
        return result > 0 && (item.revents & (events | POLLHUP)) && !(item.revents & (POLLERR | POLLNVAL));
    }
}

static BOOL focusIdentity(pid_t pid, NSString *bundleID) {
    if (pid <= 0 || bundleID.length == 0 || bundleID.length > 256) return NO;
    if ([bundleID isEqual:@"com.apple.springboard"]) return focusSystemProcess(pid);
    char path[PATH_MAX], canonical[PATH_MAX];
    if (proc_pidpath(pid, path, sizeof(path)) <= 0 || !realpath(path, canonical)) return NO;
    NSString *executable = @(canonical);
    NSRange boundary = [executable rangeOfString:@".app/" options:NSBackwardsSearch];
    if (boundary.location == NSNotFound) return NO;
    NSString *folder = [executable substringToIndex:boundary.location + 4];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[folder stringByAppendingPathComponent:@"Info.plist"]];
    NSString *name = info[@"CFBundleExecutable"];
    return [info[@"CFBundleIdentifier"] isEqual:bundleID] && [name isKindOfClass:NSString.class] &&
        [name rangeOfString:@"/"].location == NSNotFound &&
        [[folder stringByAppendingPathComponent:name] isEqual:executable];
}

// NULL 只表示未安装此可选桥。应答失败、身份不符或状态未知都不可回退成“已验证”。
char *icli_focus_bridge_json(void) {
#if TARGET_OS_TV
    return NULL;
#else
    pid_t shell = focusShellPID();
    if (shell <= 0) return NULL;
    char cache[PATH_MAX];
    if (!realpath("/var/mobile/Library/Caches", cache)) return NULL;
    struct sockaddr_un address = {0};
    address.sun_family = AF_UNIX;
    address.sun_len = sizeof(address);
    int length = snprintf(address.sun_path, sizeof(address.sun_path),
                          "%s/com.xyzl.apelin.focus.%d.sock", cache, shell);
    if (length <= 0 || (size_t)length >= sizeof(address.sun_path)) return focusFailure(@"invalid_endpoint");
    struct stat st;
    if (lstat(address.sun_path, &st) != 0) return errno == ENOENT ? NULL : focusFailure(@"endpoint_unavailable");
    if (!S_ISSOCK(st.st_mode) || st.st_uid != 501 || (st.st_mode & 0077) != 0)
        return focusFailure(@"untrusted_endpoint");
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return focusFailure(@"socket_unavailable");
    char *answer = NULL;
    @try {
        int flags = fcntl(fd, F_GETFL);
        if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0)
            return focusFailure(@"socket_configuration_failed");
        NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 0.35;
        int connected = connect(fd, (struct sockaddr *)&address, sizeof(address));
        if (connected < 0 && errno != EINPROGRESS) return focusFailure(@"connection_refused");
        if (connected < 0) {
            int error = 0; socklen_t size = sizeof(error);
            if (!focusWait(fd, POLLOUT, deadline) || getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) != 0 || error)
                return focusFailure(@"connection_timeout");
        }
        uid_t uid = (uid_t)-1; gid_t gid = (gid_t)-1;
        pid_t peer = 0; socklen_t size = sizeof(peer);
        if (getpeereid(fd, &uid, &gid) != 0 || uid != 501 ||
            getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) != 0 || size != sizeof(peer) ||
            peer != shell || !focusSystemProcess(peer)) return focusFailure(@"peer_identity_mismatch");
        char bytes[1024]; size_t used = 0;
        while (used < sizeof(bytes)) {
            if (!focusWait(fd, POLLIN, deadline)) return focusFailure(@"response_timeout");
            ssize_t count = recv(fd, bytes + used, sizeof(bytes) - used, 0);
            if (count == 0) break;
            if (count < 0) { if (errno == EINTR || errno == EAGAIN) continue; return focusFailure(@"read_failed"); }
            used += (size_t)count;
        }
        if (used == 0 || used == sizeof(bytes)) return focusFailure(@"invalid_response_size");
        id decoded = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:used] options:0 error:nil];
        if (![decoded isKindOfClass:NSDictionary.class] || ![decoded[@"version"] isEqual:@1])
            return focusFailure(@"invalid_response");
        if (![decoded[@"verified"] isEqual:@YES]) return focusFailure(@"focus_unavailable");
        NSString *bundle = decoded[@"bundle_id"]; NSNumber *number = decoded[@"pid"];
        if (![bundle isKindOfClass:NSString.class] || ![number isKindOfClass:NSNumber.class] ||
            number.longLongValue <= 0 || number.longLongValue > INT_MAX ||
            number.doubleValue != number.longLongValue || !focusIdentity(number.intValue, bundle) ||
            NSProcessInfo.processInfo.systemUptime >= deadline) return focusFailure(@"process_identity_mismatch");
        NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"bundle_id": bundle, @"pid": number,
            @"verified": @YES, @"source": @"springboard_focus"} options:0 error:nil];
        answer = data ? strndup(data.bytes, data.length) : focusFailure(@"encoding_failed");
    } @finally { close(fd); }
    return answer;
#endif
}
