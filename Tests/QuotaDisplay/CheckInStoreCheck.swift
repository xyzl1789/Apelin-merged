import ApelinCore
import ApelinProtocol
import Foundation

extension ApelinService {
    static var app: ApelinService { fatalError("签到测试必须注入假服务") }
}

/// 编译前台状态时不链接真实余额单例，注入闭包应阻止这一入口被调用。
@MainActor
final class ProviderBalanceStore {
    static let shared = ProviderBalanceStore()
    func refreshAfterCheckIn(_ results: [CheckInResult]) async { preconditionFailure("测试不能访问真实余额缓存") }
}

private actor CheckInTransport: ApelinTransport {
    var accounts: [AgentAccount] = []
    var requests: [AgentCheckInRequest] = []
    var held = false
    var pending: [CheckedContinuation<Void, Never>] = []
    var failedIDs: Set<String> = []
    var listFails = false
    var outcomes: [String: CheckInOutcome] = [:]

    func configure(accounts: [AgentAccount], held: Bool = false, failedIDs: Set<String> = [], listFails: Bool = false,
                   outcomes: [String: CheckInOutcome] = [:]) {
        self.accounts = accounts
        self.held = held
        self.failedIDs = failedIDs
        self.listFails = listFails
        self.outcomes = outcomes
    }
    func resume() {
        held = false
        let values = pending
        pending = []
        for value in values { value.resume() }
    }
    func call(_ request: WireRequest, descriptors: [OwnedDescriptor]) async throws -> (WireReply, [OwnedDescriptor]) {
        switch request.operation {
        case .agentAccountList:
            if listFails { throw CocoaError(.fileReadUnknown) }
            return (.success(request.requestID, AgentAccountListResponse(accounts: accounts)), [])
        case .agentCheckIn:
            let query = try request.decode(AgentCheckInRequest.self)
            requests.append(query)
            let captured = accounts
            if held { await withCheckedContinuation { pending.append($0) } }
            let results = captured.compactMap { account -> CheckInResult? in
                guard let platform = CheckInPlatform.allCases.first(where: { $0.provider == account.provider }) else { return nil }
                let id = account.storeID ?? platform.accountID
                guard query.platforms.isEmpty || query.platforms.contains(platform),
                      query.accountIDs == nil || query.accountIDs!.contains(id) else { return nil }
                return CheckInResult(platform: platform, outcome: failedIDs.contains(id) ? .failed : (outcomes[id] ?? .nothingToDo),
                    reason: failedIDs.contains(id) ? .network : nil, accountID: id)
            }
            return (.success(request.requestID, AgentCheckInResponse(results: results)), [])
        default: preconditionFailure("签到测试不允许调用其他后台操作")
        }
    }
}

@main
struct CheckInStoreCheck {
    @MainActor
    static func main() async throws {
        let suite = "checkin-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = CheckInTransport()
        let service = ApelinService(transport: transport)
        let first = account("trae")
        let second = account("trae#2")
        let third = account("trae#3")
        await transport.configure(accounts: [first, second])
        let store = CheckInStore(defaults: defaults, service: service, refreshBalances: { _ in })
        _ = await store.refresh(force: true)
        precondition(store.results.count == 2 && store.logEntries.count == 2)
        precondition(store.targets(for: .traeCN).map(\.accountID) == ["trae", "trae#2"])
        precondition(store.result(for: CheckInTarget(platform: .traeCN, accountID: "trae#2"))?.outcome == .nothingToDo)

        // 单行请求只携带目标账号，不能重试同平台所有账号。
        _ = await store.refresh(platforms: [.traeCN], force: true, accountIDs: ["trae#2"])
        let single = await transport.requests.last
        precondition(single?.accountIDs == ["trae#2"] && single?.platforms == [.traeCN])
        precondition(store.results.count == 2)

        // 旧日志无账号字段仅属于首账号，并且不生成第二账号的结果。
        try defaults.set(JSONEncoder().encode([CheckInResult(platform: .traeCN, outcome: .alreadyClaimed)]), forKey: "checkin.log")
        let restored = CheckInStore(defaults: defaults, service: service, refreshBalances: { _ in })
        let restoredAccounts = await restored.loadAccounts()
        precondition(restoredAccounts)
        precondition(restored.results.count == 1 && restored.results.first?.target.accountID == "trae")
        precondition(restored.result(for: CheckInTarget(platform: .traeCN, accountID: "trae#2")) == nil)

        // 退出期间回包不能写入结果或历史；重启也不能从历史复活当前状态。
        let before = await transport.requests.count
        await transport.configure(accounts: [first, second], held: true)
        let late = Task { await store.refresh(platforms: [.traeCN], force: true, accountIDs: ["trae#2"]) }
        try await waitForRequest(after: before, store: store, transport: transport)
        store.configurationChanged(provider: .trae, accountID: "trae#2")
        let historyBefore = store.logEntries.count
        await transport.configure(accounts: [first])
        await transport.resume()
        let lateResults = await late.value
        precondition(lateResults.isEmpty)
        precondition(store.results.allSatisfy { $0.target.accountID != "trae#2" })
        precondition(store.logEntries.count == historyBefore)
        await transport.configure(accounts: [first, second])
        let afterExit = CheckInStore(defaults: defaults, service: service, refreshBalances: { _ in })
        let afterExitAccounts = await afterExit.loadAccounts()
        precondition(afterExitAccounts)
        precondition(afterExit.result(for: CheckInTarget(platform: .traeCN, accountID: "trae#2")) == nil)

        // 一个账号失败时，另一个账号的独立结果保留。
        await transport.configure(accounts: [first, second], failedIDs: ["trae#2"])
        _ = await store.refresh(force: true)
        precondition(store.result(for: CheckInTarget(platform: .traeCN))?.outcome == .nothingToDo)
        precondition(store.result(for: CheckInTarget(platform: .traeCN, accountID: "trae#2"))?.reason == .network)

        // 同一天新增账号补签一次；已尝试的失败账号不会自动循环重试。
        store.automaticEnabled = true
        let unrelated = AgentAccount(provider: .deepSeek, method: .apiKey, signedIn: true,
            poolID: "oauth:deepseek-api-key", storeID: "deepseek-api-key")
        await transport.configure(accounts: [first, second, unrelated])
        var count = await transport.requests.count
        store.automaticRunIfNeeded()
        try await waitForRequest(after: count, store: store, transport: transport)
        let automatic = await transport.requests.last
        precondition(Set(automatic?.accountIDs ?? []) == Set(["trae", "trae#2"]), "自动签到不能携带其他服务商账号")
        count = await transport.requests.count
        store.automaticRunIfNeeded()
        try await Task.sleep(nanoseconds: 30_000_000)
        do {
            let actualCount = await transport.requests.count
            precondition(actualCount == count)
        }
        await transport.configure(accounts: [first, second, third], failedIDs: ["trae#3"])
        store.automaticRunIfNeeded()
        try await waitForRequest(after: count, store: store, transport: transport)
        let added = await transport.requests.last
        precondition(added?.accountIDs == ["trae#3"] && added?.force == false)
        count = await transport.requests.count
        store.automaticRunIfNeeded()
        try await Task.sleep(nanoseconds: 30_000_000)
        do {
            let actualCount = await transport.requests.count
            precondition(actualCount == count)
        }

        // 旧版只保存当天日期：首账号视为已尝试，但新账号必须仍有一次补签机会。
        let formatter = DateFormatter()
        formatter.calendar = Calendar.current
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        defaults.set(formatter.string(from: Date()), forKey: "checkin.auto.day")
        defaults.removeObject(forKey: "checkin.auto.accounts")
        await transport.configure(accounts: [first, second])
        let migratedAutomatic = CheckInStore(defaults: defaults, service: service, refreshBalances: { _ in })
        count = await transport.requests.count
        migratedAutomatic.automaticRunIfNeeded()
        try await waitForRequest(after: count, store: migratedAutomatic, transport: transport)
        let migratedRequest = await transport.requests.last
        precondition(migratedRequest?.accountIDs == ["trae#2"])

        // 列表网络失败不能把之前的账号结果清空，也不能误记一次签到。
        let saved = store.results
        await transport.configure(accounts: [], listFails: true)
        let loaded = await store.loadAccounts()
        precondition(!loaded)
        precondition(store.results == saved)
        try await checkHistory(service: service, transport: transport)
        print("通过：签到前台多账号、旧日志、定向请求、退出迟到回包、60 条历史与退役平台隔离")
    }

    @MainActor
    private static func checkHistory(service: ApelinService, transport: CheckInTransport) async throws {
        let suite = "checkin-history-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let history = (0..<65).map { index in
            CheckInResult(platform: .traeCN, outcome: .alreadyClaimed,
                updatedAt: now.addingTimeInterval(-Double(index + 1)), accountID: "trae")
        }
        var raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(history)) as! [[String: Any]]
        raw.append(["platform": "raccoon", "outcome": "claimable", "updatedAt": 0])
        defaults.set(try JSONSerialization.data(withJSONObject: raw), forKey: "checkin.log")
        let retired = AgentAccount(provider: .raccoon, method: .browser, signedIn: true,
            poolID: "oauth:raccoon", storeID: "raccoon")
        await transport.configure(accounts: [account("trae"), retired])
        let store = CheckInStore(defaults: defaults, service: service, refreshBalances: { _ in })
        precondition(CheckInStore.maxLog == 60)
        precondition(store.logEntries == Array(history.prefix(60)), "最近记录只显示最新 60 条")
        _ = await store.refresh(force: true)
        precondition(store.accounts.map(\.provider) == [.trae], "小浣熊模型账号不能出现在签到账号中")
        precondition(store.logEntries.count == 60)
        precondition(store.logEntries.dropFirst() == history.prefix(59))
        let saved = try JSONDecoder().decode(PreservedList<CheckInResult>.self,
            from: defaults.data(forKey: "checkin.log")!)
        precondition(saved.items.count == 60 && saved.unreadable.count == 1,
            "保存最新 60 条时仍须保留旧小浣熊原始记录")
        let restored = CheckInStore(defaults: defaults, service: service, refreshBalances: { _ in })
        precondition(restored.logEntries == store.logEntries)
        store.automaticEnabled = true
        let before = await transport.requests.count
        store.automaticRunIfNeeded()
        try await waitForRequest(after: before, store: store, transport: transport)
        let automatic = await transport.requests.last
        precondition(automatic?.accountIDs == ["trae"], "自动签到不能请求小浣熊账号")
    }

    private static func account(_ id: String) -> AgentAccount {
        AgentAccount(provider: .trae, method: .browser, signedIn: true, poolID: "oauth:\(id)", storeID: id)
    }
    @MainActor
    private static func waitForRequest(after count: Int, store: CheckInStore, transport: CheckInTransport) async throws {
        for _ in 0..<2_000 {
            if await transport.requests.count > count {
                let paused = await transport.pending.count > 0
                if paused || !store.isRunning {
                    // 等待 automaticInFlight 的 defer 也有机会退出。
                    await Task.yield()
                    return
                }
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw CocoaError(.coderInvalidValue)
    }
}
