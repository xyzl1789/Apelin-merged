import Foundation

/// 桌宠只决定自己的存活，不修改主应用的后台运行、通知或实时活动配置。
enum PetHUDLifecycleMode: Int, Codable, CaseIterable, Sendable {
    case independent = 0
    case exitWithApp = 1
    case activeTasksOnly = 2
    case manualOnly = 3
}

/// 仅本次可信 HUD 启动可回报的默认关闭状态；不是 socket 命令或权限凭证。
/// waitpid 必须先确认确实回收本次子进程，旧启动的回报还须由监督器按配置代次拒绝。
enum PetHUDChildExit {
    static let preferencesDisabledCode: Int32 = 69
    static func preferencesDisabled(waitStatus: Int32) -> Bool {
        waitStatus == (preferencesDisabledCode << 8)
    }
}

/// 默认总开关关闭。任务数、生命周期模式和历史偏好都不能越过这一层。
struct PetHUDIntent: Equatable, Sendable {
    var enabled = false
    var interactive = true
    var lifecycle: PetHUDLifecycleMode = .independent

    func target(
        activeWorkCount: Int,
        mainApp: AppProcessIdentity?,
        manualActivation: Bool
    ) -> PetHUDLifecycle.Target? {
        guard enabled else { return nil }
        switch lifecycle {
        case .independent:
            return .init(interactive: interactive, owner: nil)
        case .exitWithApp:
            guard let mainApp, mainApp.role == .application else { return nil }
            return .init(interactive: interactive, owner: mainApp)
        case .activeTasksOnly:
            guard activeWorkCount > 0 else { return nil }
            return .init(interactive: interactive, owner: nil)
        case .manualOnly:
            // 手动激活是本轮运行期状态，不能从磁盘 enabled 反推出一次点击。
            guard manualActivation else { return nil }
            return .init(interactive: interactive, owner: nil)
        }
    }
}

/// 启停执行器共用的串行状态机，不持有进程权限、不发信号、不写用户偏好。
/// 新选择只更新期望状态；旧异步操作必须回收后才能发出下一条操作，不能并行起两只桌宠。
/// 一个运行期由一个所有者持有本值；调用方仍须串行调用，并独立执行内核身份检查、超时与重试节流。
struct PetHUDLifecycle: Sendable {
    struct Target: Equatable, Sendable {
        let interactive: Bool
        /// 仅 exitWithApp 持有真实主应用身份，不把同路径的 HUD 或插件宿主当作主应用。
        let owner: AppProcessIdentity?

        fileprivate init(interactive: Bool, owner: AppProcessIdentity?) {
            self.interactive = interactive
            self.owner = owner
        }
    }

    enum Effect: Equatable, Sendable {
        /// ticket 同时作为 --pet-instance 参数；不是进程权限或信任凭证。
        case start(ticket: UUID, target: Target)
        /// 停止前须重新读取完整身份并比对；禁止按进程名、包名或可执行路径批量终止。
        case stop(ticket: UUID, process: AppProcessIdentity)

        var ticket: UUID {
            switch self {
            case let .start(ticket, _), let .stop(ticket, _): return ticket
            }
        }
    }

    struct Completion: Equatable, Sendable {
        let accepted: Bool
        let next: Effect?
        static let ignored = Completion(accepted: false, next: nil)
    }

    private(set) var desired: Target?
    private(set) var pending: Effect?
    private(set) var running: AppProcessIdentity?
    private(set) var failure: String?
    private var runningTarget: Target?

    /// 主应用重新打开后只能从已认证的窗口就绪应答恢复；不读取磁盘 PID。
    /// 旧实例的退出绑定未知时保守按独立实例恢复，exitWithApp 会先停止再绑定当前应用。
    @discardableResult
    mutating func recover(_ process: AppProcessIdentity) -> Bool {
        guard pending == nil, running == nil, case let .petHUD(interactive, _) = process.role else { return false }
        running = process
        runningTarget = Target(interactive: interactive, owner: nil)
        return true
    }

    /// 不丢弃已经发出的操作；它完成后会根据最新 desired 生成后续停止或重启。
    mutating func request(_ target: Target?) -> Effect? {
        desired = target
        return nextEffect()
    }

    /// 执行器只在核对真实角色、启动时间和本次实例 ID，并收到窗口就绪回报后调用。
    /// 若启动中用户已关闭桌宠，接纳的子进程立即进入 stop，而不是把开关改回开启。
    mutating func didStart(ticket: UUID, process: AppProcessIdentity) -> Completion {
        guard case let .start(expected, target) = pending, expected == ticket,
              process.role == .petHUD(interactive: target.interactive, instance: ticket)
        else { return .ignored }
        pending = nil
        running = process
        runningTarget = target
        failure = nil
        return Completion(accepted: true, next: nextEffect())
    }

    /// 只有确认这一个进程身份已退出才能回报成功；发出 stop 或暂时连不上不算已停止。
    mutating func didStop(ticket: UUID, process: AppProcessIdentity) -> Completion {
        guard case let .stop(expected, held) = pending,
              expected == ticket, held == process, running == process
        else { return .ignored }
        pending = nil
        running = nil
        runningTarget = nil
        failure = nil
        return Completion(accepted: true, next: nextEffect())
    }

    /// 失败只记录，不在同一回调里无界重启。执行器核对并回收自己创建的子进程后才能调用；
    /// 重试由后续显式 request 触发，监督器负责节流。停止失败不假装进程已消失。
    @discardableResult
    mutating func didFail(ticket: UUID, message: String) -> Bool {
        guard pending?.ticket == ticket else { return false }
        pending = nil
        failure = message
        return true
    }

    /// 内核退出事件必须携带原完整身份；旧 PID 的回调不能清空新实例。
    /// 不在崩溃回调直接重启，由监督器按用户期望和重试预算再次 request。
    @discardableResult
    mutating func didExit(_ process: AppProcessIdentity) -> Bool {
        guard running == process else { return false }
        if case let .stop(_, held) = pending, held == process { pending = nil }
        running = nil
        runningTarget = nil
        failure = nil
        return true
    }

    private mutating func nextEffect() -> Effect? {
        guard pending == nil else { return nil }
        if let running {
            guard desired != runningTarget else { return nil }
            let effect = Effect.stop(ticket: UUID(), process: running)
            pending = effect
            return effect
        }
        guard let desired else { return nil }
        let effect = Effect.start(ticket: UUID(), target: desired)
        pending = effect
        return effect
    }
}
