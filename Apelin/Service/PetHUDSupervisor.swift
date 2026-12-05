import ApelinCore
import CApelinPetControl
import Darwin
import Foundation

/// 唯一控制入口在主应用；HUD 自持跨进程单例锁。这里只管理桌宠，不申请主应用保活。
/// 所有阻塞 socket / spawn / waitpid 工作在专用串行队列；新偏好只更新状态机的期望。
actor PetHUDSupervisor {
    static let shared = PetHUDSupervisor()
    private init() {}
    private let io = DispatchQueue(label: "com.xyzl.apelin.pet-supervisor")
    private var loop: Task<Void, Never>?
    private var reconciling = false
    private var model = PetHUDLifecycle()
    private var application: AppProcessKernelSnapshot?
    private var executable: String?
    private var held: AppProcessKernelSnapshot?
    private var children: Set<Int32> = []
    private var launch: Launch?
    private var retry = PetHUDRetryBudget()
    private var manualActivation = false
    private var activeWorkCount = 0
    private var hasFreshWorkCount = false
    private let mirrorEpoch = UUID().uuidString
    private var mirrorSequence: UInt64 = 0
    private var lastMirrorDocument: PetHUDMirrorDocument?
    private var lastMirrorPeer: AppProcessKernelSnapshot?
    private(set) var summary = "桌宠已关闭"

    private struct Launch: Sendable {
        let ticket: UUID
        let pid: Int32
        let began: TimeInterval
    }
    private enum Probe: Sendable {
        case absent
        case found(AppProcessKernelSnapshot, ready: Bool)
        case unavailable
    }

    func start() {
        guard loop == nil,
              let own = AppProcessKernelSnapshot.read(pid: getpid()),
              own.identity.role == .application, own.isMobile,
              let path = Bundle.main.executablePath, own.isTrustedApplicationExecutable(path)
        else { return }
        application = own
        executable = path
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.reconcile()
                do { try await Task.sleep(nanoseconds: 2_000_000_000) }
                catch { break }
            }
        }
    }

    /// 后续设置页与状态桥只更新输入；绝不自动打开总开关或从磁盘恢复“手动点击”。
    func setManualActivation(_ active: Bool) async {
        manualActivation = active && LPLoadEnabled() && LPLoadLifecycle() == PetHUDLifecycleMode.manualOnly.rawValue
        await reconcile()
    }
    func updateActiveWorkCount(_ count: Int) async {
        activeWorkCount = max(0, count)
        await reconcile()
    }
    func refresh() async { await reconcile() }

    /// 设置页只读取真实监督结果，不把总开关开启当作窗口已经就绪。
    func settingsStatus() -> (summary: String, manualActivation: Bool) {
        (summary, manualActivation)
    }

    private func perform<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            io.async { continuation.resume(returning: work()) }
        }
    }

    private func desired() -> PetHUDLifecycle.Target? {
        let enabled = LPLoadEnabled()
        let lifecycle = LPLoadLifecycle()
        if !enabled || lifecycle != PetHUDLifecycleMode.manualOnly.rawValue { manualActivation = false }
        if enabled, lifecycle == PetHUDLifecycleMode.activeTasksOnly.rawValue, !hasFreshWorkCount {
            return held != nil || launch != nil ? model.desired : nil // 未知不是结束；也不因此重新创建实例。
        }
        return PetHUDIntent(
            enabled: enabled,
            interactive: LPLoadInteractive(),
            lifecycle: PetHUDLifecycleMode(rawValue: LPLoadLifecycle()) ?? .independent
        ).target(activeWorkCount: activeWorkCount, mainApp: application?.identity, manualActivation: manualActivation)
    }

    private func reconcile() async {
        guard !reconciling, let application, let executable else { return }
        reconciling = true
        defer { reconciling = false }
        let owned = Array(children)
        let reaped = await perform { owned.filter { LPPetReapChild($0) == 1 } }
        for pid in reaped {
            children.remove(pid)
            if let launch, launch.pid == pid {
                _ = model.didFail(ticket: launch.ticket, message: "桌宠启动未完成即退出")
                self.launch = nil
            }
            if let held, held.identity.pid == pid { recordExit(held.identity) }
        }
        if let held, await perform({ held.hasExited }) { recordExit(held.identity) }

        let probe = await perform { Self.probe(application: application, executable: executable) }
        if LPLoadEnabled(), mirrorSequence < 9_007_199_254_740_991 {
            mirrorSequence += 1
            let epoch = mirrorEpoch, sequence = mirrorSequence
            let document = await MainActor.run { ChatRuntime.active?.petHUDMirror(epoch: epoch, sequence: sequence) }
            hasFreshWorkCount = document?.connected == true
            if let document, document.connected { activeWorkCount = document.activeWorkCount }
            if let document, case let .found(peer, _) = probe {
                let unchanged = lastMirrorPeer?.isSameProcess(as: peer) == true
                    && lastMirrorDocument.map { Self.sameMirrorState($0, document) } == true
                let sent = await perform {
                    if unchanged {
                        // 断线快照不需要续租：它本来就不展示内容；连接快照只发短心跳。
                        return document.connected
                            ? Self.heartbeat(expected: peer, application: application, executable: executable)
                            : true
                    }
                    return Self.publish(document, expected: peer, application: application, executable: executable)
                }
                if sent {
                    lastMirrorDocument = document
                    lastMirrorPeer = peer
                } else {
                    lastMirrorDocument = nil
                    lastMirrorPeer = nil
                    hasFreshWorkCount = false
                }
            } else if document == nil {
                // 主运行时断连或尚未完成对账：下次恢复必须重新发送完整快照。
                lastMirrorDocument = nil
                lastMirrorPeer = nil
            }
        } else {
            hasFreshWorkCount = false
        }
        // await 期间关闭、切换模式或任务变化都以此刻最新偏好为准。
        let target = desired()
        if model.pending == nil, model.running == nil, launch == nil {
            switch probe {
            case let .found(peer, ready):
                held = peer
                if ready {
                    _ = model.recover(peer.identity)
                } else {
                    summary = "正在等待已有桌宠就绪"
                    if target == nil { await requestStop(peer, application: application, executable: executable) }
                    return // 尚未就绪的已有实例也不得并发拉起第二只。
                }
            case .unavailable:
                summary = "桌宠控制通道未通过身份校验或暂时无响应"
                return // 不能把无响应或验证失败当作端点不存在。
            case .absent:
                if held != nil {
                    summary = "正在等待原桌宠退出，尚未取得退出证据"
                    return
                }
            }
        }
        _ = model.request(target)
        switch model.pending {
        case let .start(ticket, target):
            if let launch {
                if case let .found(peer, ready) = probe,
                   peer.identity.pid == launch.pid,
                   peer.identity.role == .petHUD(interactive: target.interactive, instance: ticket) {
                    held = peer
                    if ready {
                        _ = model.didStart(ticket: ticket, process: peer.identity)
                        self.launch = nil
                        summary = model.pending == nil ? "桌宠窗口已就绪" : "正在应用最新桌宠设置"
                        return
                    }
                    if model.desired == nil || ProcessInfo.processInfo.systemUptime - launch.began >= 10 {
                        await requestStop(peer, application: application, executable: executable)
                    }
                }
                summary = "正在等待本次桌宠就绪或确认退出"
                return // 超时也不遗忘未回收的子进程；没有 killall 或按路径终止。
            }
            guard model.desired == target else {
                _ = model.didFail(ticket: ticket, message: "桌宠启动已在创建子进程前取消或切换")
                summary = model.desired == nil ? "桌宠已关闭" : "正在应用最新桌宠设置"
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard retry.take(at: now) else {
                summary = "桌宠启动已暂停重试，等待冷却后重新检查"
                return
            }
            let home = RoothideRoot.mobileHome(for: executable)
            let pid = await perform { LPPetStartChild(target.interactive, ticket.uuidString, home) }
            if pid > 1 {
                children.insert(pid)
                launch = Launch(ticket: ticket, pid: pid, began: now)
                summary = "已创建桌宠子进程，正在核验窗口就绪"
            } else {
                _ = model.didFail(ticket: ticket, message: "无法创建可信的桌宠子进程")
                summary = "桌宠子进程启动失败"
            }
        case let .stop(ticket, process):
            guard let held, held.identity == process else {
                summary = "缺少原桌宠内核身份，停止尚未确认"
                return
            }
            if await perform({ held.hasExited }) {
                _ = model.didStop(ticket: ticket, process: process)
                self.held = nil
            } else {
                let answered = await requestStop(held, application: application, executable: executable)
                summary = answered ? "已请求原桌宠退出，等待内核确认" : "桌宠停止应答未确认，仍保留原实例身份"
            }
        case nil:
            if model.running == nil {
                summary = model.failure ?? "桌宠已关闭"
            } else if case let .found(peer, ready) = probe, peer.identity == model.running, ready {
                summary = "桌宠窗口已就绪"
            } else {
                summary = "仍持有原桌宠身份，当前窗口状态尚未确认"
            }
        }
    }

    private func recordExit(_ process: AppProcessIdentity) {
        if case let .stop(ticket, expected) = model.pending, expected == process {
            _ = model.didStop(ticket: ticket, process: process)
        } else {
            _ = model.didExit(process)
        }
        if held?.identity == process { held = nil }
    }

    @discardableResult
    private func requestStop(
        _ peer: AppProcessKernelSnapshot,
        application: AppProcessKernelSnapshot,
        executable: String
    ) async -> Bool {
        // 传输完成不清空 running；只有 reaped / hasExited 才能完成状态机停止。
        return await perform { Self.exchange(operation: UInt32(AP_PET_STOP), expected: peer, application: application, executable: executable) }
    }

    private nonisolated static func probe(application: AppProcessKernelSnapshot, executable: String) -> Probe {
        let fd = LPPetControlConnect()
        guard fd >= 0 else { return errno == ENOENT || errno == ECONNREFUSED ? .absent : .unavailable }
        defer { close(fd) }
        guard let peer = AppProcessKernelSnapshot.peer(on: fd),
              let binding = PetHUDPeerBinding(hud: peer, application: application, expectedExecutable: executable),
              binding.authenticateHUD(on: fd)
        else { return .unavailable }
        var ready = false
        let answered = peer.withNativeSnapshot { APPetControlRequest(fd, $0, UInt32(AP_PET_QUERY), &ready) }
        return answered ? .found(peer, ready: ready) : .unavailable
    }

    private nonisolated static func sameMirrorState(_ lhs: PetHUDMirrorDocument, _ rhs: PetHUDMirrorDocument) -> Bool {
        lhs.epoch == rhs.epoch && lhs.connected == rhs.connected
            && lhs.activeWorkCount == rhs.activeWorkCount && lhs.sessions == rhs.sessions
    }

    private nonisolated static func heartbeat(
        expected: AppProcessKernelSnapshot,
        application: AppProcessKernelSnapshot,
        executable: String
    ) -> Bool {
        guard LPLoadEnabled() else { return false }
        let fd = LPPetControlConnect()
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard let peer = AppProcessKernelSnapshot.peer(on: fd), peer.isSameProcess(as: expected),
              let binding = PetHUDPeerBinding(hud: peer, application: application, expectedExecutable: executable),
              binding.authenticateHUD(on: fd) else { return false }
        return peer.withNativeSnapshot { APPetHeartbeatRequest(fd, $0) }
    }

    private nonisolated static func publish(
        _ document: PetHUDMirrorDocument,
        expected: AppProcessKernelSnapshot,
        application: AppProcessKernelSnapshot,
        executable: String
    ) -> Bool {
        guard LPLoadEnabled(), let bytes = try? JSONEncoder().encode(document), !bytes.isEmpty,
              bytes.count <= Int(AP_PET_MIRROR_MAX_BYTES) else { return false }
        let fd = LPPetControlConnect()
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard let peer = AppProcessKernelSnapshot.peer(on: fd), peer.isSameProcess(as: expected),
              let binding = PetHUDPeerBinding(hud: peer, application: application, expectedExecutable: executable),
              binding.authenticateHUD(on: fd) else { return false }
        return peer.withNativeSnapshot { snapshot in
            bytes.withUnsafeBytes { APPetMirrorRequest(fd, snapshot, $0.baseAddress, $0.count) }
        }
    }

    private nonisolated static func exchange(
        operation: UInt32,
        expected: AppProcessKernelSnapshot,
        application: AppProcessKernelSnapshot,
        executable: String
    ) -> Bool {
        let fd = LPPetControlConnect()
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard let peer = AppProcessKernelSnapshot.peer(on: fd), peer.isSameProcess(as: expected),
              let binding = PetHUDPeerBinding(hud: peer, application: application, expectedExecutable: executable),
              binding.authenticateHUD(on: fd)
        else { return false }
        var ready = false
        return peer.withNativeSnapshot { APPetControlRequest(fd, $0, operation, &ready) }
    }
}
