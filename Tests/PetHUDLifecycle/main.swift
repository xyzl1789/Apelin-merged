import Foundation

private var assertions = 0
private func require(_ value: @autoclosure () -> Bool, _ message: String) {
    assertions += 1
    precondition(value(), message)
}

private func identity(pid: Int32 = 700, seconds: UInt64 = 1234, role: AppProcessRole) -> AppProcessIdentity {
    AppProcessIdentity(pid: pid, startedAtSeconds: seconds, startedAtMicroseconds: 123, role: role)!
}

private func target(interactive: Bool = true) -> PetHUDLifecycle.Target {
    PetHUDIntent(enabled: true, interactive: interactive).target(activeWorkCount: 0, mainApp: nil, manualActivation: false)!
}

private func start(_ value: PetHUDLifecycle.Effect?) -> (UUID, PetHUDLifecycle.Target) {
    guard case let .start(ticket, target) = value else { preconditionFailure("应当只发出一条启动操作") }
    return (ticket, target)
}

private func stop(_ value: PetHUDLifecycle.Effect?) -> (UUID, AppProcessIdentity) {
    guard case let .stop(ticket, process) = value else { preconditionFailure("应当只停止已绑定的桌宠实例") }
    return (ticket, process)
}

private func checkRoleIsolation() {
    let nonce = UUID()
    require(AppProcessRole.resolve(arguments: ["app"]) == .application, "普通冷启动应是应用角色")
    require(AppProcessRole.resolve(arguments: ["app", "--console", "script"]) == .application, "保留原有非角色启动参数")
    require(AppProcessRole.resolve(arguments: ["app", "--plugin-host"]) == .pluginHost, "插件宿主必须独立于 UI")
    for interactive in [true, false] {
        let flag = interactive ? "--pet-hud-touch" : "--pet-hud"
        let role = AppProcessRole.resolve(arguments: ["app", flag, "--pet-instance", nonce.uuidString])
        require(role == .petHUD(interactive: interactive, instance: nonce), "桌宠模式和实例 ID 必须逐项匹配")
        require(!role.allowsUIApplicationMain, "桌宠绝不能执行主应用冷启动")
    }
    for arguments in [
        [],
        [""],
        ["app", "bad\u{0}"],
        ["app", "--pet-hud"],
        ["app", "--pet-hud", "--pet-hud-touch"],
        ["app", "--pet-hud", "--plugin-host"],
        ["app", "--pet-hud-touch", "--pet-instance", "bad"],
        ["app", "--pet-hud-unknown"],
        ["app", "--pet-instance", nonce.uuidString],
        ["app", "--plugin-host=1"],
        ["app", "--pet-hud", "--pet-instance", nonce.uuidString, "--console"]
    ] {
        let role = AppProcessRole.resolve(arguments: arguments)
        require(role == .invalid && !role.allowsUIApplicationMain, "未知、重复和混合角色不能回退到主应用")
    }
    require(AppProcessIdentity(pid: 0, startedAtSeconds: 123, startedAtMicroseconds: 0, role: .application) == nil, "不能接受 PID 0")
    require(AppProcessIdentity(pid: 1, startedAtSeconds: 123, startedAtMicroseconds: 0, role: .application) == nil, "不能接受 PID 1")
    require(AppProcessIdentity(pid: 7, startedAtSeconds: 0, startedAtMicroseconds: 0, role: .application) == nil, "必须读取启动时间")
    require(AppProcessIdentity(pid: 7, startedAtSeconds: 123, startedAtMicroseconds: 1_000_000, role: .application) == nil, "微秒字段必须有效")
}

private func checkMasterSwitchAndOwner() {
    for mode in PetHUDLifecycleMode.allCases {
        var intent = PetHUDIntent()
        intent.lifecycle = mode
        require(intent.target(activeWorkCount: 3, mainApp: identity(role: .application), manualActivation: true) == nil, "任何生命周期都不能越过默认关闭的总开关")
    }
    var intent = PetHUDIntent(enabled: true)
    intent.lifecycle = .activeTasksOnly
    require(intent.target(activeWorkCount: 0, mainApp: nil, manualActivation: false) == nil, "空闲任务模式不能启动")
    require(intent.target(activeWorkCount: -1, mainApp: nil, manualActivation: false) == nil, "非法任务数不能启动")
    require(intent.target(activeWorkCount: 1, mainApp: nil, manualActivation: false) != nil, "启用后有任务才启动")
    intent.lifecycle = .manualOnly
    require(intent.target(activeWorkCount: 1, mainApp: nil, manualActivation: false) == nil, "磁盘偏好不是新的手工点击")
    require(intent.target(activeWorkCount: 0, mainApp: nil, manualActivation: true) != nil, "明确手工激活可启动")
    intent.lifecycle = .exitWithApp
    let app = identity(role: .application)
    let hud = identity(role: .petHUD(interactive: true, instance: UUID()))
    require(intent.target(activeWorkCount: 1, mainApp: nil, manualActivation: true) == nil, "不能猜测主应用仍存在")
    require(intent.target(activeWorkCount: 1, mainApp: hud, manualActivation: true) == nil, "同一路径的桌宠不能冒充主应用")
    require(intent.target(activeWorkCount: 1, mainApp: identity(role: .pluginHost), manualActivation: true) == nil, "插件宿主不能冒充主应用")
    require(intent.target(activeWorkCount: 1, mainApp: app, manualActivation: false)?.owner == app, "随应用退出必须绑定主应用的完整身份")
    require(app != identity(seconds: 1235, role: .application), "PID 相同但启动时间不同就是新进程")
}

private func checkDisableWhileStarting() {
    var model = PetHUDLifecycle()
    let (ticket, desired) = start(model.request(target()))
    require(model.request(desired) == nil, "同一期望不重复启动")
    require(model.request(nil) == nil, "启动未回收前不发出并行停止")
    let process = identity(role: .petHUD(interactive: true, instance: ticket))
    let result = model.didStart(ticket: ticket, process: process)
    require(result.accepted, "接纳已创建实例以便精确回收")
    let (stopTicket, stopped) = stop(result.next)
    require(stopped == process && model.desired == nil, "关闭后旧启动回调只能导向停止，不能重新开启")
    require(model.didStop(ticket: stopTicket, process: process).next == nil && model.running == nil, "停止完成后保持关闭")
    require(!model.didStart(ticket: ticket, process: process).accepted, "重复启动回调不能复活已停止实例")
}

private func checkWrongIdentityAndRapidSwitches() {
    var model = PetHUDLifecycle()
    let (ticket, _) = start(model.request(target()))
    let process = identity(role: .petHUD(interactive: true, instance: ticket))
    require(!model.didStart(ticket: UUID(), process: process).accepted, "错误票据不能修改状态")
    require(!model.didStart(ticket: ticket, process: identity(role: .application)).accepted, "主应用绝不能成为桌宠停止目标")
    require(!model.didStart(ticket: ticket, process: identity(role: .petHUD(interactive: true, instance: UUID()))).accepted, "实例 ID 必须匹配")
    require(!model.didStart(ticket: ticket, process: identity(role: .petHUD(interactive: false, instance: ticket))).accepted, "交互模式必须匹配")
    require(model.didStart(ticket: ticket, process: process).accepted, "核对后接纳真实桌宠")
    let (stopTicket, old) = stop(model.request(target(interactive: false)))
    require(old == process, "切换模式先停旧实例")
    require(model.request(target()) == nil, "停止期间只更新最新期望")
    let reusedPID = identity(seconds: 9999, role: process.role)
    require(!model.didStop(ticket: stopTicket, process: reusedPID).accepted, "PID 重用不能完成停止")
    require(!model.didExit(reusedPID), "旧身份退出回调不能清空另一个实例")
    let result = model.didStop(ticket: stopTicket, process: process)
    let (newTicket, newTarget) = start(result.next)
    require(newTarget.interactive, "旧停止回调必须服从最后一次选择")
    require(newTicket != ticket, "每次重新启动分配新实例")
    require(!model.didStop(ticket: stopTicket, process: process).accepted, "重复旧停止回调不能覆盖新启动")
    require(!model.didFail(ticket: ticket, message: "旧错误"), "旧失败回调不能覆盖新启动")
}

private func checkPassThroughHandoff() {
    var model = PetHUDLifecycle()
    let (interactiveTicket, interactiveTarget) = start(model.request(target(interactive: true)))
    require(interactiveTarget.interactive, "穿透切换从真实交互 HUD 开始")
    let interactive = identity(role: .petHUD(interactive: true, instance: interactiveTicket))
    require(model.didStart(ticket: interactiveTicket, process: interactive).accepted, "确认原交互 HUD 已就绪")

    let (stopTicket, stopped) = stop(model.request(target(interactive: false)))
    require(stopped == interactive && model.running == interactive, "被动替换前必须绑定并停止原交互实例")
    require(model.request(target(interactive: false)) == nil, "旧实例未退出时不得并行创建被动实例")

    let stoppedResult = model.didStop(ticket: stopTicket, process: interactive)
    let (passiveTicket, passiveTarget) = start(stoppedResult.next)
    require(!passiveTarget.interactive && passiveTicket != interactiveTicket, "只在旧实例退出确认后启动新被动角色")
    let passive = identity(role: .petHUD(interactive: false, instance: passiveTicket))
    require(model.didStart(ticket: passiveTicket, process: passive).accepted && model.running == passive,
            "以新实例票据确认被动 HUD 就绪才完成切换")
}

private func checkFailuresAndCrashBudgetBoundary() {
    var model = PetHUDLifecycle()
    let (ticket, _) = start(model.request(target()))
    require(model.didFail(ticket: ticket, message: "启动失败"), "记录当前操作失败")
    require(model.pending == nil && model.running == nil && model.failure == "启动失败", "失败不伪造运行状态，也不立刻重试")
    let (retry, _) = start(model.request(target()))
    let process = identity(role: .petHUD(interactive: true, instance: retry))
    _ = model.didStart(ticket: retry, process: process)
    let (stopTicket, _) = stop(model.request(nil))
    require(model.didFail(ticket: stopTicket, message: "停止失败"), "记录停止失败")
    require(model.running == process, "未证明退出时必须仍保留运行身份")
    let (stopAgain, _) = stop(model.request(nil))
    require(stopAgain != stopTicket, "显式重试使用新票据")
    require(model.didExit(process), "只接纳完整匹配的内核退出事件")
    require(model.pending == nil && model.running == nil, "退出释放本次停止，不自动创建新实例")
}

private func checkRecoveredInstanceAndBudget() {
    let process = identity(role: .petHUD(interactive: true, instance: UUID()))
    var model = PetHUDLifecycle()
    require(!model.recover(identity(role: .application)), "主应用不能恢复成桌宠")
    require(!model.recover(identity(role: .pluginHost)), "插件宿主不能恢复成桌宠")
    require(model.recover(process), "只在执行器核验真实窗口就绪后恢复现有实例")
    require(!model.recover(process), "恢复不能覆盖已有运行身份")
    require(model.request(target()) == nil, "同一独立模式不会因主应用重开而无故重启")
    let (ticket, stopped) = stop(model.request(nil))
    require(stopped == process, "关闭总开关只停止恢复的精确实例")
    require(!model.recover(process), "停止中不能再次恢复或覆盖代次")
    _ = model.didStop(ticket: ticket, process: process)
    let (pending, _) = start(model.request(target()))
    require(!model.recover(process), "启动中不能把别的就绪实例塞进状态机")
    _ = model.didFail(ticket: pending, message: "测试回收")

    var budget = PetHUDRetryBudget()
    require(!budget.take(at: .nan) && !budget.take(at: .infinity), "非法时钟不能消耗或绕过预算")
    require(!budget.take(at: -1), "负时钟拒绝")
    require(budget.take(at: 0), "首次显式启用允许一次尝试")
    require(!budget.take(at: 0) && !budget.take(at: 4.9), "重复回调与五秒内重试被节流")
    require(budget.take(at: 5) && budget.take(at: 10), "严格间隔后的第二、三次尝试")
    require(!budget.take(at: 15) && !budget.take(at: 59.9), "一分钟内最多三次")
    require(!budget.take(at: 20), "时钟回退不能清空窗口")
    require(budget.take(at: 60), "只有最老尝试真正离开窗口才释放一个名额")
    require(!budget.take(at: 60), "释放后也不能同刻重复尝试")
}

private func checkIntentOrder() {
    require(PetHUDChildExit.preferencesDisabled(waitStatus: 69 << 8), "只识别正常退出的偏好关闭状态")
    for status: Int32 in [0, 9, 69, -1, 70 << 8, (69 << 8) | 0x80] {
        require(!PetHUDChildExit.preferencesDisabled(waitStatus: status), "普通退出、信号、其他失败和异常状态不能冒充关闭偏好")
    }
    var order = PetHUDIntentOrder()
    let app = identity(role: .application)
    let replacement = identity(seconds: 1235, role: .application)
    require(!order.accept(sequence: 0, source: app, replacing: nil, previousHasExited: true), "零序号不是新意图")
    require(!order.accept(sequence: 1, source: identity(role: .pluginHost), replacing: nil, previousHasExited: true), "插件不能提交桌宠设置")
    require(!order.accept(sequence: 1, source: identity(role: .petHUD(interactive: true, instance: UUID())), replacing: nil, previousHasExited: true), "HUD 不能提交设置")
    require(order.accept(sequence: 2, source: app, replacing: nil, previousHasExited: true), "接纳认证后的首个来源")
    require(!order.accept(sequence: 1, source: app, replacing: app, previousHasExited: false), "迟到旧选择不能覆盖新选择")
    require(!order.accept(sequence: 2, source: app, replacing: app, previousHasExited: false), "重复请求不重放手动点击")
    require(order.accept(sequence: 3, source: app, replacing: nil, previousHasExited: false), "同一实例并发取证的旧 nil 快照不丢弃较新选择")
    require(!order.accept(sequence: 99, source: replacement, replacing: app, previousHasExited: false), "没有原实例退出证据不能交接来源")
    require(order.accept(sequence: 1, source: replacement, replacing: app, previousHasExited: true), "新应用完整身份可在退出确认后独立编号")
    require(!order.accept(sequence: 100, source: app, replacing: app, previousHasExited: true), "await 前读取的旧来源不能越过已完成交接")
    require(order.application == replacement && order.sequence == 1, "被拒请求不修改接纳状态")
    require(order.accept(sequence: UInt64.max, source: replacement, replacing: replacement, previousHasExited: false), "最大序号本身仍有效")
    require(!order.accept(sequence: 1, source: replacement, replacing: replacement, previousHasExited: false), "序号耗尽后不得回绕")
}

checkRoleIsolation()
checkIntentOrder()
checkMasterSwitchAndOwner()
checkDisableWhileStarting()
checkWrongIdentityAndRapidSwitches()
checkPassThroughHandoff()
checkFailuresAndCrashBudgetBoundary()
checkRecoveredInstanceAndBudget()
print("桌宠角色与生命周期纯模型回归通过：\(assertions) 项断言；未启动真实桌宠或主应用。")
