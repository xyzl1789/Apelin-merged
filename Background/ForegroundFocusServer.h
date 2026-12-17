// Copyright (c) 2026 Apelin-merged contributors. SPDX-License-Identifier: MIT
// 仅传递当前前台身份；不控制应用，也不改变保活状态。
#import <Foundation/Foundation.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <limits.h>

extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
static dispatch_source_t APFFocusListener;

static BOOL APFFocusPeer(int client) {
    uid_t uid = (uid_t)-1; gid_t gid = (gid_t)-1;
    pid_t pid = 0; socklen_t size = sizeof(pid);
    char path[PATH_MAX], canonical[PATH_MAX]; struct stat st;
    return getpeereid(client, &uid, &gid) == 0 && (uid == 501 || uid == 0) &&
        getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 && size == sizeof(pid) && pid > 0 &&
        proc_pidpath(pid, path, sizeof(path)) > 0 && realpath(path, canonical) && stat(canonical, &st) == 0 &&
        S_ISREG(st.st_mode) && st.st_uid == 0 && (st.st_mode & 0022) == 0;
}

static NSDictionary *APFFocusSnapshot(void) {
    id manager = APFObject((id)objc_getClass("SBLockScreenManager"), "sharedInstance");
    SEL locked = sel_registerName("isUILocked");
    if (!manager || !APFSignature(object_getClass(manager), locked, "B", @[]))
        return @{@"version": @1, @"verified": @NO, @"reason": @"lock_state_unavailable"};
    if (((BOOL (*)(id, SEL))objc_msgSend)(manager, locked))
        return @{@"version": @1, @"verified": @NO, @"reason": @"locked"};
    id app = APFObject(UIApplication.sharedApplication, "_accessibilityFrontMostApplication");
    NSString *bundle = APFObject(app, "bundleIdentifier");
    id state = APFObject(app, "processState");
    SEL pidSelector = sel_registerName("pid");
    if (![bundle isKindOfClass:NSString.class] || bundle.length == 0 || bundle.length > 256 ||
        !APFSignature(object_getClass(state), pidSelector, "i", @[]))
        return @{@"version": @1, @"verified": @NO, @"reason": @"focus_unavailable"};
    int pid = ((int (*)(id, SEL))objc_msgSend)(state, pidSelector);
    if (pid <= 0) return @{@"version": @1, @"verified": @NO, @"reason": @"process_unavailable"};
    return @{@"version": @1, @"verified": @YES, @"bundle_id": bundle, @"pid": @(pid)};
}

static void APFStartFocusServer(void) {
    // 主队列只 accept 和写出小报文；不等待客户端输入，不加载额外私有框架。
    if (APFFocusListener) return;
#ifndef APELIN_FOREGROUND_TEST
    // iPad 的多窗口焦点还未核实，继续使用原诊断路径，不把单一 AX 应用当作唯一窗口。
    if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPhone) return;
#endif
    char cache[PATH_MAX]; struct stat directory;
    if (!realpath("/var/mobile/Library/Caches", cache) || stat(cache, &directory) != 0 ||
        !S_ISDIR(directory.st_mode) || directory.st_uid != 501) return;
    struct sockaddr_un address = {0};
    address.sun_family = AF_UNIX;
    int length = snprintf(address.sun_path, sizeof(address.sun_path),
                          "%s/com.xyzl.apelin.focus.%d.sock", cache, getpid());
    if (length <= 0 || (size_t)length >= sizeof(address.sun_path)) return;
    address.sun_len = sizeof(address);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return;
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 ||
        fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 || bind(fd, (struct sockaddr *)&address, sizeof(address)) < 0) {
        // 不删除已有路径：未知文件或旧实例不能被新模块覆盖。
        close(fd);
        os_log_error(APFLog(), "真实前台查询通道未启动");
        return;
    }
    if (chmod(address.sun_path, 0600) != 0 || listen(fd, 8) != 0) {
        close(fd);
        unlink(address.sun_path); // 此路径仅在本次成功 bind 后清理。
        return;
    }
    APFFocusListener = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, dispatch_get_main_queue());
    if (!APFFocusListener) { close(fd); unlink(address.sun_path); return; }
    dispatch_source_set_event_handler(APFFocusListener, ^{
        for (unsigned accepted = 0; accepted < 8; accepted++) {
            int client = accept(fd, NULL, NULL);
            if (client < 0) break;
            int noSignal = 1;
            int clientFlags = fcntl(client, F_GETFL);
            BOOL valid = APFFocusPeer(client) &&
                clientFlags >= 0 && fcntl(client, F_SETFL, clientFlags | O_NONBLOCK) == 0 &&
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, sizeof(noSignal)) == 0;
            if (valid) {
                @autoreleasepool {
                    NSData *data = [NSJSONSerialization dataWithJSONObject:APFFocusSnapshot() options:0 error:nil];
                    if (data.length > 0 && data.length < 1024) (void)send(client, data.bytes, data.length, 0);
                }
            }
            close(client);
        }
    });
    dispatch_resume(APFFocusListener);
    os_log(APFLog(), "真实前台查询通道已启动");
}
