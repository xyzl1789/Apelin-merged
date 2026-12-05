// SPDX-License-Identifier: MIT
#import "LPControl.h"
#import <CoreFoundation/CoreFoundation.h>
#include "../../Shared/PetControl/PetControl.h"
#include <errno.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <unistd.h>

NSString *LPPetControlDirectory(void) {
    // 系统临时路径，不是 bootstrap 路径。短名字避免 roothide 完整数据路径超出 AF_UNIX 上限。
    // 名字只负责发现；同 UID 或同 socket 名字从来不是授权依据。
    return @"/private/var/tmp/com.xyzl.apelin.pet-hud";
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
        APProcessSnapshot peer;
        BOOL authorized = APProcessPeerRead(fd, &peer) && owner->_authorize(fd);
        uint32_t operation = 0;
        size_t length = 0;
        unsigned char body[AP_PET_MIRROR_MAX_BYTES];
        // 核验必须先于接收或解释报文；原始参数、审计 token 都不从客户端报文取得。
        if (authorized && APPetControlReceiveMessage(fd, &peer, &operation, body, sizeof(body), &length)) {
            BOOL ready = atomic_load(&owner->_ready) && !atomic_load(&owner->_stopRequested);
            if (operation == AP_PET_HEARTBEAT) {
                BOOL renewed = !atomic_load(&owner->_stopRequested) && owner->_authorize(fd) &&
                    [owner->_mirror renewLeaseForPeerSnapshot:&peer];
                APPetControlReply(fd, &peer, operation, renewed);
                close(fd);
                return;
            }
            if (operation == AP_PET_MIRROR) {
                // 长度和内核证据已经核验；只解码展示字段，不执行审批或插件动作。
                NSData *data = [NSData dataWithBytes:body length:length];
                BOOL accepted = owner->_authorize(fd) && !atomic_load(&owner->_stopRequested) &&
                    [owner->_mirror acceptData:data peerSnapshot:&peer];
                APPetControlReply(fd, &peer, operation, accepted);
                close(fd);
                return;
            }
            if (operation == AP_PET_STOP) {
                atomic_store(&owner->_stopRequested, true);
                atomic_store(&owner->_ready, false);
            }
            BOOL replied = APPetControlReply(fd, &peer, operation, ready);
            if (operation == AP_PET_STOP) {
                // 收到停止请求不等于已经退出；监督器还须等待内核退出证据。
                // 即使应答传输失败，已认证的停止请求仍然生效。
                dispatch_async(dispatch_get_main_queue(), ^{ CFRunLoopStop(CFRunLoopGetMain()); });
            }
            (void)replied;
        }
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
