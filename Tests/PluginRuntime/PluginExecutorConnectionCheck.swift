import Darwin
import Dispatch
import Foundation

/// 直接编译生产帧、连接对象和真实内核快照；仅使用本进程 socketpair。
/// 不把这里的本进程身份当作主应用／插件宿主角色认证验收。
@main
struct PluginExecutorConnectionCheck {
    private static var assertions = 0

    private static func require(_ value: @autoclosure () -> Bool, _ message: String) {
        assertions += 1
        precondition(value(), message)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set(_ value: Bool) { lock.lock(); self.value = value; lock.unlock() }
        func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private actor Gate {
        private var opened = false
        private var waiter: CheckedContinuation<Void, Never>?
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiter = $0 }
        }
        func open() {
            opened = true
            let old = waiter
            waiter = nil
            old?.resume()
        }
    }

    private static func pair() -> (Int32, Int32) {
        var pair: [Int32] = [-1, -1]
        require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0, "创建仅属于测试进程的连接对")
        for fd in pair {
            var one: Int32 = 1
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            require(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0, "禁止断联测试触发SIGPIPE")
            require(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0, "测试端接收有时限")
        }
        return (pair[0], pair[1])
    }

    private static func connection(_ fd: Int32) -> PluginExecutorConnection {
        guard let peer = AppProcessKernelSnapshot.peer(on: fd) else { preconditionFailure("无法读取真实测试对端") }
        require(peer.identity.pid == getpid(), "测试只绑定当前进程，不读取真实应用")
        let value = PluginExecutorConnection(fd: fd, peer: peer)
        require(value.prepare(), "生产连接校验内核对端并设置描述符选项")
        require((fcntl(fd, F_GETFD) & FD_CLOEXEC) != 0, "描述符不可被意外子进程继承")
        require(!value.isReady, "握手前不可派发")
        return value
    }

    private static func checkFramingAndWrites() {
        let (fd, peerFD) = pair()
        defer { close(peerFD) }
        let target = connection(fd)
        let ack = Data("握手".utf8)
        require(target.writeFrame(ack, requiringReady: false), "握手走同一份串行帧写入")
        require(PluginRPCFraming.readFrame(fd: peerFD) == ack, "握手帧完整")
        require(target.markReady() && target.isReady, "握手后才就绪")
        require(!PluginRPCFraming.writeFrame(fd: peerFD, payload: Data()), "空帧不能写入")
        require(!PluginRPCFraming.writeFrame(fd: peerFD, payload: Data(count: PluginRPCFraming.maximumPayload + 1)), "过大帧在转换长度前拒绝")
        let group = DispatchGroup()
        let failed = Flag()
        for index in 0 ..< 24 {
            group.enter()
            DispatchQueue.global().async {
                let payload = Data((String(index) + ":" + String(repeating: "中", count: 2048)).utf8)
                if !target.writeFrame(payload) { failed.set(true) }
                group.leave()
            }
        }
        var received = Set<Data>()
        for _ in 0 ..< 24 {
            guard let data = PluginRPCFraming.readFrame(fd: peerFD) else { preconditionFailure("并发写帧丢失或交错") }
            received.insert(data)
        }
        require(group.wait(timeout: .now() + 5) == .success && !failed.get(), "并发写入全部完成")
        require(received.count == 24, "每帧保持完整且不重复")
        for index in 0 ..< 24 {
            require(received.contains(Data((String(index) + ":" + String(repeating: "中", count: 2048)).utf8)), "帧头和正文不能与其他写入交错")
        }
        let queued = Data("异步回应".utf8)
        require(target.enqueueFrame(queued), "主线程只排队，不等待I/O")
        require(PluginRPCFraming.readFrame(fd: peerFD) == queued, "排队回应仍使用生产帧")
        target.invalidate()
        require(!target.isReady && !target.enqueueFrame(queued), "失效连接不可继续排队")
        require(!target.writeFrame(queued), "失效连接不可再次写入")
    }

    private static func checkShutdownAndLifetime() {
        let (fd, peerFD) = pair()
        defer { close(peerFD) }
        let drained = DispatchSemaphore(value: 0)
        let readFailed = Flag()
        weak var released: PluginExecutorConnection?
        do {
            let target = connection(fd)
            released = target
            require(target.markReady(), "阻塞读取测试的连接就绪")
            DispatchQueue.global().async { [target] in
                readFailed.set(target.readFrame() == nil)
                drained.signal()
            }
            target.invalidate()
            require(drained.wait(timeout: .now() + 5) == .success && readFailed.get(), "shutdown唤醒旧读循环")
            require(fcntl(fd, F_GETFD) >= 0, "有引用时只shutdown，不能提前close并被复用")
            let (nextFD, nextPeerFD) = pair()
            defer { close(nextPeerFD) }
            let next = connection(nextFD)
            require(nextFD != fd && next.markReady(), "替换连接拥有不同且独立的描述符")
            require(!target.writeFrame(Data("迟到".utf8)), "旧任务不能发送迟到帧")
            require(next.writeFrame(Data("新连接".utf8)), "旧连接失效不关闭新连接")
            require(PluginRPCFraming.readFrame(fd: nextPeerFD) == Data("新连接".utf8), "新连接只收到自己的帧")
            next.invalidate()
        }
        // 读线程的闭包可能在signal后才释放捕获，等其ARC退出但不操作真实进程。
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while released != nil, ProcessInfo.processInfo.systemUptime < deadline { usleep(1000) }
        require(released == nil, "读循环退场后连接没有循环持有")
        require(fcntl(fd, F_GETFD) < 0 && errno == EBADF, "仅最后引用消失才关闭一次描述符")
    }

    private static func checkJobs() async {
        let (fd, peerFD) = pair()
        defer { close(peerFD) }
        let target = connection(fd)
        require(target.markReady(), "任务测试的连接就绪")
        let first = UUID()
        require(target.addJob(PluginExecutorJob(), id: first), "先登记任务占位")
        require(!target.addJob(PluginExecutorJob(), id: first), "同一任务不能重复登记")
        for _ in 1 ..< 64 { require(target.addJob(PluginExecutorJob(), id: UUID()), "任务在固定上限内登记") }
        require(!target.addJob(PluginExecutorJob(), id: UUID()), "超过64个任务拒绝")
        target.finishJob(first)
        require(target.addJob(PluginExecutorJob(), id: UUID()), "完成的占位释放预算")
        target.invalidate()
        require(!target.addJob(PluginExecutorJob(), id: UUID()), "断联后不登记任务")
        for finishBeforeBind in [false, true] {
            let job = PluginExecutorJob()
            if finishBeforeBind { job.finish() } else { job.cancel() }
            let gate = Gate()
            let cancelled = Flag()
            let task = Task<Void, Never> {
                await gate.wait()
                cancelled.set(Task.isCancelled)
            }
            job.bind(task)
            await gate.open()
            await task.value
            require(cancelled.get(), "先撤销或先完成再绑定，都不能复活任务")
        }
    }

    static func main() async {
        checkFramingAndWrites()
        checkShutdownAndLifetime()
        await checkJobs()
        print("插件生产连接回归：\(assertions) 项断言通过；不代表宿主角色、界面或实际插件验收。")
    }
}
