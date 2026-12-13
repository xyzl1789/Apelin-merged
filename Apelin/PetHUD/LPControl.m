// SPDX-License-Identifier: MIT
#import "LPControl.h"
#import <CoreFoundation/CoreFoundation.h>
#include "../../Shared/PetControl/PetControl.h"
#include <errno.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <unistd.h>
#include <notify.h>
#import "LPSettings.h"

static BOOL ActionPrivacyAllows(void) {
    int lock = -1, blank = -1;
    uint64_t locked = 1, blanked = 1;
    BOOL ok = notify_register_check("com.apple.springboard.lockstate", &lock) == NOTIFY_STATUS_OK &&
        notify_register_check("com.apple.springboard.hasBlankedScreen", &blank) == NOTIFY_STATUS_OK &&
        notify_get_state(lock, &locked) == NOTIFY_STATUS_OK && notify_get_state(blank, &blanked) == NOTIFY_STATUS_OK;
    if (lock >= 0) notify_cancel(lock);
    if (blank >= 0) notify_cancel(blank);
    return ok && !locked && !blanked && LPLoadEnabled() && LPLoadInteractive();
}

NSString *LPPetControlDirectory(void) {
    for (NSString *path in @[NSBundle.mainBundle.bundlePath, NSBundle.mainBundle.executablePath ?: @""]) {
        if (![path hasPrefix:@"/"]) continue;
        NSString *root = @"/";
        for (NSString *part in path.pathComponents) {
            if ([part isEqualToString:@"/"]) continue;
            root = [root stringByAppendingPathComponent:part];
            if (![part hasPrefix:@".jbroot-"] || part.length != 24) continue;
            NSString *digits = [part substringFromIndex:8];
            NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:@"0123456789ABCDEFabcdef"].invertedSet;
            if ([digits rangeOfCharacterFromSet:invalid].location != NSNotFound) continue;
            unsigned long long value = 0;
            if (![[NSScanner scannerWithString:digits] scanHexLongLong:&value]) continue;
            uint8_t check = 0;
            for (int i = 0; i < 8; i++) check ^= (uint8_t)(value >> (8 * i));
            if (check != 0) continue;
            if ([root hasPrefix:@"/private/var/"]) root = [root substringFromIndex:8];
            return [root stringByAppendingPathComponent:@"var/mobile/.apln.501"];
        }
    }
    return @"/var/mobile/.apln.501";
}
int LPPetControlConnect(void) {
    APPetEndpoint endpoint;
    if (!APPetEndpointOpen(&endpoint, LPPetControlDirectory().fileSystemRepresentation, false)) return -1;
    int fd = APPetEndpointConnect(&endpoint);
    int error = errno;
    APPetEndpointClose(&endpoint);
    errno = error;
    return fd;
}

@implementation LPPetControlServer {
    APPetEndpoint _endpoint;
    LPPetAuthorizePeer _authorize;
    NSString *_daemonInstallRoot;
    LPStateMirror *_mirror;
    dispatch_queue_t _queue;
    dispatch_source_t _listener;
    atomic_bool _ready;
    atomic_bool _stopRequested;
    BOOL _started;
}
- (instancetype)initWithAuthorization:(LPPetAuthorizePeer)authorize mirror:(LPStateMirror *)mirror {
    if (!authorize || !mirror) return nil;
    if ((self = [super init])) {
        APPetEndpointInitialize(&_endpoint);
        _authorize = [authorize copy];
        _mirror = mirror;
        _queue = dispatch_queue_create("com.xyzl.apelin.pet-control", DISPATCH_QUEUE_SERIAL);
        atomic_init(&_ready, false);
        atomic_init(&_stopRequested, false);
    }
    return self;
}
- (instancetype)initWithDaemonInstallRoot:(NSString *)installRoot mirror:(LPStateMirror *)mirror {
    if (!installRoot.isAbsolutePath || [installRoot containsString:@"\0"]) return nil;
    if ((self = [self initWithAuthorization:^BOOL(int fd) { (void)fd; return NO; } mirror:mirror])) {
        _daemonInstallRoot = [installRoot copy];
        _authorize = nil; // 后台核验失败不退回同 UID、主应用或自报身份。
    }
    return self;
}
- (BOOL)start {
    if (_started || atomic_load(&_stopRequested) || getuid() != 501 || geteuid() != 501) return NO;
    if (!APPetEndpointOpen(&_endpoint, LPPetControlDirectory().fileSystemRepresentation, true) ||
        !APPetEndpointListen(&_endpoint)) {
        APPetEndpointClose(&_endpoint);
        return NO;
    }
    _listener = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)_endpoint.socketFD, 0, _queue);
    if (!_listener) { APPetEndpointClose(&_endpoint); return NO; }
    // 取消回调是唯一关闭监听 FD/单例锁的位置，防止旧 dispatch source 观察到复用的 FD。
    APPetEndpoint owned = _endpoint;
    dispatch_source_set_cancel_handler(_listener, ^{
        APPetEndpoint closing = owned;
        APPetEndpointClose(&closing);
    });
    _started = YES;
    __weak LPPetControlServer *weakOwner = self;
    dispatch_source_set_event_handler(_listener, ^{
        LPPetControlServer *owner = weakOwner;
        if (!owner || !owner->_started) return;
        // 每次事件只处理一个有界连接，防止持续连接拖住退出。没有无限 accept 循环。
        int fd = APPetEndpointAccept(&owner->_endpoint);
        if (fd < 0) return;
        BOOL daemonMode = owner->_daemonInstallRoot != nil;
        APProcessSnapshot *peer = daemonMode ? NULL : calloc(1, sizeof(*peer));
        APDaemonPeerSnapshot *daemon = daemonMode ? calloc(1, sizeof(*daemon)) : NULL;
        BOOL authorized = daemonMode
            ? daemon && APDaemonPeerRead(fd, owner->_daemonInstallRoot.fileSystemRepresentation, daemon)
            : peer && APProcessPeerRead(fd, peer) && owner->_authorize && owner->_authorize(fd);
        uint32_t operation = 0;
        size_t length = 0;
        unsigned char *body = authorized ? calloc(1, AP_PET_MIRROR_MAX_BYTES) : NULL;
        // 两条身份路径互斥；核验先于读取，后台绝不退回同 UID 或主应用权限。
        BOOL received = body && (daemonMode
            ? APPetDaemonReceiveMessage(fd, daemon, &operation, body, AP_PET_MIRROR_MAX_BYTES, &length)
            : APPetControlReceiveMessage(fd, peer, &operation, body, AP_PET_MIRROR_MAX_BYTES, &length));
        if (received) {
            BOOL ready = atomic_load(&owner->_ready) && !atomic_load(&owner->_stopRequested);
            BOOL current = daemonMode ? APDaemonPeerMatches(fd, daemon) : owner->_authorize(fd);
            BOOL actionReply = NO;
            if (operation == AP_PET_APPROVAL_PULL && daemonMode && current) {
                APPetHUDApprovalResponse response = {0};
                BOOL allowed = ready && ActionPrivacyAllows();
                if (!allowed) [owner->_mirror invalidateQueuedAction];
                BOOL hasResponse = allowed && [owner->_mirror takeApproval:&response daemonSnapshot:daemon];
                APPetDaemonApprovalReply(fd, daemon, hasResponse ? &response : NULL);
                actionReply = YES;
            } else if (operation == AP_PET_ACTION_PULL && daemonMode && current) {
                APPetHUDClick click = {0};
                BOOL allowed = ready && ActionPrivacyAllows();
                if (!allowed) [owner->_mirror invalidateQueuedAction];
                BOOL hasClick = allowed && [owner->_mirror takeAction:&click daemonSnapshot:daemon];
                APPetDaemonActionReply(fd, daemon, hasClick ? &click : NULL);
                actionReply = YES;
            } else if (operation == AP_PET_ACTION_ACK) {
                APPetHUDClick click = {0}; uint32_t outcome = 0;
                BOOL allowed = daemonMode && current && ready && ActionPrivacyAllows();
                if (daemonMode && current && !allowed) [owner->_mirror invalidateQueuedAction];
                // 迟到或不匹配的回执不能清除另一次点击，尤其是刚排队的审批。
                ready = allowed && APPetActionDecodeAck(body, length, &click, &outcome) &&
                    [owner->_mirror acceptActionAck:&click outcome:outcome daemonSnapshot:daemon];
            } else if (operation == AP_PET_HEARTBEAT) {
                ready = current && !atomic_load(&owner->_stopRequested) && (daemonMode
                    ? [owner->_mirror renewLeaseForDaemonSnapshot:daemon]
                    : [owner->_mirror renewLeaseForPeerSnapshot:peer]);
            } else if (operation == AP_PET_MIRROR) {
                NSData *data = [NSData dataWithBytes:body length:length];
                ready = current && !atomic_load(&owner->_stopRequested) && (daemonMode
                    ? [owner->_mirror acceptData:data daemonSnapshot:daemon]
                    : [owner->_mirror acceptData:data peerSnapshot:peer]);
                if (ready && daemonMode) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [NSNotificationCenter.defaultCenter postNotificationName:@"APVerifiedPetMirrorChanged" object:nil];
                    });
                }
            } else if (operation == AP_PET_STOP && current) {
                atomic_store(&owner->_stopRequested, true);
                atomic_store(&owner->_ready, false);
            }
            if (current && !actionReply) {
                if (daemonMode) APPetDaemonReply(fd, daemon, operation, ready);
                else APPetControlReply(fd, peer, operation, ready);
            }
            if (operation == AP_PET_STOP && current) {
                // 应答不是退出证据；停止位优先于迟到的窗口就绪回调。
                dispatch_async(dispatch_get_main_queue(), ^{ CFRunLoopStop(CFRunLoopGetMain()); });
            }
        }
        free(body); free(peer); free(daemon);
        close(fd);
    });
    dispatch_resume(_listener);
    return YES;
}
- (void)setWindowReady:(BOOL)ready {
    if (!ready || atomic_load(&_stopRequested)) { atomic_store(&_ready, false); return; }
    atomic_store(&_ready, true);
    // 覆盖主队列检查和写入之间恰好到达的已认证停止请求。
    if (atomic_load(&_stopRequested)) atomic_store(&_ready, false);
}
- (BOOL)shouldKeepRunning { return !atomic_load(&_stopRequested); }
- (void)finish {
    atomic_store(&_stopRequested, true);
    atomic_store(&_ready, false);
    if (!_started) { APPetEndpointClose(&_endpoint); return; }
    // 本类的控制队列从不同步等待主队列；因此这里不会与窗口退出互锁。
    dispatch_sync(_queue, ^{
        self->_started = NO;
        dispatch_source_cancel(self->_listener);
        self->_listener = nil;
        APPetEndpointInitialize(&self->_endpoint); // 实际 FD 仍由取消回调持有并关闭。
    });
}
- (void)dealloc {
    // 正常路径由 HUD 的 finally 调用 finish；尚未 start 的失败路径只需关闭自己的 FD。
    if (_listener) {
        dispatch_source_cancel(_listener);
        APPetEndpointInitialize(&_endpoint);
    } else {
        APPetEndpointClose(&_endpoint);
    }
}
@end
