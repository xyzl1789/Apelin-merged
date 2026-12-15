import ApelinCore
import ApelinProtocol
import Foundation
import os.log

extension Notification.Name {
    /// 签到状态变了：设置入口与签到页一起更新。
    static let checkInChanged = Notification.Name("wiki.qaq.apelin.checkInChanged")
}

/// 只保存脱敏结果；平台、账号槽位分别索引，自动签到按当天已尝试的账号记录。
@MainActor
final class CheckInStore {
    static let shared = CheckInStore()

    private enum Key {
        static let automatic = "checkin.auto"
        static let automaticDay = "checkin.auto.day"
        static let automaticAccounts = "checkin.auto.accounts"
        static let raccoonAttempts = "checkin.auto.raccoonAttempts"
        static let log = "checkin.log"
        static let invalidBefore = "checkin.invalidBefore"
    }

    private let defaults: UserDefaults
    private let service: ApelinService
    private let refreshBalances: @MainActor ([CheckInResult]) async -> Void
    private var storedResults: [CheckInResult] = []
    private var preservedLog = PreservedList<CheckInResult>()
    @objc private dynamic var logWritable = true
    private var accountChanges: [CheckInTarget: UInt64] = [:]
    // 仅本次跳转有效。打开失败时用 id 撤销，避免旧回调取消下一次跳转。
    private var pendingClaim: (id: UUID, target: CheckInTarget, change: UInt64)?
    @objc private dynamic var accountListGeneration = UUID()
    @objc private dynamic var requestInFlight = false
    @objc private dynamic var automaticInFlight = false
    @objc private dynamic var claimReturnInFlight = false
    private(set) var accounts: [AgentAccount] = []
    @objc private(set) dynamic var accountListLoaded = false
    private(set) var runningTargets: Set<CheckInTarget> = []
    @objc private(set) dynamic var lastRequestFailed = false
    private static let maxLog = 50

    init(defaults: UserDefaults = .standard, service: ApelinService = .app,
         refreshBalances: (@MainActor ([CheckInResult]) async -> Void)? = nil) {
        self.defaults = defaults
        self.service = service
        self.refreshBalances = refreshBalances ?? { await ProviderBalanceStore.shared.refreshAfterCheckIn($0) }
        if let data = defaults.data(forKey: Key.log) {
            do { preservedLog = try JSONDecoder().decode(PreservedList<CheckInResult>.self, from: data) }
            catch { logWritable = false }
        }
        for entry in logEntries where !storedResults.contains(where: { $0.target == entry.target }) {
            storedResults.append(entry)
        }
    }

    @objc dynamic var automaticEnabled: Bool {
        get { defaults.bool(forKey: Key.automatic) }
        set {
            let wasEnabled = automaticEnabled
            defaults.set(newValue, forKey: Key.automatic)
            if newValue && !wasEnabled {
                defaults.removeObject(forKey: Key.automaticDay)
                defaults.removeObject(forKey: Key.automaticAccounts)
                defaults.removeObject(forKey: Key.raccoonAttempts)
            }
            publish()
        }
    }

    var results: [CheckInResult] {
        guard accountListLoaded else { return [] }
        let now = Date()
        return storedResults.filter { $0.isCurrentDay(at: now) && accepts($0) }
    }
    var logEntries: [CheckInResult] { preservedLog.items.sorted { $0.updatedAt > $1.updatedAt } }
    @objc dynamic var isRunning: Bool { requestInFlight }
    @objc dynamic var doneCount: Int { results.filter(\.isDone).count }

    func targets(for platform: CheckInPlatform) -> [CheckInTarget] {
        let ids = accounts.filter { $0.provider == platform.provider && $0.signedIn }
            .map { $0.storeID ?? platform.accountID }
        return (ids.isEmpty ? [platform.accountID] : ids).map { CheckInTarget(platform: platform, accountID: $0) }
    }

    func account(for target: CheckInTarget) -> AgentAccount? {
        accounts.first { $0.provider == target.platform.provider && ($0.storeID ?? target.platform.accountID) == target.accountID }
    }

    func result(for target: CheckInTarget) -> CheckInResult? { results.first { $0.target == target } }

    /// 只有完整账号列表能移除已退出的当前结果；列表请求失败不能清空状态。
    @discardableResult
    func loadAccounts() async -> Bool {
        let generation = accountListGeneration
        do {
            let response = try await service.agentAccountList(onlyExtraModels: true)
            guard generation == accountListGeneration else { return false }
            accounts = response.accounts.filter { account in
                CheckInPlatform.allCases.contains { $0.provider == account.provider }
            }
            accountListLoaded = true
            storedResults.removeAll { !accepts($0) }
            publish()
            return true
        } catch { return false }
    }

    /// 签到页加载账号；这里不触发签到或领取。
    @objc dynamic func reloadAccounts() {
        Task { [weak self] in
            guard let self else { return }
            _ = await loadAccounts()
        }
    }

    /// 登录、换号或退出都仅作废该槽位，历史保留；登录回调本身绝不领取奖励。
    func configurationChanged(provider: AgentProvider, accountID: String?) {
        guard let platform = CheckInPlatform.allCases.first(where: { $0.provider == provider }) else { return }
        let target = CheckInTarget(platform: platform, accountID: accountID)
        accountChanges[target, default: 0] &+= 1
        accountListGeneration = UUID()
        storedResults.removeAll { $0.target == target }
        var invalidBefore = defaults.dictionary(forKey: Key.invalidBefore) ?? [:]
        invalidBefore[target.accountID] = Date().timeIntervalSince1970
        defaults.set(invalidBefore, forKey: Key.invalidBefore)
        var attempted = defaults.stringArray(forKey: Key.automaticAccounts) ?? []
        attempted.removeAll { $0 == target.accountID }
        defaults.set(attempted, forKey: Key.automaticAccounts)
        var raccoonAttempts = defaults.dictionary(forKey: Key.raccoonAttempts) ?? [:]
        raccoonAttempts.removeValue(forKey: target.accountID)
        defaults.set(raccoonAttempts, forKey: Key.raccoonAttempts)
        publish()
    }

    /// 在打开固定官网之前锁定账号；只保存目标，不携带授权或浏览器会话。
    func beginWebsiteClaim(for target: CheckInTarget) -> UUID? {
        guard target.platform == .raccoon, !isRunning, !claimReturnInFlight, pendingClaim == nil,
              account(for: target)?.signedIn == true, result(for: target)?.outcome == .claimable else { return nil }
        let id = UUID()
        pendingClaim = (id, target, accountChanges[target, default: 0])
        return id
    }

    @objc dynamic func cancelWebsiteClaim(_ id: UUID) {
        if pendingClaim?.id == id { pendingClaim = nil }
    }

    /// 官网回跳优先于日常自动签到；即使关闭自动签到，也只强制复查原账号一次。
    @objc dynamic func enteredForeground() {
        guard let pending = pendingClaim else {
            if !claimReturnInFlight { automaticRunIfNeeded() }
            return
        }
        guard !claimReturnInFlight else { return }
        claimReturnInFlight = true
        Task { [weak self] in
            guard let self else { return }
            defer {
                if pendingClaim?.id == pending.id { pendingClaim = nil }
                claimReturnInFlight = false
            }
            guard accountChanges[pending.target, default: 0] == pending.change,
                  await loadAccounts(), !isRunning,
                  accountChanges[pending.target, default: 0] == pending.change,
                  account(for: pending.target)?.signedIn == true else { return }
            await refresh(platforms: [.raccoon], force: true, accountIDs: [pending.target.accountID])
        }
    }

    private func accepts(_ result: CheckInResult) -> Bool {
        if let cutoff = defaults.dictionary(forKey: Key.invalidBefore)?[result.target.accountID] as? Double,
           result.updatedAt.timeIntervalSince1970 <= cutoff { return false }
        guard let account = account(for: result.target) else { return false }
        return account.signedIn || result.outcome == .notSignedIn
    }

    private func isCurrent(_ result: CheckInResult, changes: [CheckInTarget: UInt64]) -> Bool {
        accountChanges[result.target, default: 0] == changes[result.target, default: 0] && accepts(result)
            && (result.platform != .raccoon || result.isCurrentDay())
    }

    private func appendLog(_ results: [CheckInResult]) {
        for result in results {
            if let index = preservedLog.items.firstIndex(where: { $0.target == result.target && $0.updatedAt == result.updatedAt }) {
                preservedLog.items[index] = result
            } else { preservedLog.items.append(result) }
        }
        preservedLog.items.sort { $0.updatedAt > $1.updatedAt }
        if preservedLog.items.count > Self.maxLog { preservedLog.items = Array(preservedLog.items.prefix(Self.maxLog)) }
        guard logWritable, let data = try? JSONEncoder().encode(preservedLog) else { return }
        defaults.set(data, forKey: Key.log)
    }

    /// 串行更新；任何 await 期间退出或重登的账号都不能写入当前结果或历史。
    @discardableResult
    func refresh(platforms: [CheckInPlatform] = [], force: Bool = false, accountIDs: [String]? = nil) async -> [CheckInResult] {
        guard !isRunning else { return [] }
        requestInFlight = true
        lastRequestFailed = false
        let changes = accountChanges
        defer {
            requestInFlight = false
            runningTargets.removeAll()
            publish()
        }
        publish()
        guard await loadAccounts() else { lastRequestFailed = true; return [] }
        runningTargets = Set(CheckInPlatform.allCases.filter { platforms.isEmpty || platforms.contains($0) }
            .flatMap { targets(for: $0) }.filter { accountIDs == nil || accountIDs!.contains($0.accountID) })
        publish()
        do {
            let response = try await service.agentCheckIn(platforms: platforms, force: force, accountIDs: accountIDs)
            guard await loadAccounts() else { lastRequestFailed = true; return [] }
            var fresh = response.results.filter { runningTargets.contains($0.target) && isCurrent($0, changes: changes) }
            await refreshBalances(fresh)
            fresh.removeAll { !isCurrent($0, changes: changes) }
            for result in fresh {
                storedResults.removeAll { $0.target == result.target }
                storedResults.append(result)
            }
            appendLog(fresh)
            return fresh
        } catch {
            lastRequestFailed = true
            Logger(subsystem: "wiki.qaq.apelin", category: "CheckIn").error("签到请求未能完成")
            return []
        }
    }

    /// 每天每账号只自动尝试一次；同日新添加的账号仍可补签，失败留给手动重试。
    @objc dynamic func automaticRunIfNeeded() {
        guard automaticEnabled, !automaticInFlight, pendingClaim == nil, !claimReturnInFlight else { return }
        automaticInFlight = true
        Task { [weak self] in
            guard let self else { return }
            defer { automaticInFlight = false }
            guard !isRunning, await loadAccounts(), automaticEnabled, !isRunning,
                  pendingClaim == nil, !claimReturnInFlight else { return }
            let today = Self.dayKey()
            let attempted: Set<String>
            if defaults.string(forKey: Key.automaticDay) == today {
                // 旧版本只记了日期：沿用首账号的已尝试记录，附加账号不继承。
                attempted = Set(defaults.stringArray(forKey: Key.automaticAccounts) ?? CheckInPlatform.allCases.map(\.accountID))
            } else { attempted = [] }
            let now = Date()
            var raccoonAttempts = defaults.dictionary(forKey: Key.raccoonAttempts) ?? [:]
            let targets = CheckInPlatform.allCases.flatMap { self.targets(for: $0) }.filter { target in
                guard account(for: target)?.signedIn == true else { return false }
                if target.platform == .raccoon {
                    guard let stamp = raccoonAttempts[target.accountID] as? Double else { return true }
                    return !CheckInPlatform.raccoon.checkInCalendar.isDate(Date(timeIntervalSince1970: stamp), inSameDayAs: now)
                }
                return !attempted.contains(target.accountID)
            }
            guard !targets.isEmpty else { return }
            for target in targets where target.platform == .raccoon {
                raccoonAttempts[target.accountID] = now.timeIntervalSince1970
            }
            defaults.set(raccoonAttempts, forKey: Key.raccoonAttempts)
            defaults.set(today, forKey: Key.automaticDay)
            let otherIDs = targets.filter { $0.platform != .raccoon }.map(\.accountID)
            defaults.set(Array(attempted.union(otherIDs)).sorted(), forKey: Key.automaticAccounts)
            await refresh(force: false, accountIDs: targets.map(\.accountID))
        }
    }

    @objc private dynamic func publish() {
        NotificationCenter.default.post(name: .checkInChanged, object: nil)
    }

    @objc private dynamic static func dayKey(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar.current
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
