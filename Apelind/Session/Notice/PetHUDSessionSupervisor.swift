import ApelinCore
import ApelinProtocol
import CAppXPC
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
    private enum ActionOperation: Equatable, Sendable {
        case stop(sessionID: String, taskID: TaskID)
        case plugin(AgentPluginPetAction)
        case passThrough
    }
    private struct ActionDraft: Equatable, Sendable {
        let kind: String
        let title: String
        let sessionID: String?
        let operation: ActionOperation
    }
    private struct ActionTicket: Sendable {
        let id: UUID
        let generation: String
        var sequence: UInt64
        let expiresAt: TimeInterval
        let operation: ActionOperation
    }
    private struct ActionClick: Sendable { let id: UUID; let sequence: UInt64 }
    private struct ActionPoll: Sendable { let connected: Bool; let click: ActionClick? }
    private struct PassThroughTransition: Sendable {
        let revision: UUID
        let source: AppProcessIdentity
    }
    typealias StopActionHandler = @Sendable (String, TaskID) async throws -> Void
    private let plugins: PetPluginClient
    private var clickToken: Int32?
    private var lastClickWake: TimeInterval = -.infinity
    private var currentBubble: AgentPluginPetBubble?
    private var seenBubbles: Set<UUID> = []
    private var latestBubbleStart: TimeInterval = -1
    typealias ApprovalActionHandler = @Sendable (PetHUDApprovalBinding, AgentApproveRequest) async throws -> Void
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
    private var applicationInForeground = true
    private var showInApp = false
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
    private var lastStatusProbe: Probe?
    private var summary = "桌宠已关闭"
    private let epoch = UUID().uuidString
    private var sequence: UInt64 = 0
    private var lastDocument: PetHUDMirrorDocument?
    private var lastPeer: AppProcessKernelSnapshot?
    private var stopActionHandler: StopActionHandler?
    private var pluginJob: Task<Void, Never>?
    private var approvalActionHandler: ApprovalActionHandler?
    private var approvalTickets: [String: PetHUDApprovalTicket] = [:]
    private var approvalTargets: [PetHUDApprovalBinding] = []
    private var approvalSequence: UInt64 = 0
    private var lastApprovalClickSequence: UInt64 = 0
    // 已领取的原请求即使应答丢失、配置变化或 HUD 重启也不重新签票；有界且不保留正文。
    private var consumedApprovals: Set<String> = []
    private var actionDrafts: [ActionDraft] = []
    private var actionTickets: [String: ActionTicket] = [:]
    private var actionGeneration: String?
    private var actionPeer: AppProcessKernelSnapshot?
    private var actionDirectoryExpiresAt: TimeInterval = 0
    private var lastActionClickSequence: UInt64 = 0
    private var passThroughTransition: PassThroughTransition?

    init(installRoot: String, ownPath: String, home: String, state: URL, registry: TaskRegistry) {
        let prefix = installRoot == "/" ? "" : installRoot
        executable = prefix + "/Applications/Apelin.app/Apelin"
        plugins = PetPluginClient(home: home, executable: prefix + "/Applications/Apelin.app/Apelin", daemon: ownPath)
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
        PetHUDStatus(epoch: epoch, summary: summary, manualActivation: manualActivation,
                     windowReady: windowReady, presentation: settingsPresentation())
    }

    /// 仅投影观测值，不改启停、授权或重试语义。未知探测不能冒充 Off 或 Running。
    private func settingsPresentation() -> PetHUDPresentation? {
        guard !stopping, let lastStatusProbe else { return nil }
        switch lastStatusProbe {
        case .unavailable:
            return nil
        case let .found(peer, ready):
            if case let .stop(_, expected) = model.pending, expected == peer.identity { return .stopping }
            if case .start = model.pending { return .starting }
            guard ready, windowReady, model.pending == nil, model.running == peer.identity,
                  held?.identity == peer.identity,
                  case let .petHUD(interactive, _) = peer.identity.role else { return nil }
            return interactive ? .runningInteractive : .runningPassThrough
        case .absent:
            if case .start = model.pending { return .starting }
            if case .stop = model.pending { return .stopping }
            guard model.running == nil, held == nil, launch == nil, model.failure == nil else { return nil }
            return .stopped
        }
    }

    func configureActionHandlers(stop: @escaping StopActionHandler, approval: @escaping ApprovalActionHandler) {
        guard stopActionHandler == nil, approvalActionHandler == nil, !stopping else { return }
        stopActionHandler = stop
        approvalActionHandler = approval
        var token: Int32 = 0
        if notify_register_dispatch(PetPluginRequest.clickNotification, &token, io, { [weak self] _ in
            Task { await self?.wakeForClick() }
        }) == NOTIFY_STATUS_OK { clickToken = token }
    }

    // 通知只提示提前轮询，不能提供任何动作。丢失时仍由原定时器处理。
    private func wakeForClick() async {
        let now = ProcessInfo.processInfo.systemUptime
        guard !stopping, configuration.enabled, configuration.interactive, windowReady,
              lastDocument != nil, now - lastClickWake >= 0.2 else { return }
        lastClickWake = now
        await reconcile()
    }

    private func pluginBubble(_ incoming: AgentPluginPetBubble?, observedAt now: TimeInterval) -> PetHUDMirrorPluginBubble? {
        guard let event = incoming, event.expiresUptime > now, event.expiresUptime <= now + event.duration else {
            currentBubble = nil
            return nil
        }
        if event != currentBubble {
            let start = event.expiresUptime - event.duration
            guard start >= latestBubbleStart, seenBubbles.count < 4096, seenBubbles.insert(event.id).inserted else {
                currentBubble = nil
                return nil
            }
            currentBubble = event
            latestBubbleStart = start
        }
        return PetHUDMirrorPluginBubble(id: event.id.uuidString, pluginID: event.binding.pluginID,
            instanceID: event.binding.instanceID.uuidString, reviewDigest: event.binding.reviewDigest,
            text: event.text, duration: event.duration, expiresAt: event.expiresUptime,
            leaseExpiresAt: min(event.expiresUptime, now + 3))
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
        passThroughTransition = nil
        if value != configuration {
            guard canSave else { throw ApelinError(.unavailable, "原桌宠配置尚未安全保留，未覆盖该记录。") }
            try JSONCoding.encode(value).write(to: file, options: .atomic)
            configuration = value
            manualActivation = false
        }
        if application?.isSameProcess(as: app) != true { manualActivation = false }
        if let foreground = request.applicationInForeground { applicationInForeground = foreground }
        if let show = request.showInApp { showInApp = show }
        application = app
        applicationAlive = true
        intentOrder = ordered
        intentRevision = UUID()
        windowReady = false
        lastStatusProbe = nil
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
        lastStatusProbe = nil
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
        let path = executable
        let probe = await perform { Self.probe(executable: path) }
        guard isCurrent(revision) else { return }
        lastStatusProbe = probe
        // 先领取当前窗口已排队且仍有效的点击，再更新目录，避免发新票据吞掉上一次点击。
        var catalog: PetPluginReply?
        if configuration.enabled, case let .found(peer, ready) = probe, ready {
            if configuration.interactive, passThroughTransition == nil, windowReady,
               lastPeer?.isSameProcess(as: peer) == true, let accepted = lastDocument {
                await pollApproval(peer: peer, document: accepted, revision: revision)
                guard isCurrent(revision) else { return }
                await pollAction(peer: peer, document: accepted, revision: revision)
                guard isCurrent(revision) else { return }
            }
            catalog = await plugins.exchange(PetPluginRequest(now: ProcessInfo.processInfo.systemUptime))
            guard isCurrent(revision) else { return }
            // 目录查询期间，窗口仍显示上一轮票据。换票前再领取一次，只接受新目录仍发布的原实例动作。
            if configuration.interactive, passThroughTransition == nil, windowReady,
               lastPeer?.isSameProcess(as: peer) == true, let accepted = lastDocument {
                await pollApproval(peer: peer, document: accepted, revision: revision)
                guard isCurrent(revision) else { return }
                await pollAction(peer: peer, document: accepted, revision: revision,
                                 allowedPlugins: catalog?.actions ?? [])
                guard isCurrent(revision) else { return }
            }
        }
        // 探测和目录查询可能消耗一次完整事务期限，不能提前消耗状态快照的租约。
        var document = await registry.petHUDMirror(epoch: epoch, sequence: sequence)
        guard isCurrent(revision) else { return }
        document.pluginBubble = pluginBubble(catalog?.bubble, observedAt: document.observedAt)
        document.suppressed = applicationAlive && applicationInForeground && !showInApp
        if configuration.enabled, case let .found(peer, ready) = probe {
            let stops = await registry.petHUDStopTargets(for: document)
            guard isCurrent(revision) else { return }
            var drafts: [ActionDraft] = []
            if configuration.interactive, ready {
                drafts = stops.map {
                    ActionDraft(kind: "stop", title: "停止任务", sessionID: $0.sessionID,
                                operation: .stop(sessionID: $0.sessionID, taskID: $0.taskID))
                }
                if pluginJob == nil, let catalog {
                    for action in catalog.actions.prefix(4) {
                        drafts.append(ActionDraft(kind: "plugin", title: action.title, sessionID: nil, operation: .plugin(action)))
                    }
                }
                if canSave {
                    drafts.append(ActionDraft(kind: "passThrough", title: "切换为触摸穿透", sessionID: nil, operation: .passThrough))
                }
            }
            let generation = intentRevision.uuidString
            document.configurationGeneration = generation
            // 动作期限必须与快照共用观察时刻；异步目录查询不能把期限推到接收端上限之外。
            document.actions = actionDirectory(drafts, generation: generation, peer: peer,
                                               now: document.observedAt)
            let approvals = configuration.interactive && ready && approvalActionHandler != nil
                ? await registry.petHUDApprovalTargets(for: document) : []
            guard isCurrent(revision) else { return }
            document.approvalCards = approvalDirectory(approvals, peer: peer, now: document.observedAt)
            let unchanged = lastPeer?.isSameProcess(as: peer) == true && lastDocument.map {
                $0.epoch == document.epoch && $0.connected == document.connected &&
                    $0.activeWorkCount == document.activeWorkCount && $0.sessions == document.sessions &&
                    $0.pluginBubble == document.pluginBubble && $0.suppressed == document.suppressed &&
                    $0.configurationGeneration == document.configurationGeneration && $0.actions == document.actions &&
                    $0.approvalCards == document.approvalCards
            } == true
            let outgoing = document
            var sent = await perform {
                Self.send(outgoing, heartbeat: unchanged, expected: peer, executable: path)
            }
            guard isCurrent(revision) else { return }
            var sentFullDocument = !unchanged
            if !sent, unchanged {
                // 迟到心跳不能复活过期镜像；仅重发本轮完整快照，并重新核验同一内核实例。
                sent = await perform {
                    Self.send(outgoing, heartbeat: false, expected: peer, executable: path)
                }
                guard isCurrent(revision) else { return }
                sentFullDocument = true
            }
            if sent {
                lastPeer = peer
                if sentFullDocument {
                    lastDocument = document
                    for id in actionTickets.keys {
                        guard var ticket = actionTickets[id] else { continue }
                        ticket.sequence = document.sequence
                        actionTickets[id] = ticket
                    }
                    approvalSequence = document.sequence
                }
                if configuration.interactive, ready, passThroughTransition == nil,
                   let accepted = lastDocument {
                    await pollApproval(peer: peer, document: accepted, revision: revision)
                    guard isCurrent(revision) else { return }
                    await pollAction(peer: peer, document: accepted, revision: revision)
                }
            } else {
                lastPeer = nil; lastDocument = nil; invalidateActionDirectory()
            }
        } else {
            lastPeer = nil; lastDocument = nil; invalidateActionDirectory()
        }
        guard isCurrent(revision) else { return }
        let mode = PetHUDLifecycleMode(rawValue: configuration.lifecycle) ?? .independent
        if !configuration.enabled || mode != .manualOnly { manualActivation = false }
        var target = PetHUDIntent(enabled: configuration.enabled, interactive: configuration.interactive, lifecycle: mode)
            .target(activeWorkCount: document.activeWorkCount, mainApp: applicationAlive ? application?.identity : nil,
                    manualActivation: manualActivation)
        // 任务模式的最后一项刚结束时，仅让已经核验就绪的原实例展示短终态。
        // 不把终态伪算为工作，不创建/恢复新实例；关闭、在途停止及未知探测均不延后。
        if target == nil, configuration.enabled, mode == .activeTasksOnly, document.connected,
           model.pending == nil, let running = model.running, held?.identity == running,
           case let .found(peer, ready) = probe, ready, peer.identity == running,
           let existing = model.desired, existing.interactive == configuration.interactive,
           document.sessions.contains(where: {
               guard !$0.working, let changed = $0.updatedAt else { return false }
               let age = document.observedAt - changed
               return age >= 0 && age < 4
           }) {
            target = existing
        }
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
                        if let transition = passThroughTransition,
                           transition.revision == revision,
                           transition.source != peer.identity,
                           peer.identity.role == .petHUD(interactive: false, instance: ticket) {
                            passThroughTransition = nil
                            summary = windowReady ? "已切换为触摸穿透" : "正在应用最新桌宠设置"
                        } else {
                            summary = windowReady ? "桌宠窗口已就绪" : "正在应用最新桌宠设置"
                        }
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
            if model.running == nil {
                if let transition = passThroughTransition, transition.revision == revision, held == nil {
                    passThroughTransition = nil
                    summary = "已保存触摸穿透偏好；当前生命周期未启动桌宠"
                } else {
                    summary = model.failure ?? "桌宠已关闭"
                }
            } else if case let .found(peer, ready) = probe, peer.identity == model.running, ready {
                windowReady = true; summary = "桌宠窗口已就绪"
            } else { summary = "仍持有原桌宠身份，窗口状态尚未确认" }
        }
    }

    private func recordExit(_ process: AppProcessIdentity) {
        if case let .stop(ticket, expected) = model.pending, expected == process { _ = model.didStop(ticket: ticket, process: process) }
        else { _ = model.didExit(process) }
        if held?.identity == process { held = nil }
        windowReady = false; lastStatusProbe = nil; lastPeer = nil; lastDocument = nil
        invalidateActionDirectory()
    }
    private func requestStop(_ peer: AppProcessKernelSnapshot) async -> Bool {
        let path = executable
        return await perform { Self.exchange(operation: UInt32(AP_PET_STOP), expected: peer, executable: path) }
    }

    private func requestPassThrough(from peer: AppProcessKernelSnapshot) -> Bool {
        guard !stopping, configuration.enabled, configuration.interactive, windowReady,
              passThroughTransition == nil, held?.isSameProcess(as: peer) == true,
              model.running == peer.identity, lastPeer?.isSameProcess(as: peer) == true,
              canSave else { return false }
        var next = configuration
        next.interactive = false
        do { try JSONCoding.encode(next).write(to: file, options: .atomic) }
        catch { summary = "桌宠触摸穿透切换未写入后台偏好"; return false }
        configuration = next
        let revision = UUID()
        intentRevision = revision
        passThroughTransition = PassThroughTransition(revision: revision, source: peer.identity)
        windowReady = false
        lastStatusProbe = nil
        invalidateActionDirectory()
        summary = "正在切换为触摸穿透"
        reconcileAgain = true
        return true
    }

    private func actionDirectory(_ drafts: [ActionDraft], generation: String,
                                peer: AppProcessKernelSnapshot, now: TimeInterval) -> [PetHUDMirrorAction] {
        let samePeer = actionPeer?.isSameProcess(as: peer) == true
        // 定时器每两秒轮询，给下一轮目录查询再留 0.8 秒，单张票据仍只存活 3.5 秒。
        let renew = !samePeer || generation != actionGeneration || drafts != actionDrafts ||
            now + 2.8 >= actionDirectoryExpiresAt || actionTickets.count != drafts.count
        if renew {
            if !samePeer { lastActionClickSequence = 0 }
            actionTickets.removeAll(keepingCapacity: true)
            actionDrafts = drafts
            actionGeneration = generation
            actionPeer = peer
            actionDirectoryExpiresAt = now + 3.5
            for draft in drafts {
                let id = UUID()
                actionTickets[id.uuidString] = ActionTicket(id: id, generation: generation, sequence: 0,
                    expiresAt: actionDirectoryExpiresAt, operation: draft.operation)
            }
        }
        // 票据随机更新，按钮顺序仍按已验证的插件和动作目录排列。
        return drafts.compactMap { draft in
            guard let ticket = actionTickets.values.first(where: { $0.operation == draft.operation }) else { return nil }
            return PetHUDMirrorAction(id: ticket.id.uuidString, kind: draft.kind,
                title: draft.title, sessionID: draft.sessionID, expiresAt: ticket.expiresAt)
        }
    }

    private func approvalKey(_ binding: PetHUDApprovalBinding) -> String {
        "\(binding.taskID.rawValue)/\(binding.requestSequence)/\(binding.approvalID)"
    }

    private func approvalDirectory(_ targets: [PetHUDApprovalBinding], peer: AppProcessKernelSnapshot,
                                   now: TimeInterval) -> [PetHUDMirrorApprovalCard] {
        let available = targets.filter { !consumedApprovals.contains(approvalKey($0)) }
        let current = approvalTickets.values.allSatisfy {
            $0.hud == peer.identity && $0.generation == intentRevision && $0.expiresAt > now + 0.5
        }
        if !current || approvalTargets != available || approvalTickets.count != available.count {
            if approvalTickets.values.contains(where: { $0.hud != peer.identity }) { lastApprovalClickSequence = 0 }
            approvalTickets.removeAll(keepingCapacity: true)
            approvalTargets = available
            guard let sourceEpoch = UUID(uuidString: epoch), consumedApprovals.count < 4096 else { return [] }
            for binding in available {
                let id = UUID()
                if let ticket = PetHUDApprovalTicket(id: id, epoch: sourceEpoch, generation: intentRevision,
                    hud: peer.identity, issuedAt: now, expiresAt: now + 3.5, binding: binding) {
                    approvalTickets[id.uuidString] = ticket
                }
            }
        }
        return approvalTickets.values.sorted { $0.id.uuidString < $1.id.uuidString }.map {
            $0.binding.card(actionID: $0.id, expiresAt: $0.expiresAt)
        }
    }

    private func pollApproval(peer: AppProcessKernelSnapshot, document: PetHUDMirrorDocument, revision: UUID) async {
        guard !approvalTickets.isEmpty, let approvalActionHandler else { return }
        let path = executable
        let response = await perform { Self.pullApproval(expected: peer, executable: path) }
        guard let response else { return }
        let click = ActionClick(id: response.id, sequence: response.sequence)
        // 先取走票据和记下原请求，不在第一个 await 之后才消费。
        guard var ticket = approvalTickets.removeValue(forKey: response.id.uuidString) else {
            _ = await perform { Self.acknowledgeAction(click, outcome: UInt32(AP_PET_ACTION_REJECTED), expected: peer, executable: path) }
            return
        }
        consumedApprovals.insert(approvalKey(ticket.binding))
        let ordered = response.sequence > lastApprovalClickSequence
        lastApprovalClickSequence = max(lastApprovalClickSequence, response.sequence)
        let current = await registry.petHUDApprovalBinding(taskID: ticket.binding.taskID,
            sessionID: ticket.binding.sessionID, approvalID: ticket.binding.approvalID)
        guard ordered, isCurrent(revision), configuration.interactive, windowReady,
              lastPeer?.isSameProcess(as: peer) == true, held?.isSameProcess(as: peer) == true,
              model.running == peer.identity, lastDocument?.sequence == document.sequence,
              approvalSequence == document.sequence, document.configurationGeneration == revision.uuidString,
              document.approvalCards?.contains(where: { $0.actionID == response.id.uuidString }) == true,
              let sourceEpoch = UUID(uuidString: document.epoch),
              let request = ticket.consume(id: response.id, epoch: sourceEpoch, generation: revision,
                  hud: peer.identity, now: ProcessInfo.processInfo.systemUptime, current: current,
                  decision: response.decision, optionMask: response.mask) else {
            _ = await perform { Self.acknowledgeAction(click, outcome: UInt32(AP_PET_ACTION_REJECTED), expected: peer, executable: path) }
            return
        }
        var outcome = UInt32(AP_PET_ACTION_UNCONFIRMED)
        do {
            try await approvalActionHandler(ticket.binding, request)
            outcome = isCurrent(revision) ? UInt32(AP_PET_ACTION_CONFIRMED) : UInt32(AP_PET_ACTION_UNCONFIRMED)
        } catch { /* 不重试；结果由原审批事件与 worker 最终决定。 */ }
        _ = await perform { Self.acknowledgeAction(click, outcome: outcome, expected: peer, executable: path) }
    }

    private struct ApprovalResponse: Sendable {
        let id: UUID
        let sequence: UInt64
        let decision: PetHUDApprovalDecision
        let mask: UInt32
    }
    private nonisolated static func pullApproval(expected: AppProcessKernelSnapshot, executable: String) -> ApprovalResponse? {
        let fd = connect()
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard let peer = hud(on: fd, executable: executable), peer.isSameProcess(as: expected) else { return nil }
        var response = APPetHUDApprovalResponse(), hasResponse = false
        guard peer.withNativeSnapshot({ APPetApprovalPullRequest(fd, $0, &response, &hasResponse) }), hasResponse,
              let decision = PetHUDApprovalDecision(rawValue: response.decision) else { return nil }
        let bytes = withUnsafeBytes(of: response.click.identifier) { Array($0.prefix(16)) }
        guard bytes.count == 16 else { return nil }
        let id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return ApprovalResponse(id: id, sequence: response.click.sequence, decision: decision, mask: response.optionMask)
    }

    private func invalidateActionDirectory() {
        approvalTickets.removeAll(keepingCapacity: true)
        approvalTargets.removeAll(keepingCapacity: true)
        approvalSequence = 0
        lastApprovalClickSequence = 0
        actionDrafts.removeAll(keepingCapacity: true)
        actionTickets.removeAll(keepingCapacity: true)
        actionGeneration = nil
        actionPeer = nil
        actionDirectoryExpiresAt = 0
        lastActionClickSequence = 0
    }

    private func pollAction(peer: AppProcessKernelSnapshot, document: PetHUDMirrorDocument, revision: UUID,
                            allowedPlugins: [AgentPluginPetAction]? = nil) async {
        let path = executable
        let poll = await perform { Self.pullAction(expected: peer, executable: path) }
        guard let click = poll.click else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let key = click.id.uuidString
        guard click.sequence > lastActionClickSequence, click.sequence <= 9_007_199_254_740_991 else {
            _ = await perform { Self.acknowledgeAction(click, outcome: UInt32(AP_PET_ACTION_REJECTED), expected: peer, executable: path) }
            return
        }
        lastActionClickSequence = click.sequence
        guard poll.connected, isCurrent(revision), lastPeer?.isSameProcess(as: peer) == true,
              lastDocument?.sequence == document.sequence,
              let ticket = actionTickets[key], ticket.id == click.id,
              ticket.generation == revision.uuidString, ticket.generation == document.configurationGeneration,
              ticket.sequence == document.sequence, ticket.expiresAt > now,
              document.actions?.contains(where: { $0.id == key && $0.expiresAt > now }) == true,
              actionPeer?.isSameProcess(as: peer) == true else {
            _ = await perform { Self.acknowledgeAction(click, outcome: UInt32(AP_PET_ACTION_REJECTED), expected: peer, executable: path) }
            return
        }
        // Consume before the first await. No failure, disconnect or lost acknowledgement can replay this ticket.
        actionTickets.removeValue(forKey: key)
        let requested = UInt32(AP_PET_ACTION_REQUESTED)
        if case .passThrough = ticket.operation {
            guard requestPassThrough(from: peer) else {
                _ = await perform { Self.acknowledgeAction(click, outcome: UInt32(AP_PET_ACTION_REJECTED), expected: peer, executable: path) }
                return
            }
            // REQUESTED 只确认票据已被唯一监督器领取；旧实例退出和新被动实例就绪由生命周期状态机完成。
            _ = await perform { Self.acknowledgeAction(click, outcome: requested, expected: peer, executable: path) }
            return
        }
        if case let .plugin(action) = ticket.operation {
            guard pluginJob == nil, configuration.interactive, windowReady,
                  held?.isSameProcess(as: peer) == true, model.running == peer.identity,
                  allowedPlugins?.contains(action) != false else {
                _ = await perform { Self.acknowledgeAction(click, outcome: UInt32(AP_PET_ACTION_REJECTED), expected: peer, executable: path) }
                return
            }
            guard await perform({ Self.acknowledgeAction(click, outcome: requested, expected: peer, executable: path) }),
                  isCurrent(revision), ticket.expiresAt > ProcessInfo.processInfo.systemUptime else { return }
            let request = PetPluginRequest(id: ticket.id, action: action, now: ProcessInfo.processInfo.systemUptime)
            // JS 回调可跨越多轮心跳，领取后独立等待，不能堵住窗口、审批和任务快照。
            pluginJob = Task { [weak self] in
                guard let self else { return }
                await self.executePlugin(request, click: click, peer: peer, revision: revision)
            }
            return
        }
        var outcome = UInt32(AP_PET_ACTION_UNCONFIRMED)
        if case let .stop(sessionID, taskID) = ticket.operation, let stopActionHandler {
            do {
                try await stopActionHandler(sessionID, taskID)
                outcome = requested
            } catch { outcome = UInt32(AP_PET_ACTION_UNCONFIRMED) }
        }
        _ = await perform { Self.acknowledgeAction(click, outcome: outcome, expected: peer, executable: path) }
    }

    private func executePlugin(_ request: PetPluginRequest, click: ActionClick,
                               peer: AppProcessKernelSnapshot, revision: UUID) async {
        guard !Task.isCancelled, isCurrent(revision), held?.isSameProcess(as: peer) == true else {
            pluginJob = nil
            return
        }
        let reply = await plugins.exchange(request)
        pluginJob = nil
        guard !Task.isCancelled, isCurrent(revision), held?.isSameProcess(as: peer) == true,
              lastPeer?.isSameProcess(as: peer) == true, configuration.interactive, windowReady else { return }
        let outcome = UInt32(reply == nil ? AP_PET_ACTION_UNCONFIRMED : AP_PET_ACTION_CONFIRMED)
        let path = executable
        _ = await perform { Self.acknowledgeAction(click, outcome: outcome, expected: peer, executable: path) }
        // 回执只确认执行。重新从当前宿主读取展示数据，失败时不重放调用。
        if isCurrent(revision) { await reconcile() }
    }

    private nonisolated static func pullAction(expected: AppProcessKernelSnapshot, executable: String) -> ActionPoll {
        let fd = connect()
        guard fd >= 0 else { return ActionPoll(connected: false, click: nil) }
        defer { close(fd) }
        guard let peer = hud(on: fd, executable: executable), peer.isSameProcess(as: expected) else {
            return ActionPoll(connected: false, click: nil)
        }
        var nativeClick = APPetHUDClick()
        var hasClick = false
        let received = peer.withNativeSnapshot {
            APPetActionPullRequest(fd, $0, &nativeClick, &hasClick)
        }
        guard received else { return ActionPoll(connected: false, click: nil) }
        guard hasClick else { return ActionPoll(connected: true, click: nil) }
        let bytes = withUnsafeBytes(of: nativeClick.identifier) { Array($0.prefix(16)) }
        guard bytes.count == 16 else { return ActionPoll(connected: false, click: nil) }
        let id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                              bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return ActionPoll(connected: true, click: ActionClick(id: id, sequence: nativeClick.sequence))
    }

    private nonisolated static func acknowledgeAction(_ click: ActionClick, outcome: UInt32,
                                                       expected: AppProcessKernelSnapshot, executable: String) -> Bool {
        let fd = connect()
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard let peer = hud(on: fd, executable: executable), peer.isSameProcess(as: expected) else { return false }
        var nativeClick = APPetHUDClick()
        let identifier = withUnsafeBytes(of: click.id.uuid) { Array($0.prefix(16)) }
        guard identifier.count == 16 else { return false }
        withUnsafeMutableBytes(of: &nativeClick.identifier) { destination in
            for index in 0 ..< min(destination.count, identifier.count) { destination[index] = identifier[index] }
        }
        nativeClick.sequence = click.sequence
        return peer.withNativeSnapshot {
            APPetActionAckRequest(fd, $0, &nativeClick, outcome)
        }
    }

    func shutdown() async {
        stopping = true; manualActivation = false
        lastStatusProbe = nil
        lastPeer = nil; lastDocument = nil
        passThroughTransition = nil
        invalidateActionDirectory()
        stopActionHandler = nil; approvalActionHandler = nil
        if let clickToken { notify_cancel(clickToken); self.clickToken = nil }
        pluginJob?.cancel()
        pluginJob = nil
        currentBubble = nil
        // 串行 I/O 屏障也等正在执行的 spawn 结束；此后只探测/停止，不发送镜像或心跳。
        let path = executable
        let probe = await perform { Self.probe(executable: path) }
        if case let .found(peer, _) = probe { _ = await requestStop(peer) }
        else if let held { _ = await requestStop(held) }
    }

    private nonisolated static func connect() -> Int32 {
        var endpoint = APPetEndpoint()
        guard APPetEndpointOpenMobile(&endpoint, ApelinControlDirectory.path()) else { return -1 }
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
        guard APDaemonProcessIsSessionHost(daemon),
              let temporary = ApelinControlDirectory.ensureTemporaryDirectory(home: home) else { return -1 }
        let null = open("/dev/null", O_RDWR | O_CLOEXEC)
        guard null >= 0 else { return -1 }; defer { close(null) }
        return (try? spawnProcess(path: executable,
            arguments: [executable, interactive ? "--pet-hud-touch" : "--pet-hud", "--pet-instance", ticket.uuidString],
            environment: ["HOME=" + home, "PATH=/usr/bin:/bin", "TMPDIR=" + temporary],
            channel: null, identity: .mobile, newProcessGroup: true)) ?? -1
    }
}
