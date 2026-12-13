import ApelinProtocol
import Darwin
import Foundation

/// 主应用只是桌宠设置的客户端；不探测 HUD、不 spawn、不续租、不读取会话镜像。
/// 后台会话宿主是唯一监督器，关闭主应用保活不会切断后台状态发布。
actor PetHUDSupervisor {
    static let shared = PetHUDSupervisor()
    private init() {}
    private var started = false
    private var refreshing = false
    private var lastConfiguration: Configuration?
    private var hostEpoch: String?
    private var intentSequence: UInt64 = 0
    private var manualActivation = false
    private var applicationInForeground = true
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

    func start() async {
        guard !started else { return }
        started = true
        await refresh()
    }

    func setManualActivation(_ active: Bool) async {
        // 点击必须绑定点击前已读到的宿主轮次，连接失败后不自动重试该点击。
        guard let epoch = hostEpoch else {
            await refresh()
            summary = "已重新读取桌宠后台，请再次操作本轮显示开关"
            return
        }
        let value = Configuration.load()
        let requested = active && value.enabled && value.lifecycle == PetHUDLifecycleMode.manualOnly.rawValue
        await submit(value, manual: requested, epoch: epoch)
    }

    func preferencesChanged(resetManualActivation: Bool) async {
        let value = Configuration.load()
        guard let epoch = hostEpoch else { await refresh(); return }
        await submit(value, manual: resetManualActivation ? false : nil, epoch: epoch)
    }

    func handleAppForegroundChanged(_ inForeground: Bool) async {
        applicationInForeground = inForeground
        lastConfiguration = nil
        await preferencesChanged(resetManualActivation: false)
    }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let observedSequence = intentSequence
        do {
            let state = try await ApelinService.app.petHUDStatus()
            guard observedSequence == intentSequence else { return }
            let value = Configuration.load()
            if lastConfiguration != value || hostEpoch != state.epoch {
                // 新宿主只交付设置，不重新发送先前的手动点击。
                await submit(value, manual: nil, epoch: state.epoch)
            } else { accept(state) }
        } catch {
            guard observedSequence == intentSequence else { return }
            lastConfiguration = nil
            hostEpoch = nil
            manualActivation = false
            summary = "正在连接桌宠后台，窗口状态尚未核验"
        }
    }

    private func submit(_ value: Configuration, manual: Bool?, epoch: String) async {
        guard intentSequence < UInt64.max else { summary = "桌宠设置序号已用尽，请重新打开主应用"; return }
        intentSequence += 1
        let submitted = intentSequence
        do {
            let state = try await ApelinService.app.petHUDConfigure(.init(enabled: value.enabled,
                interactive: value.interactive, lifecycle: value.lifecycle, applicationPID: getpid(),
                manualActivation: manual, intentSequence: submitted, expectedEpoch: epoch,
                showInApp: value.showInApp, applicationInForeground: applicationInForeground))
            // 旧成功与旧失败都不能覆盖后来的选择，响应也不能跨宿主轮次。
            guard submitted == intentSequence, state.epoch == epoch else { return }
            lastConfiguration = value
            accept(state)
        } catch {
            guard submitted == intentSequence else { return }
            lastConfiguration = nil
            hostEpoch = nil
            manualActivation = false
            summary = "桌宠设置尚未交给后台，请重新读取后再试"
        }
    }

    private func accept(_ state: PetHUDStatus) {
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
