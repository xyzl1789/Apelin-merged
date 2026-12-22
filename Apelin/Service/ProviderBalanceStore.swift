import ApelinCore
import ApelinProtocol
import Foundation
import os.log

extension Notification.Name {
    static let providerBalancesChanged = Notification.Name("wiki.qaq.apelin.providerBalancesChanged")
}

/// 胶囊、原余额卡片及账号额度页共用新线路；磁盘只保存脱敏快照与账号/池绑定。
@MainActor
final class ProviderBalanceStore {
    static let shared = ProviderBalanceStore()
    private static let autoInterval: TimeInterval = 5 * 60
    private let logger = Logger(subsystem: "wiki.qaq.apelin", category: "Balance")
    private var records = PreservedList<AgentQuotaDisplayRecord>()
    private var writable = true
    private var generation = UUID()
    private struct Binding: Hashable, Sendable {
        let provider: AgentProvider
        let id: String
    }
    private var bindings: [Binding: String] = [:]
    private var batch: (id: UUID, token: UUID, manual: Bool, work: Task<[AgentQuotaSnapshot], Error>)?
    // 编辑只占用首屏加载阶段。已发出的请求继续执行，后续批量请求等编辑让出位置。
    private var editingLoads = Set<UUID>()
    private var waitingBatches: [UUID: CheckedContinuation<Void, Never>] = [:]

    func beginEditingLoad() -> UUID {
        let id = UUID()
        editingLoads.insert(id)
        return id
    }

    func endEditingLoad(_ id: UUID) {
        guard editingLoads.remove(id) != nil, editingLoads.isEmpty else { return }
        let waiting = waitingBatches
        waitingBatches.removeAll()
        for continuation in waiting.values { continuation.resume() }
    }

    private func yieldToEditor() async throws {
        while !editingLoads.isEmpty {
            try Task.checkCancellation()
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { waitingBatches[id] = $0 }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.waitingBatches.removeValue(forKey: id)?.resume()
                }
            }
        }
        try Task.checkCancellation()
    }

    /// 尝试时间只用于自动查询限频，绝不用于显示「更新时间」。
    private var lastAttempt: Date?
    private let folder: DataFolder
    private let service: ApelinService
    private var file: URL { folder.root.appendingPathComponent("QuotaDisplay.json") }

    init(folder: DataFolder = .app, service: ApelinService = .app) {
        self.folder = folder
        self.service = service
        do {
            let data = try Data(contentsOf: file)
            do {
                records = try JSONCoding.decode(PreservedList<AgentQuotaDisplayRecord>.self, from: data)
            } catch {
                writable = UnreadableFile.setAside(file) != nil
            }
        } catch {
            let missing = (error as NSError).domain == NSCocoaErrorDomain
                && (error as NSError).code == NSFileReadNoSuchFileError
            writable = missing
        }
        for record in records.items {
            bindings[key(record.provider, record.accountID)] = record.poolID
        }
    }

    var balances: [ProviderBalance] { records.items.flatMap(\.balances) }
    var quotas: [AgentQuotaSnapshot] { records.items.map(\.snapshot) }

    func stale() -> Bool {
        guard let lastAttempt else { return true }
        return Date().timeIntervalSince(lastAttempt) >= Self.autoInterval
    }

    private func key(_ provider: AgentProvider, _ accountID: String) -> Binding {
        Binding(provider: provider, id: accountID)
    }

    private func binding(_ account: AgentAccount) -> Binding {
        key(account.provider, account.storeID ?? account.provider.rawValue)
    }

    /// 兼容旧后台忽略筛选条件的情况，绝不把局部结果当作全量账号表。
    private func checkedAccounts(_ scope: Set<Binding>, token: UUID) async throws -> [AgentAccount] {
        let response = try await service.agentAccountList(onlyExtraModels: true, bindingIDs: scope.map(\.id).sorted())
        try Task.checkCancellation()
        guard token == generation else { throw CancellationError() }
        let accounts = response.accounts.filter { $0.signedIn && $0.poolID != nil && scope.contains(binding($0)) }
        var next = bindings
        for identity in scope { next.removeValue(forKey: identity) }
        for account in accounts { next[binding(account)] = account.poolID }
        if bindings != next {
            bindings = next
            generation = UUID()
            lastAttempt = nil
            let count = records.items.count
            records.items.removeAll { record in
                let identity = Binding(provider: record.provider, id: record.accountID)
                return scope.contains(identity) && next[identity] != record.poolID
            }
            if count != records.items.count { publish() }
        }
        return accounts
    }

    // 列表刚完成的完整校验只交给接下来的一批；不保留模型目录，也不从磁盘恢复时效。
    private var recentList: (token: UUID, at: ContinuousClock.Instant, accounts: [AgentAccount])?

    /// 仅接受完整账号列表作清理依据；网络失败、额度空返回不是账号退出。
    func reconcile(accounts: [AgentAccount]) {
        applyFullList(accounts)
        let lightweight = accounts.compactMap { account -> AgentAccount? in
            guard account.signedIn, let pool = account.poolID else { return nil }
            return AgentAccount(provider: account.provider, method: account.method, signedIn: true,
                                poolID: pool, storeID: account.storeID)
        }
        recentList = (generation, .now, lightweight)
    }

    private func applyFullList(_ accounts: [AgentAccount]) {
        let signedIn = accounts.filter { $0.signedIn && $0.poolID != nil }
        let next = Dictionary(signedIn.map {
            (key($0.provider, $0.storeID ?? $0.provider.rawValue), $0.poolID!)
        }, uniquingKeysWith: { _, latest in latest })
        if next != bindings {
            generation = UUID()
            bindings = next
            lastAttempt = nil
        }
        let previous = records.items
        records.items.removeAll { record in !signedIn.contains(where: record.matches) }
        if previous != records.items { publish() }
    }

    /// 配置保存成功先使旧请求失效；是否换池由完整账号列表决定，同池重登保留有效数字。
    func configurationChanged() {
        generation = UUID()
        lastAttempt = nil
    }

    /// 退出成功时撤销对应绑定，同时作废所有等待中的旧回包。
    func invalidate(provider: AgentProvider, accountID: String?) {
        let id = accountID ?? provider.rawValue
        generation = UUID()
        bindings.removeValue(forKey: key(provider, id))
        records.items.removeAll { $0.provider == provider && $0.accountID == id }
        lastAttempt = nil
        publish()
    }

    /// 所有入口都走这里；请求前后核对账号绑定，换池、退出期间的结果不得落盘。
    @discardableResult
    func loadQuotas(provider: AgentProvider? = nil, accountID: String? = nil, manual: Bool = false) async throws -> [AgentQuotaSnapshot] {
        let started = generation
        if let provider, let accountID {
            let target = key(provider, accountID)
            do {
                guard let account = try await checkedAccounts([target], token: started).first else {
                    throw CancellationError()
                }
                try await refreshPool(account, manual: manual, token: generation)
                return quotas
            } catch {
                if started == generation, !(error is CancellationError) {
                    markStale(provider: provider, accountID: accountID)
                }
                throw error
            }
        }
        // 只允许带供应商的账号定向查询，避免参数不完整时意外扩大刷新范围。
        guard accountID == nil else { throw ApelinError(.badRequest, "查询指定账号的额度时必须提供服务商。") }
        if provider == nil {
            if let batch, batch.token == generation, batch.manual || !manual {
                return try await batch.work.value
            }
            batch?.work.cancel()
            let id = UUID()
            let work = Task(priority: TaskPriority.utility) { [self] in
                try await refreshBatch(provider: nil, manual: manual, started: started, id: id)
            }
            batch = (id, started, manual, work)
            defer { if batch?.id == id { batch = nil } }
            return try await work.value
        }
        return try await refreshBatch(provider: provider, manual: manual, started: started, id: nil)
    }

    private func refreshBatch(provider: AgentProvider?, manual: Bool, started: UUID, id: UUID?) async throws -> [AgentQuotaSnapshot] {
        try await yieldToEditor()
        guard generation == started else { throw CancellationError() }
        lastAttempt = Date()
        let accounts: [AgentAccount]
        let candidate = recentList
        recentList = nil
        if let candidate, candidate.token == started, candidate.at.duration(to: .now) < .seconds(60) {
            accounts = candidate.accounts
        } else {
            do { accounts = try await service.agentAccountList(onlyExtraModels: true).accounts }
            catch {
                if !Task.isCancelled, generation == started, !(error is CancellationError) {
                    markStale(provider: provider, accountID: nil)
                }
                throw error
            }
            try Task.checkCancellation()
            guard generation == started else { throw CancellationError() }
            applyFullList(accounts)
        }
        let token = generation
        if let id, batch?.id == id { batch?.token = token }
        lastAttempt = Date()
        var seen = Set<String>()
        let targets = accounts.filter { account in
            guard account.signedIn, let pool = account.poolID,
                  provider == nil || account.provider == provider else { return false }
            return seen.insert(pool).inserted
        }
        // 每次只补一个空位，不等最慢的账号，也不把所有请求同时塞进凭据进程。
        defer { if pendingPublish != nil { publish() } }
        let failure = await withTaskGroup(of: Result<Void, Error>.self) { group -> Error? in
            var firstError: Error?
            var active = 0
            for account in targets {
                if active == 4 {
                    if case let .failure(error)? = await group.next(), firstError == nil { firstError = error }
                    active -= 1
                }
                guard generation == token, !Task.isCancelled else { group.cancelAll(); break }
                group.addTask(priority: .utility) { [self] in
                    await self.refreshBatchMember(account, manual: manual, token: token)
                }
                active += 1
            }
            for await result in group {
                if case let .failure(error) = result, firstError == nil { firstError = error }
            }
            return firstError
        }
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
        if let failure { throw failure }
        return quotas
    }

    private func refreshBatchMember(_ account: AgentAccount, manual: Bool, token: UUID) async -> Result<Void, Error> {
        do {
            try await yieldToEditor()
            try await refreshPool(account, manual: manual, token: token, incremental: true)
            return .success(())
        } catch {
            if generation == token, !(error is CancellationError), let pool = account.poolID {
                for index in records.items.indices where records.items[index].poolID == pool { markStale(at: index) }
                publishSoon()
            }
            return .failure(error)
        }
    }

    /// 只向目标账号发起网络查询。回包前重读该池的已知绑定，任何换池或退出都拒收旧值。
    private func refreshPool(_ account: AgentAccount, manual: Bool, token: UUID, incremental: Bool = false) async throws {
        let target = binding(account)
        guard let pool = account.poolID, generation == token, bindings[target] == pool else {
            throw CancellationError()
        }
        let scope = Set(bindings.keys.filter { bindings[$0] == pool })
        let response = try await service.agentProviderQuota(
            provider: target.provider, mode: manual ? .manualRefresh : .attentionGated,
            foreground: true, force: manual, accountID: target.id
        )
        try Task.checkCancellation()
        if incremental { try await yieldToEditor() }
        guard generation == token else { throw CancellationError() }
        let latest = try await checkedAccounts(scope, token: token)
        guard generation == token else { throw CancellationError() }
        let snapshot = response.quotas.first { $0.poolID == pool && $0.provider == target.provider }
        for member in latest where member.poolID == pool {
            let index = records.items.firstIndex { $0.matches(member) }
            if var next = snapshot {
                next.provider = member.provider
                next.accountLabel = member.account
                if let index { records.items[index].merge(next) }
                else {
                    if !AgentQuotaDisplayRecord.hasFigures(next) { next.updatedAt = nil }
                    let id = binding(member).id
                    records.items.append(AgentQuotaDisplayRecord(accountID: id, snapshot: next))
                }
            } else if let index {
                markStale(at: index)
            }
        }
        if incremental { publishSoon() } else { publish() }
    }

    /// 内存按完成顺序更新；在短时间内到达的多条结果只触发一次写盘和页面通知。
    private var pendingPublish: Task<Void, Never>?
    private func publishSoon() {
        guard pendingPublish == nil else { return }
        pendingPublish = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            self?.publish()
        }
    }

    private func markStale(provider: AgentProvider?, accountID: String?) {
        for index in records.items.indices where
            (provider == nil || records.items[index].provider == provider)
                && (accountID == nil || records.items[index].accountID == accountID)
        { markStale(at: index) }
        publish()
    }

    private func markStale(at index: Int) {
        records.items[index].snapshot.status = .error
        records.items[index].snapshot.errorSummary = "刷新失败，保留上次数据"
    }

    /// 后台已作废并刷新这些实际账号的额度；取消旧回包后，发布同一份快照给所有现有入口。
    func refreshAfterCheckIn(_ results: [CheckInResult]) async {
        let targets = Set(results.filter(\.shouldRefreshQuota).map(\.target))
        guard !targets.isEmpty else { return }
        generation = UUID()
        batch?.work.cancel()
        batch = nil
        lastAttempt = nil
        for target in targets {
            let provider = target.platform.provider
            markStale(provider: provider, accountID: target.accountID)
            do { _ = try await loadQuotas(provider: provider, accountID: target.accountID) }
            catch { /* 保留上次数字，失效账号或失败请求不借用其它账号余额。 */ }
        }
    }

    @discardableResult
    func refresh(force: Bool = false) async -> [ProviderBalance] {
        do { _ = try await loadQuotas(manual: force) }
        catch { /* 失败不清数字，成功时间保持不变。 */ }
        return balances
    }

    private func publish() {
        pendingPublish?.cancel()
        pendingPublish = nil
        if writable {
            do {
                try folder.makeLevels(to: folder.root)
                var saved = records
                // 错误文本和账单链接只用于当前页面，不在客户端二次持久化。
                for index in saved.items.indices {
                    saved.items[index].snapshot.errorSummary = nil
                    saved.items[index].snapshot.billingURL = nil
                }
                try JSONCoding.encoder(pretty: true).encode(saved).write(to: file, options: .atomic)
            } catch {
                logger.error("额度缓存未能保存，内存数据仍保留")
            }
        }
        NotificationCenter.default.post(name: .providerBalancesChanged, object: nil)
    }

    /// 无账号标识的旧会话只取首账号；不同账号或不同池绝不借用。
    func current(for provider: AgentProvider?, accountID: String? = nil) -> ProviderBalance? {
        guard let provider else { return nil }
        let candidates = balances.filter {
            $0.provider == provider && (accountID?.isEmpty == false
                ? $0.accountID == accountID : !$0.accountID.contains(AgentAccountID.separator))
        }
        return candidates.first(where: \.isMonetary) ?? candidates.first
    }
}
