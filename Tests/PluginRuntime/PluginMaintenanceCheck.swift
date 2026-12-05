import Foundation

/// 只控制测试 actor 的暂停点，不使用定时等待、原生宿主、文件或真实插件。
private actor MaintenanceGate {
    private var reached = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var observers: [CheckedContinuation<Void, Never>] = []

    func pause() async {
        reached = true
        let pending = observers
        observers.removeAll()
        for observer in pending { observer.resume() }
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitForArrival() async {
        guard !reached else { return }
        await withCheckedContinuation { observers.append($0) }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private enum MaintenanceFailure: Error, Equatable, Sendable { case busy, stop, write, read }

/// 调用生产租约模型的可控并发夹具；停止、写入和回读均为替身，不声称覆盖真实监督 actor。
/// 生产 PluginSupervisor 的先租约后 await 顺序另由源码契约检查，仍待整机并发验收。
private actor MaintenanceFixture {
    private var ledger = PluginMaintenanceLedger()
    private var events: [String] = []

    func contains(_ identifier: String) -> Bool { ledger.contains(identifier) }
    func trace() -> [String] { events }
    func competingLease(_ identifier: String) -> Bool {
        guard let ticket = ledger.begin(identifier) else { return false }
        return ledger.finish(identifier, ticket: ticket)
    }

    func transact(_ identifier: String, stop: MaintenanceGate, write: MaintenanceGate, read: MaintenanceGate,
                  failure: MaintenanceFailure? = nil) async throws {
        try Task.checkCancellation()
        guard let ticket = ledger.begin(identifier) else { throw MaintenanceFailure.busy }
        defer { ledger.finish(identifier, ticket: ticket) }
        events.append("停止")
        await stop.pause()
        if failure == .stop { throw MaintenanceFailure.stop }
        try Task.checkCancellation()
        // 模拟文件事务已经入队：之后取消不提前返回或释放租约，必须等写入及回读结束。
        events.append("写入")
        await write.pause()
        if failure == .write { throw MaintenanceFailure.write }
        events.append("回读")
        await read.pause()
        if failure == .read { throw MaintenanceFailure.read }
    }
}

// 有 Xcode 的环境直接编译生产维护模型；本机语法解析不等于已执行这些断言。
@main
struct PluginMaintenanceCheck {
    static func main() async {
        var checks = 0
        func require(_ condition: Bool, _ text: String) {
            checks += 1
            precondition(condition, text)
        }
        var ledger = PluginMaintenanceLedger()
        require(!ledger.contains("com.xyzl.one"), "初始没有维护租约")
        require(ledger.begin("") == nil, "空标识不产生租约")
        let first = ledger.begin("com.xyzl.one")!
        require(ledger.contains("com.xyzl.one"), "开始后立即阻断新启动和派发")
        require(ledger.begin("com.xyzl.one") == nil, "异步停止或提交期间不能另开维护")
        require(!ledger.finish("com.xyzl.one", ticket: UUID()), "错误票据不能释放租约")
        require(!ledger.finish("com.xyzl.other", ticket: first), "其他 ID 不能使用本票据释放")
        require(ledger.contains("com.xyzl.one"), "迟到或伪造的释放不改变状态")
        let other = ledger.begin("com.xyzl.other")!
        require(ledger.finish("com.xyzl.one", ticket: first), "明确等待停止和提交结束后释放")
        let next = ledger.begin("com.xyzl.one")!
        require(next != first, "每轮维护有新代次")
        require(!ledger.finish("com.xyzl.one", ticket: first), "旧停止回调不能清掉新维护")
        require(ledger.contains("com.xyzl.one") && ledger.contains("com.xyzl.other"), "独立 ID 不互相释放")
        require(ledger.finish("com.xyzl.other", ticket: other), "其他 ID 正常结束")
        require(ledger.finish("com.xyzl.one", ticket: next), "新一轮正常结束")
        require(!ledger.finish("com.xyzl.one", ticket: next), "重复回调无效")
        var tickets: [String: UUID] = [:]
        for number in 0 ..< 64 {
            let identifier = "com.xyzl.bound.\(number)"
            let ticket = ledger.begin(identifier)
            require(ticket != nil, "每个有界 ID 可建立租约")
            tickets[identifier] = ticket
        }
        require(ledger.begin("com.xyzl.overflow") == nil, "超过 64 个同时维护失败关闭，不清空旧租约")
        for (identifier, ticket) in tickets {
            require(ledger.contains(identifier), "超限后旧租约仍在")
            require(ledger.finish(identifier, ticket: ticket), "只释放明确当前票据")
        }
        require(ledger.begin("com.xyzl.after") != nil, "全部收尾后可明确开始新维护")

        // 每个 await 都确实暂停后再重入同一 actor，不以顺序执行代替竞态测试。
        let failures: [MaintenanceFailure?] = [nil, .stop, .write, .read]
        for failure in failures {
            let fixture = MaintenanceFixture()
            let stop = MaintenanceGate(), write = MaintenanceGate(), read = MaintenanceGate()
            let identifier = "com.xyzl.suspension"
            let transaction = Task { try await fixture.transact(identifier, stop: stop, write: write, read: read, failure: failure) }
            await stop.waitForArrival()
            require(await fixture.contains(identifier), "停止暂停期间租约已存在")
            require(await fixture.competingLease(identifier) == false, "停止暂停期间拒绝第二笔维护")
            require(await fixture.competingLease("com.xyzl.independent"), "停止一个 ID 不阻断其他 ID 的模型租约")
            await stop.release()
            if failure != .stop {
                await write.waitForArrival()
                require(await fixture.contains(identifier), "停止后到写入期间租约没有空窗")
                require(await fixture.competingLease(identifier) == false, "写入暂停期间不能竞争维护")
                await write.release()
                if failure != .write {
                    await read.waitForArrival()
                    require(await fixture.contains(identifier), "回读结束前仍保留维护租约")
                    require(await fixture.competingLease(identifier) == false, "回读暂停期间不能竞争维护")
                    await read.release()
                }
            }
            switch await transaction.result {
            case .success: require(failure == nil, "只有完整回读成功才返回成功")
            case let .failure(error): require(failure != nil && (error as? MaintenanceFailure) == failure, "停止写入或回读故障准确透传")
            }
            let expected = failure == .stop ? ["停止"] : failure == .write ? ["停止", "写入"] : ["停止", "写入", "回读"]
            require(await fixture.trace() == expected, "停止失败不落盘，写入失败不伪造回读")
            require(await fixture.contains(identifier) == false, "操作真正结束后释放租约")
            require(await fixture.competingLease(identifier), "失败或成功后只允许显式新建维护")
        }

        for stage in ["停止", "写入", "回读"] {
            let fixture = MaintenanceFixture()
            let stop = MaintenanceGate(), write = MaintenanceGate(), read = MaintenanceGate()
            let identifier = "com.xyzl.cancellation"
            let transaction = Task { try await fixture.transact(identifier, stop: stop, write: write, read: read) }
            await stop.waitForArrival()
            if stage == "停止" { transaction.cancel() }
            require(await fixture.contains(identifier), "取消前后停止未结束都保持租约")
            await stop.release()
            if stage != "停止" {
                await write.waitForArrival()
                if stage == "写入" { transaction.cancel() }
                require(await fixture.contains(identifier), "写入已入队时取消不会过早释放租约")
                require(await fixture.competingLease(identifier) == false, "写入取消时仍拒绝竞争维护")
                await write.release()
                await read.waitForArrival()
                if stage == "回读" { transaction.cancel() }
                require(await fixture.contains(identifier), "取消后继续等回读真正结束")
                require(await fixture.competingLease(identifier) == false, "回读取消时仍拒绝竞争维护")
                await read.release()
            }
            switch await transaction.result {
            case .success: require(stage != "停止", "已入队事务取消后保留实际回读结果")
            case let .failure(error): require(stage == "停止" && error is CancellationError, "停止后取消不开始写入")
            }
            require(await fixture.trace() == (stage == "停止" ? ["停止"] : ["停止", "写入", "回读"]), "取消不会伪造未发生或未回读的结果")
            require(await fixture.contains(identifier) == false, "取消的事务真正收尾后释放租约")
        }
        print("插件维护模型：\(checks) 项断言通过；暂停点为替身，不代表生产监督器或真机宿主竞态验收")
    }
}
