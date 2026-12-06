import ApelinCore
import ApelinProtocol
import CAppProcessIdentity
import CApelinPetControl
import Darwin
import Foundation

/// 唯一桌宠监督器属于 apelind-session；不持有主应用后台断言、不执行会话操作。
/// 串行状态机保留旧进程到确实退出；所有阻塞 I/O 只在专用串行队列执行。
actor PetHUDSessionSupervisor {
    private struct Configuration: Codable, Equatable, Sendable {
        var version = 1
        var enabled = false
        var interactive = true
        var lifecycle = 0
    }
    private struct Launch: Sendable { let ticket: UUID; let pid: Int32; let began: TimeInterval; let revision: UUID }
    private struct Reaped: Sendable { let pid: Int32; let status: Int32 }
    private enum Probe: Sendable {
        case absent
        case found(AppProcessKernelSnapshot, ready: Bool)
        case unavailable
    }
    private let registry: TaskRegistry
    private let file: URL
    private let executable: String
    private let daemon: String
    private let home: String
    private let io = DispatchQueue(label: "com.xyzl.apelin.pet-session")
    private var configuration = Configuration()
    private var canSave = true
    private var model = PetHUDLifecycle()
    private var application: AppProcessKernelSnapshot?
    private var applicationAlive = false
    private var intentOrder = PetHUDIntentOrder()
    private var intentRevision = UUID()
    private var manualActivation = false
    private var held: AppProcessKernelSnapshot?
    private var launch: Launch?
    private var children: Set<Int32> = []
    private var retry = PetHUDRetryBudget()
    private var reconciling = false
    private var reconcileAgain = false
    private var stopping = false
    private var windowReady = false
    private var summary = "桌宠已关闭"
    private let epoch = UUID().uuidString
    private var sequence: UInt64 = 0
    private var lastDocument: PetHUDMirrorDocument?
    private var lastPeer: AppProcessKernelSnapshot?

    init(installRoot: String, ownPath: String, home: String, state: URL, registry: TaskRegistry) {
        let prefix = installRoot == "/" ? "" : installRoot
        executable = prefix + "/Applications/Apelin.app/Apelin"
        daemon = ownPath
        self.home = home
        self.registry = registry
        file = state.appendingPathComponent("pet-hud.json")
        var metadata = stat()
        if lstat(file.path, &metadata) == 0 {
            if metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == 0,
               metadata.st_mode & (S_IWGRP | S_IWOTH) == 0, metadata.st_size > 0, metadata.st_size <= 4096,
               let data = try? Data(contentsOf: file), let saved = try? JSONCoding.decode(Configuration.self, from: data),
               saved.version == 1, PetHUDLifecycleMode(rawValue: saved.lifecycle) != nil {
                configuration = saved
            } else {
                // 原记录不静默替换为空；保留失败时禁止后续覆盖。
                canSave = UnreadableFile.setAside(file) != nil
            }
        } else if errno != ENOENT {
            canSave = false
        }
    }

    func status() -> PetHUDStatus {
        PetHUDStatus(epoch: epoch, summary: summary, manualActivation: manualActivation, windowReady: windowReady)
    }

    func configure(_ request: PetHUDConfigureRequest, source: ChannelApplicationPeer) async throws -> PetHUDStatus {
        guard !stopping, request.expectedEpoch == epoch, request.intentSequence > 0,
              request.applicationPID == source.pid, let mode = PetHUDLifecycleMode(rawValue: request.lifecycle)
        else { throw ApelinError(.denied, "桌宠设置不属于本轮宿主或请求序号无效，请重新读取后再试。") }
        let previous = application, path = executable
        let verified = await perform { () -> (AppProcessKernelSnapshot?, Bool) in
            guard let app = AppProcessKernelSnapshot.read(pid: source.pid),
                  app.identity.startedAtSeconds == source.startedAtSeconds,
                  app.identity.startedAtMicroseconds == source.startedAtMicroseconds,
                  app.isMobile, app.identity.role == .application, app.isTrustedApplicationExecutable(path)
            else { return (nil, false) }
            return (app, previous?.hasExited ?? true)
        }
        guard !stopping, let app = verified.0 else {
            throw ApelinError(.denied, "未取得本次主应用的完整内核身份，桌宠设置未交给后台。")
        }
        var ordered = intentOrder
        guard ordered.accept(sequence: request.intentSequence, source: app.identity,
                             replacing: previous?.identity, previousHasExited: verified.1) else {
            throw ApelinError(.denied, "桌宠设置已经被较新的选择取代，或旧主应用尚未确认退出。")
        }
        let value = Configuration(enabled: request.enabled, interactive: request.interactive, lifecycle: mode.rawValue)
        if value != configuration {
            guard canSave else { throw ApelinError(.unavailable, "原桌宠配置尚未安全保留，未覆盖该记录。") }
            try JSONCoding.encode(value).write(to: file, options: .atomic)
            configuration = value
            manualActivation = false
        }
        if application?.isSameProcess(as: app) != true { manualActivation = false }
        application = app
        applicationAlive = true
        intentOrder = ordered
        intentRevision = UUID()
        windowReady = false
        if !value.enabled || mode != .manualOnly { manualActivation = false }
        else if let requested = request.manualActivation { manualActivation = requested }
        await reconcile()
        return status()
    }

    /// 独立模式维持的只是桌宠宿主；任务模式在零任务且原实例确实退出后可正常 idle-exit。
    func holdsHost() -> Bool {
        if stopping { return held != nil || launch != nil }
        return held != nil || launch != nil || model.desired != nil
            || (configuration.enabled && configuration.lifecycle == PetHUDLifecycleMode.independent.rawValue)
    }

    private func perform<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in io.async { continuation.resume(returning: work()) } }
    }

    func reconcile() async {
        guard !stopping else { return }
        guard !reconciling else { reconcileAgain = true; return }
        reconciling = true
        defer { reconciling = false }
        // 有界补跑，持续设置事件也不能把单次对账变为无限循环；余下交给两秒定时器。
        for _ in 0 ..< 3 {
            reconcileAgain = false
            await reconcileOnce()
            if !reconcileAgain || stopping { break }
        }
    }

    private func isCurrent(_ revision: UUID) -> Bool {
        guard !stopping else { return false }
        guard revision == intentRevision else { reconcileAgain = true; return false }
        return true
    }

    private func reconcileOnce() async {
        let revision = intentRevision
        let owned = Array(children)
        let exited = await perform {
            owned.compactMap { pid -> Reaped? in
                var status: Int32 = 0
                return waitpid(pid, &status, WNOHANG) == pid ? Reaped(pid: pid, status: status) : nil
            }
        }
        for exit in exited {
            let pid = exit.pid
            children.remove(pid)
            if let launch, launch.pid == pid {
                _ = model.didFail(ticket: launch.ticket, message: "桌宠启动未完成即退出")
                self.launch = nil
                if launch.revision == intentRevision, PetHUDChildExit.preferencesDisabled(waitStatus: exit.status) {
                    // HUD 已重读到实际总开关关闭：本次启动失败不能让 root 宿主永远保留 enabled。
                    var disabled = configuration
                    disabled.enabled = false
                    configuration = disabled
                    manualActivation = false
                    if canSave {
                        do { try JSONCoding.encode(disabled).write(to: file, options: .atomic) }
                        catch { summary = "桌宠总开关已关闭，后台记录未确认写入" }
                    }
                }
            }
            if let held, held.identity.pid == pid { recordExit(held.identity) }
        }
        if let held, await perform({ held.hasExited }) { recordExit(held.identity) }
        if let application, await perform({ application.hasExited }),
           self.application?.isSameProcess(as: application) == true {
            applicationAlive = false
            manualActivation = false
        }
        guard isCurrent(revision) else { return }
        guard sequence < 9_007_199_254_740_991 else { summary = "桌宠状态序号已用尽，未降低重放保护"; return }
        sequence += 1
        let document = await registry.petHUDMirror(epoch: epoch, sequence: sequence)
        guard isCurrent(revision) else { return }
        let path = executable
        let probe = await perform { Self.probe(executable: path) }
        guard isCurrent(revision) else { return }
        if configuration.enabled, case let .found(peer, _) = probe {
            let unchanged = lastPeer?.isSameProcess(as: peer) == true && lastDocument.map {
                $0.epoch == document.epoch && $0.connected == document.connected &&
                    $0.activeWorkCount == document.activeWorkCount && $0.sessions == document.sessions
            } == true
            let sent = await perform {
                Self.send(document, heartbeat: unchanged, expected: peer, executable: path)
            }
            guard isCurrent(revision) else { return }
            if sent { lastPeer = peer; lastDocument = document }
            else { lastPeer = nil; lastDocument = nil }
        } else { lastPeer = nil; lastDocument = nil }
        guard isCurrent(revision) else { return }
        let mode = PetHUDLifecycleMode(rawValue: configuration.lifecycle) ?? .independent
        if !configuration.enabled || mode != .manualOnly { manualActivation = false }
        let target = PetHUDIntent(enabled: configuration.enabled, interactive: configuration.interactive, lifecycle: mode)
            .target(activeWorkCount: document.activeWorkCount, mainApp: applicationAlive ? application?.identity : nil,
                    manualActivation: manualActivation)
        if model.pending == nil, model.running == nil, launch == nil {
            switch probe {
            case let .found(peer, ready):
                if let held, !held.isSameProcess(as: peer) {
                    summary = "仍等待原实例退出证据，未替换为另一个桌宠身份"
                    return
                }
                held = peer
                if ready { _ = model.recover(peer.identity) }
                else {
                    summary = "正在等待已有桌宠就绪"
                    if target == nil { _ = await requestStop(peer) }
                    return
                }
            case .unavailable:
                windowReady = false; summary = "桌宠通道未通过后台身份校验或暂时无响应"; return
            case .absent:
                if held != nil { summary = "正在等待原桌宠退出，尚未取得退出证据"; return }
            }
        }
        _ = model.request(target)
        windowReady = false
        switch model.pending {
        case let .start(ticket, target):
            if let launch {
                if case let .found(peer, ready) = probe, peer.identity.pid == launch.pid,
                   peer.identity.role == .petHUD(interactive: target.interactive, instance: ticket) {
                    held = peer
                    if ready {
                        _ = model.didStart(ticket: ticket, process: peer.identity)
                        self.launch = nil
                        windowReady = model.pending == nil
                        summary = windowReady ? "桌宠窗口已就绪" : "正在应用最新桌宠设置"
                        return
                    }
                    if model.desired == nil || ProcessInfo.processInfo.systemUptime - launch.began >= 10 { _ = await requestStop(peer) }
                }
                summary = "正在等待本次桌宠就绪或确认退出"; return
            }
            guard model.desired == target else {
                _ = model.didFail(ticket: ticket, message: "桌宠启动已取消或切换")
                summary = "正在应用最新桌宠设置"; return
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard retry.take(at: now) else { summary = "桌宠启动已暂停重试，等待冷却"; return }
            // await 前冻结本次期望；返回后仍由状态机处理后来关闭/切换，不恢复旧开关。
            let ownPath = daemon, mobileHome = home
            let pid = await perform {
                Self.start(executable: path, daemon: ownPath, home: mobileHome, interactive: target.interactive, ticket: ticket)
            }
            if pid > 1 {
                children.insert(pid); launch = Launch(ticket: ticket, pid: pid, began: now, revision: revision)
                summary = "后台已创建桌宠，正在核验窗口就绪"
            } else {
                _ = model.didFail(ticket: ticket, message: "后台无法创建可信的 mobile 桌宠")
                summary = "桌宠子进程启动失败"
            }
            // 迟到的创建结果必须保留以精确回收，但不能沿用旧设置；补跑处理最新期望。
            _ = isCurrent(revision)
        case let .stop(ticket, process):
            guard let held, held.identity == process else { summary = "缺少原桌宠内核身份，停止尚未确认"; return }
            if await perform({ held.hasExited }) {
                _ = model.didStop(ticket: ticket, process: process); self.held = nil
            } else {
                let answered = await requestStop(held)
                summary = answered ? "已请求原桌宠退出，等待内核确认" : "停止应答未确认，仍保留原实例身份"
            }
        case nil:
            if model.running == nil { summary = model.failure ?? "桌宠已关闭" }
            else if case let .found(peer, ready) = probe, peer.identity == model.running, ready {
                windowReady = true; summary = "桌宠窗口已就绪"
            } else { summary = "仍持有原桌宠身份，窗口状态尚未确认" }
        }
    }

    private func recordExit(_ process: AppProcessIdentity) {
        if case let .stop(ticket, expected) = model.pending, expected == process { _ = model.didStop(ticket: ticket, process: process) }
        else { _ = model.didExit(process) }
        if held?.identity == process { held = nil }
        windowReady = false; lastPeer = nil; lastDocument = nil
    }
    private func requestStop(_ peer: AppProcessKernelSnapshot) async -> Bool {
        let path = executable
        return await perform { Self.exchange(operation: UInt32(AP_PET_STOP), expected: peer, executable: path) }
    }

    func shutdown() async {
        stopping = true; manualActivation = false
        lastPeer = nil; lastDocument = nil
        // 串行 I/O 屏障也等正在执行的 spawn 结束；此后只探测/停止，不发送镜像或心跳。
        let path = executable
        let probe = await perform { Self.probe(executable: path) }
        if case let .found(peer, _) = probe { _ = await requestStop(peer) }
        else if let held { _ = await requestStop(held) }
    }

    private nonisolated static func connect() -> Int32 {
        var endpoint = APPetEndpoint()
        guard APPetEndpointOpenMobile(&endpoint, "/private/var/tmp/com.xyzl.apelin.pet-hud") else { return -1 }
        let fd = APPetEndpointConnect(&endpoint), error = errno
        APPetEndpointClose(&endpoint); errno = error
        return fd
    }
    private nonisolated static func hud(on fd: Int32, executable: String) -> AppProcessKernelSnapshot? {
        guard let peer = AppProcessKernelSnapshot.peer(on: fd), peer.isMobile,
              case .petHUD = peer.identity.role, peer.isTrustedApplicationExecutable(executable), peer.stillOwnsPeer(on: fd)
        else { return nil }
        return peer
    }
    private nonisolated static func probe(executable: String) -> Probe {
        let fd = connect()
        guard fd >= 0 else { return errno == ENOENT || errno == ECONNREFUSED ? .absent : .unavailable }
        defer { close(fd) }
        guard let peer = hud(on: fd, executable: executable) else { return .unavailable }
        var ready = false
        return peer.withNativeSnapshot { APPetControlRequest(fd, $0, UInt32(AP_PET_QUERY), &ready) }
            ? .found(peer, ready: ready) : .unavailable
    }
    private nonisolated static func exchange(operation: UInt32, expected: AppProcessKernelSnapshot, executable: String) -> Bool {
        let fd = connect(); guard fd >= 0 else { return false }; defer { close(fd) }
        guard let peer = hud(on: fd, executable: executable), peer.isSameProcess(as: expected) else { return false }
        var ready = false
        return peer.withNativeSnapshot { APPetControlRequest(fd, $0, operation, &ready) }
    }
    private nonisolated static func send(_ document: PetHUDMirrorDocument, heartbeat: Bool,
                                         expected: AppProcessKernelSnapshot, executable: String) -> Bool {
        let fd = connect(); guard fd >= 0 else { return false }; defer { close(fd) }
        guard let peer = hud(on: fd, executable: executable), peer.isSameProcess(as: expected) else { return false }
        if heartbeat { return peer.withNativeSnapshot { APPetHeartbeatRequest(fd, $0) } }
        guard let bytes = try? JSONEncoder().encode(document), !bytes.isEmpty, bytes.count <= Int(AP_PET_MIRROR_MAX_BYTES) else { return false }
        return peer.withNativeSnapshot { pointer in bytes.withUnsafeBytes { APPetMirrorRequest(fd, pointer, $0.baseAddress, $0.count) } }
    }
    private nonisolated static func start(executable: String, daemon: String, home: String, interactive: Bool, ticket: UUID) -> Int32 {
        guard APDaemonProcessIsSessionHost(daemon) else { return -1 }
        let null = open("/dev/null", O_RDWR | O_CLOEXEC)
        guard null >= 0 else { return -1 }; defer { close(null) }
        return (try? spawnProcess(path: executable,
            arguments: [executable, interactive ? "--pet-hud-touch" : "--pet-hud", "--pet-instance", ticket.uuidString],
            environment: ["HOME=" + home, "PATH=/usr/bin:/bin", "TMPDIR=/private/var/tmp"],
            channel: null, identity: .mobile, newProcessGroup: true)) ?? -1
    }
}
