import ApelinCore
import ApelinProtocol
import Darwin
import Dispatch
import Foundation

/// 直接链接生产反向桥、帧与内核快照，仅连接测试进程自己的 socketpair。
/// 不加载实际插件，不构造主应用／宿主角色，不冒充生产身份或 UI 验收。
@main
struct PluginReverseBridgeCheck {
    private static var assertions = 0

    private static func require(_ value: @autoclosure () -> Bool, _ message: String) {
        assertions += 1
        precondition(value(), message)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        func set(_ value: Bool) { lock.lock(); stored = value; lock.unlock() }
        func get() -> Bool { lock.lock(); defer { lock.unlock() }; return stored }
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

    private static func pair() -> (Int32, Int32, AppProcessKernelSnapshot) {
        var fds: [Int32] = [-1, -1]
        require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0, "仅创建当前进程的测试连接")
        for fd in fds {
            var one: Int32 = 1
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            require(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0, "断联不能触发SIGPIPE")
            require(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0, "测试读端必须有时限")
            require(setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0, "测试写端必须有时限")
        }
        guard let peer = AppProcessKernelSnapshot.peer(on: fds[0]) else { preconditionFailure("真实测试内核对端不可读") }
        require(peer.identity.pid == getpid(), "测试不得绑定其他实际进程")
        return (fds[0], fds[1], peer)
    }

    private static func attach(_ bridge: PluginNativeBridge) -> Int32 {
        let (fd, peerFD, identity) = pair()
        let ack = try! JSONEncoder().encode(PluginRPCResponse(id: "测试握手", result: .object(["ok": .bool(true)])))
        require(bridge.attach(fd: fd, peer: identity, acknowledgement: ack), "生产桥接管描述符并发送握手")
        require(PluginRPCFraming.readFrame(fd: peerFD) == ack, "握手字节通过生产帧完整接收")
        require(bridge.isAttached, "ACK成功后才对外就绪")
        return peerFD
    }

    private static func request(_ fd: Int32) -> PluginRPCRequest {
        guard let data = PluginRPCFraming.readFrame(fd: fd),
              let request = try? JSONDecoder().decode(PluginRPCRequest.self, from: data)
        else { preconditionFailure("测试请求丢失、交错或无法解码") }
        return request
    }

    private static func respond(_ fd: Int32, request: PluginRPCRequest, text: String) {
        let reply = try! JSONEncoder().encode(PluginRPCResponse(id: request.id, result: .string(text)))
        require(PluginRPCFraming.writeFrame(fd: fd, payload: reply), "测试对端使用生产RPC应答")
    }

    private static func call(_ bridge: PluginNativeBridge, method: String, timeout: TimeInterval = 2) -> Task<JSONValue, Error> {
        Task.detached { try await bridge.call(method: method, params: .object([:]), timeout: timeout) }
    }

    private static func fails(_ task: Task<JSONValue, Error>, _ message: String) async {
        switch await task.result {
        case .failure: require(true, message)
        case .success: preconditionFailure(message)
        }
    }

    private static func checkReplacementAndOldReader() async {
        let bridge = PluginNativeBridge()
        defer { bridge.detach() }
        let oldFD = attach(bridge)
        defer { close(oldFD) }
        let oldCall = call(bridge, method: "旧连接")
        let previous = request(oldFD)
        let currentFD = attach(bridge)
        defer { close(currentFD) }
        await fails(oldCall, "替换连接不能把旧未决调用转投新连接")
        let late = try! JSONEncoder().encode(PluginRPCResponse(id: previous.id, result: .string("迟到结果")))
        require(!PluginRPCFraming.writeFrame(fd: oldFD, payload: late), "旧对端迟到结果已被shutdown拒绝")
        let currentCall = call(bridge, method: "新连接")
        let currentRequest = request(currentFD)
        require(currentRequest.method == "新连接", "新对端不收到旧连接的请求")
        respond(currentFD, request: currentRequest, text: "仅当前结果")
        let value = try! await currentCall.value
        require(value.stringValue == "仅当前结果" && bridge.isAttached, "旧读循环退场不能拆掉新连接")
    }

    private static func checkCancellationAndTimeout() async {
        let bridge = PluginNativeBridge()
        defer { bridge.detach() }
        let peerFD = attach(bridge)
        defer { close(peerFD) }
        let first = call(bridge, method: "取消目标")
        let second = call(bridge, method: "同通道其他请求")
        let methods = Set([request(peerFD).method, request(peerFD).method])
        require(methods == ["取消目标", "同通道其他请求"], "两个请求分别登记在原通道")
        first.cancel()
        await fails(first, "取消的调用必须失败")
        await fails(second, "取消后原通道其余未知结果也必须撤回")
        require(!bridge.isAttached, "取消不能让原执行器继续接收副作用请求")
        let currentFD = attach(bridge)
        defer { close(currentFD) }
        let timed = call(bridge, method: "有界超时", timeout: 0.05)
        require(request(currentFD).method == "有界超时", "超时测试先实际送出请求")
        await fails(timed, "未答复的原调用到期失败")
        require(!bridge.isAttached, "超时撤回原通道而不是把请求重投")
    }

    private static func checkCancelledBeforeRegistration() async {
        let bridge = PluginNativeBridge()
        defer { bridge.detach() }
        let peerFD = attach(bridge)
        defer { close(peerFD) }
        let gate = Gate()
        let task = Task.detached {
            await gate.wait()
            return try await bridge.call(method: "不应送出", params: .null, timeout: 1)
        }
        task.cancel()
        await gate.open()
        await fails(task, "已取消的任务在登记前失败")
        require(bridge.isAttached, "尚未登记的取消不能拆掉无关通道")
        var byte: UInt8 = 0
        let count = recv(peerFD, &byte, 1, MSG_DONTWAIT)
        require(count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK), "已取消的任务不得写出任何帧头")
    }

    private static func checkConcurrentResponses() async {
        let bridge = PluginNativeBridge()
        defer { bridge.detach() }
        let peerFD = attach(bridge)
        defer { close(peerFD) }
        let tasks = (0 ..< 16).map { call(bridge, method: "并发\($0)") }
        var requests: [PluginRPCRequest] = []
        for _ in tasks { requests.append(request(peerFD)) }
        require(Set(requests.map(\.id)).count == 16, "每个并发请求有独立应答标识")
        require(Set(requests.map(\.method)).count == 16, "并发帧未交错丢失")
        for item in requests.reversed() { respond(peerFD, request: item, text: item.method) }
        for (index, task) in tasks.enumerated() {
            let result = try! await task.value
            require(result.stringValue == "并发\(index)", "乱序回应按真实请求ID回到各自等待者")
        }
    }

    private static func checkLateHandshake(stopped: Bool) async {
        let bridge = PluginNativeBridge()
        defer { bridge.detach() }
        let (fd, peerFD, identity) = pair()
        defer { close(peerFD) }
        // 实际填满旧连接发送缓冲，在不添加生产测试钩子的情况下暂停ACK写入。
        var smallBuffer: Int32 = 1024
        require(setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &smallBuffer, socklen_t(MemoryLayout<Int32>.size)) == 0, "测试限制旧ACK发送缓冲")
        let ack = Data(repeating: 0x41, count: 1024 * 1024)
        let finished = DispatchSemaphore(value: 0)
        let accepted = Flag()
        DispatchQueue.global().async {
            accepted.set(bridge.attach(fd: fd, peer: identity, acknowledgement: ack))
            finished.signal()
        }
        var firstByte: UInt8 = 0
        require(recv(peerFD, &firstByte, 1, MSG_PEEK) == 1, "旧ACK已经开始写入而尚未完成")
        require(!bridge.isAttached, "ACK未完整送出前不得就绪")
        var newFD: Int32?
        if stopped { bridge.detach() }
        else { newFD = attach(bridge) }
        defer { if let newFD { close(newFD) } }
        require(PluginRPCFraming.readFrame(fd: peerFD) == ack, "旧ACK解除阻塞后完整退场")
        require(finished.wait(timeout: .now() + 5) == .success && !accepted.get(), "旧握手票据失效，不可覆盖停止或较新连接")
        if let newFD {
            let next = call(bridge, method: "新票据")
            let item = request(newFD)
            require(item.method == "新票据", "被替换握手不能接走后续请求")
            respond(newFD, request: item, text: "新轮次仍在")
            let result = try! await next.value
            require(result.stringValue == "新轮次仍在", "旧握手清理不影响新连接")
        } else {
            require(!bridge.isAttached, "停止后的迟到ACK不能复活连接")
        }
    }

    static func main() async {
        await checkReplacementAndOldReader()
        await checkCancellationAndTimeout()
        await checkCancelledBeforeRegistration()
        await checkConcurrentResponses()
        await checkLateHandshake(stopped: false)
        await checkLateHandshake(stopped: true)
        print("插件生产反向桥回归：\(assertions) 项断言通过；不代表角色认证、真实插件或UI验收。")
    }
}
