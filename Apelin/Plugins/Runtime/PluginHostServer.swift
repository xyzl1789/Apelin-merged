import CAppXPC
import Darwin
import Dispatch
import Foundation
import ApelinCore
import ApelinProtocol

/// 与 Luros 同时运行时，同一 mobile 用户不代表同一应用。
/// 在任何 RPC 之前核验主应用与独立宿主的进程角色和程序路径。
final class PluginHostServer: @unchecked Sendable {
    private let engine: PluginRuntimeEngine
    let nativeBridge = PluginNativeBridge()
    private let uid: UInt32
    private let socketPath: String
    private let lockPath: String
    // 记录本次启动的文件。只有独立宿主使用它，主应用和桌宠不参与交接。
    private var imageFD: Int32 = -1
    private var lockFD: Int32 = -1
    private var listenFD: Int32 = -1
    private let acceptQueue = DispatchQueue(label: "com.fluoxetine.luros.plugin-host.accept")
    private let clientQueue = DispatchQueue(label: "com.fluoxetine.luros.plugin-host.clients", attributes: .concurrent)
    private let stateQueue = DispatchQueue(label: "com.xyzl.apelin.plugin-host.state")
    private var changedToken: Int32 = 0

    init(engine: PluginRuntimeEngine = .shared) {
        self.engine = engine
        self.uid = geteuid()
        self.socketPath = PluginPaths.socketPath(uid: uid)
        self.lockPath = PluginPaths.lockPath(uid: uid)
    }

    func runForever() {
        signal(SIGPIPE, SIG_IGN)

        guard acquireSingleInstanceLock() else {
            NSLog("插件宿主：已有实例占用 %@", lockPath)
            return
        }
        guard bindSocket() else {
            NSLog("插件宿主：无法绑定 %@", socketPath)
            return
        }

        if let path = Bundle.main.executablePath {
            imageFD = open(path, O_EVTONLY | O_CLOEXEC)
        }
        defer { if imageFD >= 0 { close(imageFD) } }
        engine.isStandaloneHost = true
        engine.nativeBridge = nativeBridge
        nativeBridge.onEvent = { [weak engine] pluginID, subID, payload, source in
            engine?.notifyNativeEvent(pluginID: pluginID, subID: subID, payload: payload, source: source)
        }
        nativeBridge.onAttach = { [weak self] connection, peer in
            guard let self else { return }
            Task.detached { [engine = self.engine] in await engine.flushPendingAgentTriggers() }
            self.stateQueue.asyncAfter(deadline: .now() + 0.35) { [weak self, weak connection] in
                guard let self, let connection, connection.isReady else { return }
                self.engine.recoverNativePlugins(for: peer.identity, on: connection)
            }
        }
        engine.startIfNeeded()
        registerStateObserver()
        startAcceptLoop()

        NSLog("插件宿主：正在监听 %@（进程 %d）", socketPath, getpid())
        CFRunLoopRun()
        engine.shutdown()
    }

    private func acquireSingleInstanceLock() -> Bool {
        guard ApelinControlDirectory.ensureDirectory(uid: uid) else { return false }
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return false }
        var info = stat()
        if fstat(fd, &info) != 0 || info.st_uid != uid || info.st_mode & S_IFMT != S_IFREG
            || info.st_nlink != 1 || flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        lockFD = fd
        return true
    }

    private func bindSocket() -> Bool {
        var named = stat()
        if lstat(socketPath, &named) == 0 {
            guard named.st_uid == uid, named.st_mode & S_IFMT == S_IFSOCK,
                  unlink(socketPath) == 0 else { return false }
        } else if errno != ENOENT { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(socketPath.utf8)
        guard utf8.count < maxLen else {
            close(fd)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0 ..< utf8.count {
                raw[i] = utf8[i]
            }
            raw[utf8.count] = 0
        }

        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, len)
            }
        }
        guard bound == 0 else {
            close(fd)
            return false
        }
        chmod(socketPath, 0o600)
        guard listen(fd, 32) == 0 else {
            close(fd)
            return false
        }
        listenFD = fd
        return true
    }

    private func registerStateObserver() {
        var token: Int32 = 0
        if notify_register_dispatch(PluginPaths.changedNotification, &token, stateQueue, { [weak self] _ in
            self?.engine.syncWithDisk()
        }) == NOTIFY_STATUS_OK {
            changedToken = token
        }
    }

    private func startAcceptLoop() {
        acceptQueue.async { [self] in
            while listenFD >= 0 {
                let clientFD = accept(listenFD, nil, nil)
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    usleep(50_000)
                    continue
                }
                var one: Int32 = 1
                _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

                // dpkg 完成替换后，旧镜像的最后一个硬链接才会消失。
                // 下一次连接让本进程的主循环正常返回，释放独占锁供新版本使用。
                var image = stat()
                if imageFD >= 0, fstat(imageFD, &image) == 0, image.st_nlink == 0 {
                    close(clientFD)
                    NSLog("插件宿主：应用已更新，正在交还宿主锁。")
                    // 首个连接可能先于主循环到达，让主线程进入循环后再停止。
                    DispatchQueue.main.async { CFRunLoopStop(CFRunLoopGetMain()) }
                    return
                }
                var peerUID: uid_t = 0
                var peerGID: gid_t = 0
                guard getpeereid(clientFD, &peerUID, &peerGID) == 0,
                      peerUID == uid || peerUID == 0
                else {
                    close(clientFD)
                    continue
                }

                if peerUID == 0 {
                    // 后台只用独立的桌宠协议，绝不落入应用 RPC 或反向执行器注册。
                    clientQueue.async { [engine] in PetPluginServer.handle(fd: clientFD, engine: engine) }
                } else {
                    clientQueue.async { [self] in handleConnection(fd: clientFD) }
                }
            }
        }
    }

    private func handleConnection(fd: Int32) {
        // 所有请求都来自同一安装的主应用，包含探活、列表和配置同步。
        let applicationPeer = PluginAgentHostPeer.application(on: fd)
        guard applicationPeer != nil,
              let reqData = Self.readFrame(fd: fd),
              applicationPeer?.stillOwnsPeer(on: fd) == true,
              let req = try? JSONDecoder().decode(PluginRPCRequest.self, from: reqData),
              applicationPeer?.stillOwnsPeer(on: fd) == true else {
            close(fd)
            return
        }
        if req.method == PluginNativeRPC.registerAppExecutor {
            guard let peer = applicationPeer,
                  let ack = try? JSONEncoder().encode(PluginRPCResponse(id: req.id, result: .object(["ok": .bool(true)])))
            else { close(fd); return }
            // 从此处起 fd 只由连接对象释放；ACK 与后续写入使用同一个串行通道。
            nativeBridge.attach(fd: fd, peer: peer, acknowledgement: ack)
            return
        }
        defer { close(fd) }

        let sem = DispatchSemaphore(value: 0)
        var response = PluginRPCResponse(id: req.id, error: "Internal error")
        Task { [engine] in
            response = await Self.dispatch(request: req, engine: engine, stateQueue: self.stateQueue)
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 65.0) == .success else { return }

        // 让客户端在仍连接时复核内核对端，避免本端提前关闭使有效回复失去凭据。
        guard applicationPeer?.stillOwnsPeer(on: fd) == true,
              let outData = try? JSONEncoder().encode(response),
              Self.writeFrame(fd: fd, payload: outData) else { return }
        var end = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        _ = poll(&end, 1, 1000)
    }

    private static func dispatch(request: PluginRPCRequest, engine: PluginRuntimeEngine, stateQueue: DispatchQueue) async -> PluginRPCResponse {
        let params = request.params?.objectValue ?? [:]
        do {
            switch request.method {
            case "syncState":
                return try stateQueue.sync {
                    engine.syncWithDisk()
                    return try encodeResult(request.id, engine.listSummaries())
                }
            case "ping":
                return PluginRPCResponse(id: request.id, result: .object([
                    "ok": .bool(true),
                    "pid": .number(Double(getpid())),
                ]))
            case PluginAgentHostRPC.catalog:
                return try encodeResult(request.id, PluginAgentHostAdapter.catalog(engine: engine))
            case PluginAgentHostRPC.dispatch:
                guard let params = request.params else { throw AgentPluginWire.invalid }
                let invocation = try JSONDecoder().decode(PluginAgentHostDispatchRequest.self, from: JSONCoding.encode(params))
                let outcome = try await PluginAgentHostAdapter.dispatch(invocation, engine: engine)
                return try encodeResult(request.id, outcome)
            case PluginAgentHostRPC.cancel:
                guard let rawID = params["invocationID"]?.stringValue, let invocationID = UUID(uuidString: rawID) else { throw AgentPluginWire.invalid }
                try engine.agentHostCallLedger.cancel(invocationID)
                return PluginRPCResponse(id: request.id, result: .object(["ok": .bool(true)]))
            case "listPlugins":
                return try encodeResult(request.id, engine.listSummaries())
            case "listTools":
                return try encodeResult(request.id, engine.listTools())
            case "listPetActions":
                return try encodeResult(request.id, engine.listPetActions())
            case "reloadAll":
                stateQueue.sync { engine.reloadAll() }
                return try encodeResult(request.id, engine.listSummaries())
            case "reloadPlugin":
                guard let pluginID = params["pluginID"]?.stringValue else {
                    return PluginRPCResponse(id: request.id, error: "Missing pluginID")
                }
                let summary = try stateQueue.sync { try engine.reload(pluginID: pluginID) }
                return try encodeResult(request.id, summary)
            case "setEnabled":
                guard let pluginID = params["pluginID"]?.stringValue,
                      let enabled = params["enabled"]?.boolValue
                else {
                    return PluginRPCResponse(id: request.id, error: "Missing pluginID or enabled")
                }
                let summary = try stateQueue.sync { try engine.setEnabled(enabled, pluginID: pluginID) }
                return try encodeResult(request.id, summary)
            case "updateConfig":
                guard let pluginID = params["pluginID"]?.stringValue,
                      let config = params["config"]?.objectValue
                else {
                    return PluginRPCResponse(id: request.id, error: "Missing pluginID or config")
                }
                try stateQueue.sync { try engine.updateConfig(config, pluginID: pluginID) }
                return PluginRPCResponse(id: request.id, result: .object(["ok": .bool(true)]))
            case "callTool":
                guard let name = params["name"]?.stringValue else {
                    return PluginRPCResponse(id: request.id, error: "Missing tool name")
                }
                let args = params["arguments"] ?? .object([:])
                let meta = params["meta"] ?? .object([:])
                let outcome = try await engine.callTool(name: name, arguments: args, meta: meta)
                return try encodeResult(request.id, outcome)
            case "runHook":
                guard let eventRaw = params["event"]?.stringValue,
                      let event = PluginHookEvent(rawValue: eventRaw)
                else {
                    return PluginRPCResponse(id: request.id, error: "Invalid hook event")
                }
                let payload = params["payload"] ?? .object([:])
                let outcome = await engine.runHook(event: event, payload: payload)
                return try encodeResult(request.id, outcome)
            case "uiInvoke":
                guard let pluginID = params["pluginID"]?.stringValue,
                      let method = params["method"]?.stringValue
                else {
                    return PluginRPCResponse(id: request.id, error: "Missing pluginID or method")
                }
                let payload = params["payload"] ?? .null
                let result = try await engine.invokeUIMessage(pluginID: pluginID, method: method, payload: payload)
                return PluginRPCResponse(id: request.id, result: result)
            case "runPetAction":
                guard let pluginID = params["pluginID"]?.stringValue,
                      let actionID = params["actionID"]?.stringValue
                else {
                    return PluginRPCResponse(id: request.id, error: "Missing pluginID or actionID")
                }
                let text = try await engine.invokePetAction(pluginID: pluginID, actionID: actionID)
                let textVal: JSONValue = text.map { .string($0) } ?? .null
                return PluginRPCResponse(id: request.id, result: .object(["text": textVal]))
            case "getUISlots":
                return try encodeResult(request.id, engine.uiSlotsSnapshot())
            case "invokeUISlot":
                let pluginID = params["pluginID"]?.stringValue ?? ""
                guard let surface = params["surface"]?.stringValue,
                      let targetID = params["targetID"]?.stringValue
                else {
                    return PluginRPCResponse(id: request.id, error: "Missing surface or targetID")
                }
                let payload = params["payload"] ?? .object([:])
                let response = try await engine.invokeUISlot(
                    pluginID: pluginID,
                    surface: surface,
                    targetID: targetID,
                    payload: payload
                )
                return try encodeResult(request.id, response)
            case "getLogs":
                let pluginID = params["pluginID"]?.stringValue
                let limit = Int(params["limit"]?.doubleValue ?? 100)
                return try encodeResult(request.id, engine.recentLogs(pluginID: pluginID, limit: limit))
            default:
                return PluginRPCResponse(id: request.id, error: "Unknown method: \(request.method)")
            }
        } catch {
            return PluginRPCResponse(id: request.id, error: error.readableMessage)
        }
    }

    private static func encodeResult<T: Encodable>(_ id: String, _ value: T) throws -> PluginRPCResponse {
        let data = try JSONEncoder().encode(value)
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        return PluginRPCResponse(id: id, result: json)
    }

    static func readFrame(fd: Int32) -> Data? {
        PluginRPCFraming.readFrame(fd: fd)
    }

    @discardableResult
    static func writeFrame(fd: Int32, payload: Data) -> Bool {
        PluginRPCFraming.writeFrame(fd: fd, payload: payload)
    }
}
