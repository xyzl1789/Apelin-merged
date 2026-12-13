import ApelinProtocol
import Darwin
import Foundation

/// UIKit 真正退后台时优先解除隐藏。保活期间 UIKit 可能一直在前台，需再看真实可见位。
struct PetHUDVisibility {
    private var lastForeground: Bool?
    private(set) var revision: UInt64 = 0

    mutating func update(uiKitForeground: Bool, bridge: Bool?) -> (foreground: Bool, revision: UInt64)? {
        let foreground = uiKitForeground && (bridge ?? true)
        // 重复的五秒回报不能让菜单和审批票据换代。
        guard lastForeground != foreground else { return nil }
        lastForeground = foreground
        revision += 1
        return (foreground, revision)
    }
}

/// 主应用只是桌宠设置的客户端；不探测 HUD、不 spawn、不续租、不读取会话镜像。
/// 后台会话宿主是唯一监督器，关闭主应用保活不会切断后台状态发布。
actor PetHUDSupervisor {
    static let shared = PetHUDSupervisor()
    private init() {}
    private var started = false
    private var refreshing = false
    // 已读取但尚未确认的轮次可接收显示状态和已保存的偏好，不能接收手动点击。
    private var configuringEpoch: String?
    private var lastConfiguration: Configuration?
    private var hostEpoch: String?
    private var intentSequence: UInt64 = 0
    private var manualActivation = false
    private var applicationInForeground = true
    private var visibilityRevision: UInt64 = 0
    private var summary = "正在连接桌宠后台"

    private struct Configuration: Equatable {
        let enabled: Bool
        let interactive: Bool
        let lifecycle: Int
        let showInApp: Bool
        static func load() -> Configuration {
            Configuration(enabled: LPLoadEnabled(), interactive: LPLoadInteractive(), lifecycle: LPLoadLifecycle(), showInApp: LPLoadShowInApp())
        }
    }

    // 通知乱序时，较新的通知可能与在途请求指向同一状态。它只推进 visibilityRevision，
    // 不能撤销这次实际切换的补读。只有新切换或有效回执才能取代待确认的状态。
    private struct PendingVisibility {
        let revision: UInt64
        var retryAfter: TimeInterval = 0
    }
    private var pendingVisibility: PendingVisibility?

    private func refreshVisibility(now: TimeInterval = ProcessInfo.processInfo.systemUptime) async {
        // 先占用本次间隔，同一心跳的发送和应答都可能触发通知。
        pendingVisibility?.retryAfter = now + 5
        await refresh()
    }

    func retryPendingVisibility(revision: UInt64, now: TimeInterval = ProcessInfo.processInfo.systemUptime) async {
        guard started, revision == visibilityRevision, let pending = pendingVisibility, now >= pending.retryAfter,
              hostEpoch == nil, configuringEpoch == nil, !refreshing else { return }
        let value = Configuration.load()
        guard value.enabled, !value.showInApp else {
            pendingVisibility = nil
            return
        }
        await refreshVisibility(now: now)
    }

    func start() async {
        guard !started else { return }
        started = true
        pendingVisibility = PendingVisibility(revision: visibilityRevision)
        await refreshVisibility()
    }

    func setManualActivation(_ active: Bool) async {
        // 点击必须绑定点击前已读到的宿主轮次，连接失败后不自动重试该点击。
        guard let epoch = hostEpoch else {
            // 读取或配置还在进行时，不能声称已经重读成功，也不能把点击排到新宿主。
            if !refreshing, configuringEpoch == nil {
                await refresh()
            }
            if hostEpoch == nil {
                summary = "正在连接桌宠后台，连接后请再次操作本轮显示开关"
            } else {
                summary = "已重新读取桌宠后台，请再次操作本轮显示开关"
            }
            return
        }
        let value = Configuration.load()
        let requested = active && value.enabled && value.lifecycle == PetHUDLifecycleMode.manualOnly.rawValue
        await submit(value, manual: requested, epoch: epoch)
    }

    func preferencesChanged(resetManualActivation: Bool) async {
        let value = Configuration.load()
        // 首次配置在途时轮询会跳过，不能让刚保存的开关也随之丢失。
        if let epoch = configuringEpoch, hostEpoch == nil {
            await submit(value, manual: nil, epoch: epoch)
            return
        }
        guard let epoch = hostEpoch else { await refresh(); return }
        await submit(value, manual: resetManualActivation ? false : nil, epoch: epoch)
    }

    func handleAppForegroundChanged(_ inForeground: Bool, revision: UInt64) async {
        // 主线程按观察顺序编号，跨 actor 的 Task 可能倒序到达。
        guard revision > visibilityRevision else { return }
        visibilityRevision = revision
        guard applicationInForeground != inForeground else { return }
        applicationInForeground = inForeground
        guard started else { return }
        let value = Configuration.load()
        // 这些模式切换前后台不会改变展示，避免让可用的菜单与审批票据换代。
        guard value.enabled, !value.showInApp else { return }
        pendingVisibility = PendingVisibility(revision: revision)
        lastConfiguration = nil
        if let epoch = configuringEpoch ?? hostEpoch {
            await submit(value, manual: nil, epoch: epoch)
        }
        // 换轮先重读一次，短暂断线再等 800 毫秒。两次都失败时，后续回报仍可补读。
        guard pendingVisibility?.revision == revision, hostEpoch == nil, configuringEpoch == nil else { return }
        await refreshVisibility()
        guard pendingVisibility?.revision == revision, hostEpoch == nil, configuringEpoch == nil else { return }
        let failedSequence = intentSequence
        do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
        guard pendingVisibility?.revision == revision, intentSequence == failedSequence, hostEpoch == nil else { return }
        let latest = Configuration.load()
        guard latest.enabled, !latest.showInApp else { return }
        await refreshVisibility()
    }

    func refresh() async {
        // 设置页轮询不能在配置回执之前把旧状态当成确认，也不能抢先补发同一轮配置。
        guard !refreshing, configuringEpoch == nil else { return }
        refreshing = true
        let observedSequence = intentSequence
        let state: PetHUDStatus
        do {
            state = try await ApelinService.app.petHUDStatus()
        } catch {
            refreshing = false
            guard observedSequence == intentSequence else { return }
            markDisconnected("正在连接桌宠后台，窗口状态尚未核验")
            return
        }
        refreshing = false
        guard observedSequence == intentSequence else { return }
        if hostEpoch != nil, hostEpoch != state.epoch {
            // 读到新宿主就撤销旧确认。等待新回执时，偏好可更新，手动点击不能跨轮。
            markDisconnected("正在重新连接桌宠后台，窗口状态尚未核验")
        }
        let value = Configuration.load()
        if lastConfiguration != value || hostEpoch != state.epoch {
            // 新宿主只交付设置，不重新发送先前的手动点击。
            await submit(value, manual: nil, epoch: state.epoch)
        } else { accept(state) }
    }

    private func submit(_ value: Configuration, manual: Bool?, epoch: String) async {
        guard intentSequence < UInt64.max else { summary = "桌宠设置序号已用尽，请重新打开主应用"; return }
        intentSequence += 1
        let submitted = intentSequence
        configuringEpoch = epoch
        defer {
            if submitted == intentSequence { configuringEpoch = nil }
        }
        do {
            let state = try await ApelinService.app.petHUDConfigure(.init(enabled: value.enabled,
                interactive: value.interactive, lifecycle: value.lifecycle, applicationPID: getpid(),
                manualActivation: manual, intentSequence: submitted, expectedEpoch: epoch,
                showInApp: value.showInApp, applicationInForeground: applicationInForeground))
            // 旧成功与旧失败都不能覆盖后来的选择，响应也不能跨宿主轮次。
            guard submitted == intentSequence else { return }
            guard state.epoch == epoch else {
                markDisconnected("正在重新连接桌宠后台，窗口状态尚未核验")
                return
            }
            lastConfiguration = value
            accept(state)
        } catch {
            guard submitted == intentSequence else { return }
            markDisconnected("桌宠设置尚未交给后台，请重新读取后再试")
        }
    }

    private func markDisconnected(_ message: String) {
        lastConfiguration = nil
        hostEpoch = nil
        manualActivation = false
        summary = message
    }

    private func accept(_ state: PetHUDStatus) {
        pendingVisibility = nil
        hostEpoch = state.epoch
        switch state.presentation {
        case .some(.stopped): summary = String(localized: "Off")
        case .some(.starting): summary = String(localized: "Starting…")
        case .some(.stopping): summary = String(localized: "Stopping…")
        case .some(.runningInteractive) where state.windowReady: summary = String(localized: "Running · Interactive")
        case .some(.runningPassThrough) where state.windowReady: summary = String(localized: "Running · Pass-Through")
        default: summary = state.summary
        }
        manualActivation = state.manualActivation
    }

    func settingsStatus() -> (summary: String, manualActivation: Bool) { (summary, manualActivation) }
}
