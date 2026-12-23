import ApelinAgent
import ApelinCore
import ApelinProtocol
import Dispatch
import Foundation
import KWWKAI
import os

/// Where a sign-in's events go: the host's task, as `WorkerContext` sends
/// them. A test records them instead.
public struct SignInReporter: Sendable {
    public var emit: @Sendable (TaskID, String, ApelinCore.JSONValue?) -> Void
    public var finish: @Sendable (TaskID, TaskState, String?) -> Void

    public init(
        emit: @escaping @Sendable (TaskID, String, ApelinCore.JSONValue?) -> Void,
        finish: @escaping @Sendable (TaskID, TaskState, String?) -> Void,
    ) {
        self.emit = emit
        self.finish = finish
    }

    public init(context: WorkerContext) {
        self.init(
            emit: { context.emit($0, $1, $2) },
            finish: { context.finish($0, $1, message: $2) },
        )
    }
}

/// apelin-agent's accounts: the `credential-import` instance signs in,
/// lists and signs out here, against the keychain the sessions read.
///
/// A sign-in is kwwk's own flow (`SignInLogin`), run in this process with
/// callbacks that turn what the user must see into task events — a device
/// code, a page to open, the fields of a key — and nothing else. What comes
/// back from the provider, and what the user types, goes into the store and
/// is never emitted or logged. Only the app's explicit configuration editor
/// can read a saved API key back through `apiConfiguration`. One sign-in runs at a time: a new
/// one ends the old one `cancelled` first, so a loopback port is free again.
public actor AccountDesk {
    private let store: any CredentialSource
    private let login: SignInLogin
    private let listener: OAuthLoopbackFactory
    private let timeoutSeconds: Double
    private let verifyKey: @Sendable (AgentProvider, OAuthCredentials, String?) async throws -> Void
    private let quotaTransport: any QuotaHTTPTransport
    private let checkInOperation: @Sendable (CheckInPlatform, OAuthCredentials?) async -> CheckInResult
    private let qoderCheckInRefresh: @Sendable (CheckInPlatform, OAuthCredentials) async throws -> OAuthCredentials
    /// 明确重登时递增，和退出代次一起挡住旧签到；普通令牌刷新不影响它。
    private var checkInAccountChanges: [String: UInt64] = [:]
    private var quotaCoordinators: [URL: QuotaCoordinator] = [:]
    private var keyVerification: (run: SignInRun, task: Task<Void, Error>)?
    private var running: SignInRun?
    /// 退出先递增代次；网络返回后只接受同一代账号的结果。
    private var accountGenerations: [String: UInt64] = [:]
    private var signingOut: Set<String> = []
    /// 同账号写入串行；退出等待已开始的钥匙串写入完成后再删除。
    private var credentialWrites: [String: (id: UUID, task: Task<Void, Error>)] = [:]
    /// One balance lookup at a time: a second caller joins the request the
    /// first one started, rather than asking every provider twice.
    private var balanceInFlight: Task<AgentProviderBalancesResponse, Error>?
    /// 本进程已检查过退役服务商的登录凭据。
    private var retiredSignInsLookedFor = false
    /// 相同签到请求合并；不同账号或 force 语义不同的请求排队，不能借用别人的回包。
    private var checkInInFlight: (id: UUID, platforms: Set<CheckInPlatform>, accountIDs: Set<String>?,
                                  force: Bool, home: URL, task: Task<AgentCheckInResponse, Error>)?

    public init(
        store: any CredentialSource,
        login: @escaping SignInLogin = KWWKSignIn.login,
        listener: @escaping OAuthLoopbackFactory = AccountDesk.nioListener,
        timeoutSeconds: Double = Double(AgentSignInRequest.timeoutSeconds),
        verifyKey: @escaping @Sendable (AgentProvider, OAuthCredentials, String?) async throws -> Void = ProviderKeyVerification.verify,
        quotaTransport: any QuotaHTTPTransport = URLSessionQuotaTransport.shared,
        checkInOperation: (@Sendable (CheckInPlatform, OAuthCredentials?) async -> CheckInResult)? = nil,
        qoderCheckInRefresh: (@Sendable (CheckInPlatform, OAuthCredentials) async throws -> OAuthCredentials)? = nil,
    ) {
        self.store = store
        self.login = login
        self.listener = listener
        self.timeoutSeconds = timeoutSeconds
        self.verifyKey = verifyKey
        self.quotaTransport = quotaTransport
        self.checkInOperation = checkInOperation ?? { await CheckInService.checkOne($0, credentials: $1) }
        self.qoderCheckInRefresh = qoderCheckInRefresh ?? { try await QoderCheckIn.refresh($0, credentials: $1) }
    }

    /// 删除应用已不再提供的服务商凭据。
    /// 删除失败时在下一次账号列表请求中重试；日志只记录存储 ID，不记录凭据内容。
    func forgetRetiredSignIns() async {
        guard !retiredSignInsLookedFor else { return }
        retiredSignInsLookedFor = true
        let stored = Set(await store.providerIds())
        var allRemoved = true
        for retired in AgentProvider.retired {
            let ids = ([retired.storeID] + (2 ... AccountIDs.maximum).map { AgentAccountID.extra(retired.storeID, $0) })
                .filter { stored.contains($0) }
            for id in ids {
                do {
                    try await store.remove(id)
                    Self.log.warning("已移除退役服务商的登录凭据 \(id, privacy: .public)")
                } catch {
                    allRemoved = false
                    Self.log.error("无法移除退役服务商的登录凭据 \(id, privacy: .public)")
                }
            }
        }
        if !allRemoved { retiredSignInsLookedFor = false }
    }

    /// kwwk's NIO listener with Apelin's own pages.
    public static let nioListener: OAuthLoopbackFactory = { host, port, path in
        try OAuthCallbackServer(
            port: port,
            path: path,
            successHTML: PasteableLoopback.successPage,
            errorHTML: PasteableLoopback.errorPage,
            redirectHost: host,
            surfacesProviderErrors: true,
        )
    }

    // MARK: - Accounts

    /// Says in the device log what an account list cost, per account and in
    /// all. Store ids, counts and milliseconds only: never a credential, never
    /// an endpoint's key.
    private static let log = Logger(subsystem: "wiki.qaq.apelin", category: "Accounts")

    /// Whole milliseconds since a `DispatchTime.now().uptimeNanoseconds` stamp.
    static func milliseconds(since start: UInt64) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000)
    }

    /// 只读取已知服务商下的规范账号，跳过模型目录、占位行和全量钥匙串枚举。
    /// 不存在与读取错误分开处理：后者不能作为清理缓存的依据。
    public func quotaBindings(for ids: Set<String>) async throws -> AgentAccountListResponse {
        var accounts: [AgentAccount] = []
        let generations = accountGenerations
        for listed in AgentProvider.signInOrder {
            for provider in Self.listed(listed, stored: ids) {
                for id in Self.accountIDs(of: provider, stored: ids) {
                    guard let credentials = try await store.credentials(for: id) else { continue }
                    let pool = QuotaPoolIdentity.poolID(
                        provider: provider, storeID: id, credentials: credentials,
                        usesAPIKey: ProviderModels.usesAPIKey(provider, credentials: credentials),
                    )
                    var account = AgentAccount(provider: provider, method: provider.signInMethod,
                                               signedIn: true, poolID: pool, storeID: id)
                    account.account = Self.accountLabel(provider, credentials)
                    accounts.append(account)
                }
            }
        }
        guard ids.allSatisfy({ isCurrent($0, generation: generations[$0, default: 0]) }) else {
            throw CancellationError()
        }
        return AgentAccountListResponse(accounts: accounts)
    }

    /// Every provider, in kwwk's order.
    ///
    /// `onlyExtraModels` is a narrower list for a picker: each signed-in
    /// account answers with the models it was asked for and nothing else, so
    /// the composer does not carry every provider's whole catalogue. What it
    /// was asked for is what it answers — the app's own list is where a live
    /// provider's models come from (WorkBuddy's config, a relay's endpoint),
    /// and those include models no bundled catalog names — so nothing is cut
    /// against a catalog here, and an account asked for no model carries none
    /// and reads no catalog at all: its levels, tiers and capabilities are
    /// trimmed to the models it names, not left holding the whole catalogue's.
    /// Absent or false keeps the whole list, exactly as before, which is what
    /// Settings and onboarding draw.
    public func list(
        extraModels: [String: [String]] = [:],
        onlyExtraModels: Bool = false,
    ) async -> AgentAccountListResponse {
        let started = DispatchTime.now().uptimeNanoseconds
        await forgetRetiredSignIns()
        let stored = Set(await store.providerIds())
        var accounts: [AgentAccount] = []
        accounts.reserveCapacity(AgentProvider.signInOrder.count)
        for listed in AgentProvider.signInOrder {
            for provider in Self.listed(listed, stored: stored) {
                let others = Array(provider.signInMethods.dropFirst())
                let ids = Self.accountIDs(of: provider, stored: stored)
                guard !ids.isEmpty else {
                    accounts.append(AgentAccount(
                        provider: provider,
                        method: provider.signInMethod,
                        alternativeMethods: others.isEmpty ? nil : others,
                        signedIn: false,
                        storeID: provider.storeID,
                    ))
                    continue
                }
                // 每份凭据各占一行，无法解码的条目仍可在设置中退出。
                for id in ids {
                    let requested = extraModels[id] ?? (id == provider.storeID ? extraModels[provider.rawValue] : nil) ?? []
                    let accountStarted = DispatchTime.now().uptimeNanoseconds
                    var account = AgentAccount(
                        provider: provider,
                        method: provider.signInMethod,
                        alternativeMethods: others.isEmpty ? nil : others,
                        signedIn: true,
                        storeID: id,
                    )
                    if let credentials = try? await store.credentials(for: id) {
                        account.account = Self.accountLabel(provider, credentials)
                        account.expiresAt = Self.lapses(credentials)
                        let models = onlyExtraModels
                            ? Self.narrowed(requested)
                            : Self.widened(requested, provider: provider, credentials: credentials, storeID: id)
                        account.models = models
                        // 窄列表未指定模型时不读目录，指定时也只携带这些模型的字段。
                        if !models.isEmpty || !onlyExtraModels {
                            if let site = WorkBuddySite.site(id: provider.storeID) {
                                _ = await WorkBuddyModelCache.shared.load(site: site, credentials: credentials, storeID: id)
                            }
                            let facts = ProviderModels.catalogFacts(provider, credentials: credentials, models: models, storeID: id)
                            let tiers = facts.serviceTiers
                            if onlyExtraModels {
                                let asked = Set(models)
                                account.reasoningEfforts = facts.reasoningEfforts.filter { asked.contains($0.key) }
                                account.serviceTiers = tiers.filter { asked.contains($0.key) }
                                account.capabilities = facts.capabilities
                            } else {
                                account.reasoningEfforts = facts.reasoningEfforts
                                account.serviceTiers = tiers
                                account.capabilities = facts.capabilities
                            }
                        }
                        let usesAPIKey = ProviderModels.usesAPIKey(provider, credentials: credentials)
                        account.usesAPIKey = usesAPIKey ? true : nil
                        if provider.kind == .openAICompatible {
                            account.isAzureEndpoint = ProviderRegistration.extra(AgentSignInField.azure.rawValue, in: credentials) == "true"
                        }
                        account.poolID = QuotaPoolIdentity.poolID(
                            provider: provider, storeID: id,
                            credentials: credentials, usesAPIKey: usesAPIKey,
                        )
                    }
                    accounts.append(account)
                    Self.log.notice(
                        "已列出 \(id, privacy: .public)，耗时 \(Self.milliseconds(since: accountStarted), privacy: .public) 毫秒：\(account.models?.count ?? 0, privacy: .public) 个模型，目录 \(account.capabilities == nil ? 0 : 1, privacy: .public)",
                    )
                }
            }
        }
        Self.log.notice(
            "listed \(accounts.count, privacy: .public) providers in \(Self.milliseconds(since: started), privacy: .public) ms, \(onlyExtraModels ? "named" : "all", privacy: .public) models",
        )
        return AgentAccountListResponse(accounts: accounts)
    }

    /// What the list shows for `provider`: itself, and for the
    /// OpenAI-compatible login every endpoint signed in to, in number
    /// order, then one more that is not, so there is always one to add
    /// (#60). The one to add is the first endpoint while that is free,
    /// else the lowest number no endpoint has.
    static func listed(_ provider: AgentProvider, stored: Set<String>) -> [AgentProvider] {
        guard provider == .openAICompatible else { return [provider] }
        let bases = Set(stored.map(AccountIDs.base(of:)))
        let numbers = Set(bases.compactMap(CredentialProviderID.endpointNumber)).sorted()
        var endpoints = numbers.map(AgentProvider.openAICompatibleEndpoint)
        if bases.contains(provider.storeID) {
            endpoints.insert(provider, at: 0)
            if let free = AgentProvider.endpointNumbers.first(where: { !numbers.contains($0) }) {
                endpoints.append(.openAICompatibleEndpoint(free))
            }
        } else {
            endpoints.append(provider)
        }
        return endpoints
    }

    /// 验证账号属于该服务商且格式规范，验证前不触碰凭据。
    static func validatedAccountID(_ requested: String?, for provider: AgentProvider) throws -> String {
        let id = AccountIDs.resolved(requested, for: provider)
        guard requested != "", AccountIDs.belongs(id, to: provider) else {
            throw ApelinError(.badRequest, "账号标识无效或不属于所选服务商。")
        }
        return id
    }

    /// 首账号在前，附加账号按数字排序；不把未知存储条目归给别的服务商。
    static func accountIDs(of provider: AgentProvider, stored: Set<String>) -> [String] {
        ([provider.storeID] + (2 ... AccountIDs.maximum).map { AccountIDs.extra(provider, $0) })
            .filter { stored.contains($0) }
    }

    /// The whole list with the caller's own models added: what every account
    /// list answered before there was a narrower one.
    static func widened(
        _ extraModels: [String],
        provider: AgentProvider,
        credentials: OAuthCredentials,
        storeID: String? = nil,
    ) -> [String] {
        var models = ProviderModels.list(provider, credentials: credentials, storeID: storeID)
        var known = Set(models)
        for id in extraModels where known.insert(id).inserted {
            models.append(id)
        }
        return models
    }

    /// Only the caller's own models, in its order, once each: what a picker
    /// asks for is what it gets, including a model no bundled catalog knows —
    /// a live provider's own list is the app's to name, not this worker's to
    /// second-guess.
    static func narrowed(_ extraModels: [String]) -> [String] {
        var seen: Set<String> = []
        return extraModels.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The explicit app-only editor reads the saved key directly; no task is
    /// created and neither account listings nor sign-in events expose it.
    public func apiConfiguration(
        for provider: AgentProvider,
        accountID: String? = nil,
    ) async throws -> AgentAPIConfigurationResponse {
        let accountID = try Self.validatedAccountID(accountID, for: provider)
        guard let credentials = try await store.credentials(for: accountID) else {
            throw ApelinError(.notFound, "没有找到已保存的 API 配置，请先登录该供应商。")
        }
        guard ProviderModels.usesAPIKey(provider, credentials: credentials) else {
            throw ApelinError(.denied, "该账户不使用可编辑的 API 密钥。")
        }
        var values: [String: String] = [:]
        for field in provider.keyFields {
            if field.field == .apiKey {
                values[field.field.rawValue] = credentials.access
            } else if case let .string(value)? = credentials.extras[field.field.rawValue] {
                values[field.field.rawValue] = value
            } else if let value = field.defaultValue {
                values[field.field.rawValue] = value
            }
        }
        return AgentAPIConfigurationResponse(values: values)
    }

    /// 只允许为指定 Trae CN OAuth 账号设置官方 DID；不会读取或返回完整凭据。
    public func setTraeCNCheckInDeviceID(_ input: String?, accountID requested: String,
                                       dataRoot: ApelinDataRoot? = nil) async throws {
        let accountID = try Self.validatedAccountID(requested, for: .trae)
        let trimmed = input?.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceID: String?
        if let trimmed, !trimmed.isEmpty {
            guard let parsed = TraeCNCheckInDeviceID.parse(trimmed) else {
                throw ApelinError(.badRequest, "DID 格式无效。请输入此 Trae CN 账号官方客户端注册的纯数字 DID，或留空以清除。")
            }
            deviceID = parsed
        } else {
            deviceID = nil
        }
        guard !signingOut.contains(accountID) else {
            throw ApelinError(.conflict, "该 Trae CN 账号正在退出，请稍后重试。")
        }
        let generation = accountGenerations[accountID, default: 0]
        // 在第一次 await 前作废该账号正在进行的签到结果。
        checkInAccountChanges[accountID, default: 0] &+= 1
        let generations = [accountID: generation]
        let changes = [accountID: checkInAccountChanges[accountID, default: 0]]
        guard let snapshot = try await store.credentials(for: accountID) else {
            throw ApelinError(.notFound, "没有找到该 Trae CN 账号，请先登录。")
        }
        guard isCurrent(accountID, generation: generation) else { throw CancellationError() }

        let previous = credentialWrites[accountID]?.task
        let writeID = UUID()
        let write = Task { [store] in
            if let previous { _ = await previous.result }
            guard let current = try await store.credentials(for: accountID),
                  SignInIdentity.matches(snapshot, current, provider: .trae),
                  isCurrentCheckIn(accountID, generations: generations, changes: changes) else {
                throw CancellationError()
            }
            var updated = current
            if let deviceID {
                updated.extras[TraeCNCheckInDeviceID.credentialKey] = .string(deviceID)
            } else {
                updated.extras.removeValue(forKey: TraeCNCheckInDeviceID.credentialKey)
            }
            if updated != current { try await store.store(updated, for: accountID) }
        }
        credentialWrites[accountID] = (writeID, write)
        defer {
            if credentialWrites[accountID]?.id == writeID { credentialWrites[accountID] = nil }
        }
        try await write.value
        guard isCurrentCheckIn(accountID, generations: generations, changes: changes) else { throw CancellationError() }
        if let dataRoot { CheckInService.forget(accountIDs: [accountID], dataRoot: dataRoot) }
    }

    /// Every signed-in account whose endpoint publishes a balance, read once
    /// and cached in the data folder. Only short, redacted facts cross back to
    /// the app: the amount as decimal text, a unit and a failure class. A
    /// provider with no balance adapter is absent, never a zero.
    public func providerBalances(force: Bool, home: URL) async throws -> AgentProviderBalancesResponse {
        if let running = balanceInFlight { return try await running.value }
        let task = Task<AgentProviderBalancesResponse, Error> {
            // 旧协议入口也只走统一额度，不再维护一份独立的五分钟金额缓存。
            let response = try await self.quotas(AgentProviderQuotaRequest(mode: force ? .manualRefresh : .attentionGated, force: force), dataRoot: ApelinDataRoot(home: home))
            let accounts = await self.list(onlyExtraModels: true).accounts
            let balances = accounts.flatMap { account -> [ProviderBalance] in
                guard account.signedIn, let pool = account.poolID,
                      let snapshot = response.quotas.first(where: { $0.provider == account.provider && $0.poolID == pool }) else { return [] }
                return AgentQuotaDisplayRecord(accountID: account.storeID ?? account.provider.rawValue, snapshot: snapshot).balances
            }
            return AgentProviderBalancesResponse(balances: balances)
        }
        balanceInFlight = task
        defer { balanceInFlight = nil }
        return try await task.value
    }

    /// 逐账号签到；只有 App 明确要求时才领取，相同参数的并发请求合并。
    public func checkIn(platforms: [CheckInPlatform], force: Bool, home: URL,
                        accountIDs: [String]? = nil) async throws -> AgentCheckInResponse {
        let wanted = CheckInPlatform.allCases.filter { platforms.isEmpty || platforms.contains($0) }
        let selected = accountIDs.map { Set($0) }
        for id in selected ?? [] {
            guard wanted.contains(where: { AccountIDs.belongs(id, to: $0.provider) }) else {
                throw ApelinError(.badRequest, "签到账号标识无效或不属于所选平台。")
            }
        }
        while let running = checkInInFlight {
            if running.platforms == Set(wanted), running.accountIDs == selected,
               running.force == force, running.home == home {
                return try await running.task.value
            }
            _ = try? await running.task.value
            if checkInInFlight?.id == running.id { checkInInFlight = nil }
            try Task.checkCancellation()
        }
        let id = UUID()
        let task = Task { try await self.performCheckIn(platforms: wanted, accountIDs: selected, force: force, home: home) }
        checkInInFlight = (id, Set(wanted), selected, force, home, task)
        defer { if checkInInFlight?.id == id { checkInInFlight = nil } }
        return try await task.value
    }

    private func performCheckIn(platforms: [CheckInPlatform], accountIDs: Set<String>?,
                                force: Bool, home: URL) async throws -> AgentCheckInResponse {
        // 必须在首次读取凭据前记下代次，退出或重登在任何 await 处都可能发生。
        let generations = accountGenerations
        let changes = checkInAccountChanges
        let stored = Set(await store.providerIds())
        var targets: [CheckInTarget] = []
        var credentials: [String: OAuthCredentials] = [:]
        var unreadable: [CheckInResult] = []
        for platform in platforms {
            let ids: [String]
            if let accountIDs {
                ids = ([platform.accountID] + (2 ... AccountIDs.maximum).map { AccountIDs.extra(platform.provider, $0) })
                    .filter(accountIDs.contains)
            } else {
                let present = Self.accountIDs(of: platform.provider, stored: stored)
                ids = present.isEmpty ? [platform.accountID] : present
            }
            for id in ids {
                guard isCurrentCheckIn(id, generations: generations, changes: changes) else { continue }
                do {
                    let saved = try await store.credentials(for: id)
                    guard isCurrentCheckIn(id, generations: generations, changes: changes) else { continue }
                    targets.append(CheckInTarget(platform: platform, accountID: id))
                    credentials[id] = saved
                } catch is CancellationError { throw CancellationError() }
                catch {
                    guard isCurrentCheckIn(id, generations: generations, changes: changes) else { continue }
                    unreadable.append(CheckInResult(platform: platform, outcome: .failed, reason: .server,
                        message: "无法读取此账号的登录凭据，请检查或重新登录", accountID: id))
                }
            }
        }
        var plan = CheckInService.prepare(targets: targets, credentials: credentials, force: force, home: home)
        var response = await CheckInService.run(plan, operation: checkInOperation)
        (response, plan) = await retryQoderCheckIns(response, plan: plan, generations: generations, changes: changes)
        response = await validCheckInResults(response, plan: plan, generations: generations, changes: changes)
        response = await refreshQuotasAfterCheckIn(response, plan: plan, generations: generations, changes: changes)
        response = await validCheckInResults(response, plan: plan, generations: generations, changes: changes)
        // 从最后一次过滤到同步落盘不再 await，退出不能插进校验与写入之间。
        CheckInService.commit(response, plan: plan)
        // 不可读账号的结果不缓存成某个身份；只返回安全失败，不影响其他账号。
        response.results += unreadable.filter { isCurrentCheckIn($0.target.accountID, generations: generations, changes: changes) }
        return response
    }

    /// 仅 Qoder 两站在设备票被拒后续期一次。其他服务商绝不进入此分支。
    /// 先核对原始凭据与账号代次，保存完整设备凭据后才重试；迟到续期不能覆盖重登。
    private func retryQoderCheckIns(_ original: AgentCheckInResponse, plan originalPlan: CheckInService.Plan,
                                    generations: [String: UInt64], changes: [String: UInt64]) async -> (AgentCheckInResponse, CheckInService.Plan) {
        var response = original
        var plan = originalPlan
        var discarded: Set<String> = []
        for index in response.results.indices {
            let result = response.results[index]
            guard QoderCheckIn.handles(result.platform), result.outcome == .failed, result.reason == .signedOut,
                  let saved = plan.credentials[result.target.accountID] else { continue }
            let id = result.target.accountID
            do {
                let before = try await store.credentials(for: id)
                guard before == saved, isCurrentCheckIn(id, generations: generations, changes: changes) else {
                    discarded.insert(id)
                    continue
                }
                let renewed = try await qoderCheckInRefresh(result.platform, saved)
                let current = try await store.credentials(for: id)
                guard current == saved, isCurrentCheckIn(id, generations: generations, changes: changes) else {
                    discarded.insert(id)
                    continue
                }
                try await persistQoderRenewal(renewed, replacing: saved, accountID: id,
                                              generations: generations, changes: changes)
                let stored = try await store.credentials(for: id)
                guard stored == renewed, isCurrentCheckIn(id, generations: generations, changes: changes) else {
                    discarded.insert(id)
                    continue
                }
                plan.credentials[id] = renewed
                plan.identities[id] = SignInIdentity.cacheIdentity(renewed, provider: result.platform.provider)
                var retried = await checkInOperation(result.platform, renewed)
                retried.platform = result.platform
                retried.accountID = id
                response.results[index] = retried
            } catch let problem as CheckInProblem {
                response.results[index] = CheckInResult(platform: result.platform, outcome: .failed,
                    reason: problem.reason, message: problem.detail, accountID: id)
            } catch is CancellationError {
                discarded.insert(id)
            } catch {
                response.results[index] = CheckInResult(platform: result.platform, outcome: .failed,
                    reason: .server, message: "Qoder 续期凭据未能安全保存，请稍后重试", accountID: id)
            }
        }
        response.results.removeAll { discarded.contains($0.target.accountID) }
        return (response, plan)
    }

    /// 与现有写入队列共用顺序，但额外校验这次续期替换的完整快照。
    private func persistQoderRenewal(_ renewed: OAuthCredentials, replacing expected: OAuthCredentials,
                                     accountID: String, generations: [String: UInt64], changes: [String: UInt64]) async throws {
        guard isCurrentCheckIn(accountID, generations: generations, changes: changes) else { throw CancellationError() }
        let previous = credentialWrites[accountID]?.task
        let writeID = UUID()
        let write = Task {
            if let previous { _ = await previous.result }
            let current = try await store.credentials(for: accountID)
            guard current == expected, isCurrentCheckIn(accountID, generations: generations, changes: changes) else {
                throw CancellationError()
            }
            try await store.store(renewed, for: accountID)
        }
        credentialWrites[accountID] = (writeID, write)
        defer {
            if credentialWrites[accountID]?.id == writeID { credentialWrites[accountID] = nil }
        }
        try await write.value
        guard isCurrentCheckIn(accountID, generations: generations, changes: changes) else { throw CancellationError() }
    }

    /// Qoder 普通续期与签到共用写入队列；晚到的聊天续期不能回滚设备对。
    func persistQoderQuotaRenewal(_ renewed: OAuthCredentials, replacing expected: OAuthCredentials,
                                 accountID: String, generation: UInt64, change: UInt64) async throws -> OAuthCredentials {
        guard AccountIDs.belongs(accountID, to: .qoder) || AccountIDs.belongs(accountID, to: .qoderCN) else {
            throw ApelinError(.badRequest, "此续期写入只接受 Qoder 账号")
        }
        let generations = [accountID: generation]
        let changes = [accountID: change]
        guard isCurrentCheckIn(accountID, generations: generations, changes: changes) else { throw CancellationError() }
        let previous = credentialWrites[accountID]?.task
        let writeID = UUID()
        let write = Task {
            if let previous { _ = await previous.result }
            guard let current = try await store.credentials(for: accountID),
                  isCurrentCheckIn(accountID, generations: generations, changes: changes) else { throw CancellationError() }
            let merged = QoderCheckIn.mergingQuotaRenewal(renewed, replacing: expected, current: current)
            if merged != current { try await store.store(merged, for: accountID) }
        }
        credentialWrites[accountID] = (writeID, write)
        defer {
            if credentialWrites[accountID]?.id == writeID { credentialWrites[accountID] = nil }
        }
        try await write.value
        guard let adopted = try await store.credentials(for: accountID),
              isCurrentCheckIn(accountID, generations: generations, changes: changes) else { throw CancellationError() }
        return adopted
    }

    private func isCurrentCheckIn(_ id: String, generations: [String: UInt64], changes: [String: UInt64]) -> Bool {
        isCurrent(id, generation: generations[id, default: 0])
            && checkInAccountChanges[id, default: 0] == changes[id, default: 0]
    }

    private func validCheckInResults(_ response: AgentCheckInResponse, plan: CheckInService.Plan,
                                     generations: [String: UInt64], changes: [String: UInt64]) async -> AgentCheckInResponse {
        var accepted: [CheckInResult] = []
        for result in response.results {
            let id = result.target.accountID
            guard isCurrentCheckIn(id, generations: generations, changes: changes) else { continue }
            do {
                let current = try await store.credentials(for: id)
                let identity = current.map { SignInIdentity.cacheIdentity($0, provider: result.platform.provider) }
                guard identity == plan.identities[id],
                      isCurrentCheckIn(id, generations: generations, changes: changes) else { continue }
                accepted.append(result)
            } catch { /* 凭据不可读不是退出，也不能让旧签到覆盖未知身份。 */ }
        }
        accepted.removeAll { !isCurrentCheckIn($0.target.accountID, generations: generations, changes: changes) }
        return AgentCheckInResponse(results: accepted)
    }

    /// 领取成功或确认已领取后，只刷新这个实际账号的额度池。
    private func refreshQuotasAfterCheckIn(_ response: AgentCheckInResponse, plan: CheckInService.Plan,
                                           generations: [String: UInt64], changes: [String: UInt64]) async -> AgentCheckInResponse {
        var response = response
        let dataRoot = ApelinDataRoot(home: plan.home)
        for index in response.results.indices where response.results[index].shouldRefreshQuota {
            let platform = response.results[index].platform
            let id = response.results[index].target.accountID
            guard let credentials = plan.credentials[id],
                  isCurrentCheckIn(id, generations: generations, changes: changes) else { continue }
            let provider = platform.provider
            let pool = QuotaPoolIdentity.poolID(provider: provider, storeID: id, credentials: credentials,
                usesAPIKey: ProviderModels.usesAPIKey(provider, credentials: credentials))
            await quotaCoordinator(for: dataRoot).invalidate(poolID: pool)
            guard isCurrentCheckIn(id, generations: generations, changes: changes),
                  let fresh = try? await quotas(AgentProviderQuotaRequest(provider: provider, accountID: id), dataRoot: dataRoot),
                  isCurrentCheckIn(id, generations: generations, changes: changes),
                  let snapshot = fresh.quotas.first(where: { $0.poolID == pool }),
                  [AgentQuotaStatus.available, .exhausted].contains(snapshot.status),
                  let balance = snapshot.balances.first(where: { $0.unitLabel == "积分" }) else { continue }
            response.results[index].available = balance.remaining.map(QuotaDecimalCoding.encode)
            response.results[index].used = balance.used.map(QuotaDecimalCoding.encode)
        }
        return response
    }

    /// 退出指定账号；未指定时退出服务商的全部账号。损坏凭据也必须能删除。
    public func signOut(
        _ provider: AgentProvider,
        accountID: String? = nil,
        dataRoot: ApelinDataRoot? = nil,
    ) async throws {
        let selected = try accountID.map { try Self.validatedAccountID($0, for: provider) }
        let invalidated = selected.map { [$0] }
            ?? ([provider.storeID] + (2 ... AccountIDs.maximum).map { AccountIDs.extra(provider, $0) })
        guard signingOut.isDisjoint(with: invalidated) else {
            throw ApelinError(.conflict, "所选账号正在退出，请稍后重试。")
        }
        // 在第一次 await 前作废所有目标，尚未落盘的登录也包含在内。
        for id in invalidated { accountGenerations[id, default: 0] &+= 1 }
        signingOut.formUnion(invalidated)
        defer { signingOut.subtract(invalidated) }
        if let previous = running, invalidated.contains(previous.accountID) {
            previous.cancel()
            if keyVerification?.run === previous {
                keyVerification?.task.cancel()
                keyVerification = nil
            }
            running = nil
        }
        for id in invalidated {
            if let write = credentialWrites[id] { _ = await write.task.result }
        }
        let stored = Set(await store.providerIds())
        let ids = invalidated.filter { stored.contains($0) }
        var removedPools: Set<String> = []
        var removalError: Error?
        for id in ids {
            // 解码失败不影响删除；可读凭据则用于找出需要清理的共享池。
            let credentials = try? await store.credentials(for: id)
            do {
                try await store.remove(id)
                ProviderModelCache.shared.remove(storeID: id, dataRoot: dataRoot)
                removedPools.insert("oauth:\(id)")
                if let credentials {
                    removedPools.insert(QuotaPoolIdentity.poolID(
                        provider: provider, storeID: id, credentials: credentials,
                        usesAPIKey: ProviderModels.usesAPIKey(provider, credentials: credentials),
                    ))
                }
            } catch {
                if removalError == nil { removalError = error }
            }
        }
        if let dataRoot {
            CheckInService.forget(accountIDs: invalidated, dataRoot: dataRoot)
            var sharedPools: Set<String> = []
            var unreadableRemaining = false
            for id in await store.providerIds() {
                guard let credentials = try? await store.credentials(for: id) else {
                    unreadableRemaining = true
                    continue
                }
                if let owner = AccountIDs.provider(of: id, among: Self.providersForStoredAccounts(id)) {
                    sharedPools.insert(QuotaPoolIdentity.poolID(
                        provider: owner, storeID: id, credentials: credentials,
                        usesAPIKey: ProviderModels.usesAPIKey(owner, credentials: credentials),
                    ))
                }
            }
            let cache = QuotaCacheStore(dataRoot: dataRoot)
            for pool in removedPools where !sharedPools.contains(pool) {
                // 剩余损坏条目可能仍共享此 key 池，无法判断时保留它。
                if pool.hasPrefix("key:"), unreadableRemaining { continue }
                if let coordinator = quotaCoordinators[dataRoot.url] {
                    await coordinator.forget(poolID: pool)
                } else {
                    cache.clearPool(poolID: pool)
                }
            }
        }
        if let removalError {
            throw ApelinError(.internal, "无法移除已保存的登录：\(removalError.localizedDescription)。请重试。")
        }
    }

    /// 动态端点也参与账号归属解析，不能只依赖 allCases 中的首端点。
    private static func providersForStoredAccounts(_ id: String) -> [AgentProvider] {
        let base = AccountIDs.base(of: id)
        if let number = CredentialProviderID.endpointNumber(base) {
            return [.openAICompatibleEndpoint(number)]
        }
        return AgentProvider.signInOrder
    }

    // MARK: - 服务商额度

    private func quotaCoordinator(for dataRoot: ApelinDataRoot) -> QuotaCoordinator {
        if let existing = quotaCoordinators[dataRoot.url] { return existing }
        let coordinator = QuotaCoordinator(store: QuotaCacheStore(dataRoot: dataRoot), transport: quotaTransport)
        quotaCoordinators[dataRoot.url] = coordinator
        return coordinator
    }

    public func quotas(
        _ request: AgentProviderQuotaRequest,
        dataRoot: ApelinDataRoot,
    ) async throws -> AgentProviderQuotaResponse {
        // 先验证定向请求，再做账号枚举或退役清理。
        let selected: (provider: AgentProvider, accountID: String)?
        if let accountID = request.accountID {
            guard let provider = request.provider else {
                throw ApelinError(.badRequest, "查询指定账号的额度时必须提供服务商。")
            }
            selected = (provider, try Self.validatedAccountID(accountID, for: provider))
        } else {
            selected = nil
        }
        let generations = accountGenerations
        await forgetRetiredSignIns()
        var targets: [(provider: AgentProvider, accountID: String)] = []
        if let selected {
            // 已校验归属，后面直接读指定账号；不存在时不会构建查询对象。
            targets = [selected]
        } else {
            let stored = Set(await store.providerIds())
            if let provider = request.provider {
                targets = Self.accountIDs(of: provider, stored: stored).map { (provider, $0) }
            } else {
                for listed in AgentProvider.signInOrder {
                    for provider in Self.listed(listed, stored: stored) {
                        targets += Self.accountIDs(of: provider, stored: stored).map { (provider, $0) }
                    }
                }
            }
        }
        var descriptors: [QuotaAccountDescriptor] = []
        for (provider, accountID) in targets {
            let generation = generations[accountID, default: 0]
            guard isCurrent(accountID, generation: generation),
                  var credentials = try? await store.credentials(for: accountID),
                  isCurrent(accountID, generation: generation)
            else { continue }
            let usesAPIKey = ProviderModels.usesAPIKey(provider, credentials: credentials)
            if request.mode != .cachedOnly, !usesAPIKey,
               credentials.isExpired, !credentials.refresh.isEmpty
            {
                let refreshers: [any OAuthProvider]
                if let site = KimiSite.site(id: provider.storeID) {
                    refreshers = OAuthSubscriptions.refresher(
                        providerId: site.id,
                        kimiIdentity: KimiIdentity.identity(recordedIn: credentials),
                    ).map { [$0] } ?? []
                } else {
                    refreshers = KimiIdentity.refreshers(for: provider.storeID)
                }
                let qoderRefreshBase = credentials
                let qoderRefreshChange = checkInAccountChanges[accountID, default: 0]
                let manager = OAuthManager(source: store, providers: Self.scoped(
                    refreshers, accountID: accountID, provider: provider,
                ))
                if let freshAccess = try? await manager.apiKey(for: accountID), !freshAccess.isEmpty {
                    credentials = (try? await manager.credentials(for: accountID)) ?? credentials
                    guard isCurrent(accountID, generation: generation) else { continue }
                    credentials.access = freshAccess
                    // OAuthManager 只更新自身内存；持久化必须再次验证账号代次。
                    if provider == .qoder || provider == .qoderCN {
                        guard let adopted = try? await persistQoderQuotaRenewal(credentials, replacing: qoderRefreshBase,
                            accountID: accountID, generation: generation, change: qoderRefreshChange) else { continue }
                        credentials = adopted
                    } else {
                        try? await persist(credentials, accountID: accountID, generation: generation)
                    }
                }
            }
            guard isCurrent(accountID, generation: generation) else { continue }
            descriptors.append(QuotaAccountDescriptor(
                provider: provider, storeID: accountID,
                accountLabel: Self.accountLabel(provider, credentials),
                credentials: credentials, usesAPIKey: usesAPIKey,
            ))
        }
        descriptors.removeAll { !isCurrent($0.storeID, generation: generations[$0.storeID, default: 0]) }
        let snapshots = await quotaCoordinator(for: dataRoot).snapshots(
            for: descriptors, mode: request.mode, foreground: request.foreground, force: request.force,
        )
        // 等待网络期间账号可能退出；迟到快照也不得返回给旧账号请求。
        let current = zip(descriptors, snapshots).compactMap { descriptor, snapshot in
            isCurrent(descriptor.storeID, generation: generations[descriptor.storeID, default: 0])
                ? snapshot : nil
        }
        return AgentProviderQuotaResponse(quotas: current)
    }

    /// 附加账号使用同一刷新流程，但读写自己的凭据 ID。
    static func scoped(
        _ refreshers: [any OAuthProvider],
        accountID: String,
        provider: AgentProvider,
    ) -> [any OAuthProvider] {
        guard accountID != provider.storeID else { return refreshers }
        return refreshers.map { AccountRefresher(base: $0, id: accountID) }
    }

    /// Endpoint host shown as the account label for API-key and AirRelay accounts.
    static func accountLabel(_ provider: AgentProvider, _ credentials: OAuthCredentials) -> String? {
        if case let .string(base)? = credentials.extras[AgentSignInField.baseURL.rawValue],
           let host = URLComponents(string: base)?.host
        {
            return host
        }
        guard provider.signInMethod == .apiKey,
              let base = provider.keyFields.first(where: { $0.field == .baseURL })?.defaultValue
        else { return nil }
        return URLComponents(string: base)?.host
    }

    /// Only a sign-in that cannot renew itself lapses for the user: a
    /// refresh token renews it, and an API key is stored as never expiring.
    static func lapses(_ credentials: OAuthCredentials) -> Date? {
        guard credentials.refresh.isEmpty, credentials.expires != .max else { return nil }
        return Date(timeIntervalSince1970: Double(credentials.expires) / 1000)
    }

    // MARK: - Signing in

    /// Accepts the task and starts the flow; its events and final `state`
    /// follow the reply. A method the provider does not offer is refused
    /// before anything starts, and the sign-in still running goes on.
    public func start(_ request: AgentSignInRequest, taskID: TaskID, reporter: SignInReporter) async throws {
        let method = request.method ?? request.provider.signInMethod
        guard request.provider.signInMethods.contains(method) else {
            throw ApelinError(
                .badRequest,
                "\(request.provider.rawValue) does not support \(method.rawValue) sign-in. Choose another method.",
            )
        }
        let accountID = try Self.validatedAccountID(request.accountID, for: request.provider)
        let generation = accountGenerations[accountID, default: 0]
        guard isCurrent(accountID, generation: generation) else { throw CancellationError() }
        await stopRunning()
        guard isCurrent(accountID, generation: generation) else { throw CancellationError() }
        let run = SignInRun(taskID: taskID, provider: request.provider, accountID: accountID, method: method, generation: generation)
        running = run
        run.work = Task { [weak self] in
            await self?.perform(run, reporter: reporter)
        }
    }

    public func cancel(_ taskID: TaskID) -> Bool {
        guard let running, running.taskID == taskID else { return false }
        keyVerification?.task.cancel()
        running.cancel()
        return true
    }

    /// What the user supplied, for the sign-in that asked for it. A value
    /// that will not do is refused naming the field; the flow goes on
    /// waiting for a better one.
    public func respond(_ request: AgentSignInRespondRequest) async throws {
        guard let run = running, run.taskID == request.taskID else {
            throw ApelinError(
                .notFound,
                "登录 \(request.taskID) 已不在等待响应。请重新开始登录。",
            )
        }
        var values: [AgentSignInField: String] = [:]
        for (key, value) in request.values {
            guard let field = AgentSignInField(rawValue: key) else {
                throw ApelinError(.badRequest, "\(key) is not a sign-in field")
            }
            values[field] = value
        }
        guard running === run, !run.isCancelled, !Task.isCancelled else { throw CancellationError() }
        switch run.method {
        case .deviceCode:
            throw ApelinError(
                .badRequest,
                "请在供应商网站上完成登录。Apelin 中无需响应。",
            )
        case .browser:
            guard values.count == 1, let text = values[.callbackURL] else {
                throw ApelinError(.badRequest, "浏览器登录只接受 \(AgentSignInField.callbackURL.rawValue)")
            }
            guard let loopback = run.loopback else {
                throw ApelinError(.conflict, "\(run.provider.rawValue) is not waiting for a pasted address")
            }
            try loopback.paste(text)
        case .apiKey:
            guard keyVerification == nil else {
                throw ApelinError(.conflict, "供应商验证已在进行中。")
            }
            let accepted = try Self.validated(
                values,
                for: run.provider,
                requiresDefaultModel: request.verifyModel != false,
            )
            guard request.verifyModel != false else {
                try run.deliver(accepted)
                return
            }
            let credentials = Self.apiKeyCredentials(accepted)
            let work = Task { try await verifyKey(run.provider, credentials, nil) }
            keyVerification = (run, work)
            defer {
                if keyVerification?.run === run {
                    keyVerification = nil
                }
            }
            do {
                try await work.value
            } catch ProviderEndpointRequirement.responsesOnly
                where Self.canSwitchFormat(run.provider, accepted)
            {
                // 站点停用了 Chat Completions，只开 Responses API。用户选哪个
                // 格式都不该决定成败：换成 Responses 再验一次，并把换过的
                // 格式随登录一起存下来，之后真实会话也用它。
                let switched = Self.switching(accepted, to: .responses)
                let retry = Task { try await verifyKey(run.provider, Self.apiKeyCredentials(switched), nil) }
                keyVerification = (run, retry)
                try await retry.value
                guard running === run, !run.isCancelled else { throw CancellationError() }
                try run.deliver(switched)
                return
            }
            guard running === run, !run.isCancelled else { throw CancellationError() }
            try run.deliver(accepted)

        }
    }

    /// The models the provider lists and, for an API-key account, the
    /// limits each of them and of `limitsFor` has when the user sets none.
    private var discoveryIDs: [String: UUID] = [:]

    private func discoverModels(
        _ provider: AgentProvider, accountID: String, generation: UInt64, credentials: OAuthCredentials,
    ) async throws -> [String] {
        let requestID = UUID()
        discoveryIDs[accountID] = requestID
        defer { if discoveryIDs[accountID] == requestID { discoveryIDs[accountID] = nil } }
        var current = credentials
        do {
            var live: [ProviderCachedModel]?
            do {
                live = try await ProviderModels.fetchOAuthModels(provider, storeID: accountID, credentials: current)
            } catch let error as ProviderLiveDiscovery.DiscoveryError where error.status == 401 && !credentials.refresh.isEmpty {
                guard isCurrent(accountID, generation: generation), discoveryIDs[accountID] == requestID else { throw CancellationError() }
                current = try await renewForDiscovery(provider, accountID: accountID, generation: generation, credentials: credentials)
                guard current.access != credentials.access else { throw error }
                live = try await ProviderModels.fetchOAuthModels(provider, storeID: accountID, credentials: current)
            }
            guard try await store.credentials(for: accountID) == current,
                  isCurrent(accountID, generation: generation), discoveryIDs[accountID] == requestID else { throw CancellationError() }
            var seen: Set<String> = []
            let usable = (live ?? []).filter {
                !$0.id.isEmpty && $0.id.count <= 256 && !$0.id.contains(where: \.isNewline) && seen.insert($0.id).inserted
            }
            guard !usable.isEmpty else { return ProviderModels.list(provider, credentials: current, storeID: accountID) }
            if !ProviderModelCache.shared.store(usable, for: accountID) {
                Self.log.notice("模型缓存写入失败，本次仍使用新列表。")
            }
            return usable.map(\.id)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let status = (error as? ProviderLiveDiscovery.DiscoveryError)?.status
            let suffix = status.map { "（HTTP \($0)）" } ?? ""
            throw ApelinError(.unavailable, "无法获取模型\(suffix)，已保留原列表。")
        }
    }

    private func renewForDiscovery(
        _ provider: AgentProvider, accountID: String, generation: UInt64, credentials: OAuthCredentials,
    ) async throws -> OAuthCredentials {
        // 先在内存中刷新，避免迟到的刷新在退出后重新写回钥匙串。
        let source = DeliveredCredentialSource([accountID: credentials])
        let refreshers = Self.scoped(KimiIdentity.refreshers(for: provider.storeID), accountID: accountID, provider: provider)
        let manager = OAuthManager(source: source, providers: refreshers)
        _ = try await manager.reportRejected(credentials.access, for: accountID)
        guard let updated = await source.credentials(for: accountID), updated != credentials,
              try await store.credentials(for: accountID) == credentials,
              isCurrent(accountID, generation: generation), credentialWrites[accountID] == nil
        else { return credentials }
        try await persist(updated, accountID: accountID, generation: generation)
        return updated
    }

    public func models(
        for provider: AgentProvider,
        accountID: String? = nil,
        limitsFor asked: [String] = [],
    ) async throws -> AgentModelListResponse {
        let accountID = try Self.validatedAccountID(accountID, for: provider)
        let generation = accountGenerations[accountID, default: 0]
        guard let credentials = try await store.credentials(for: accountID) else {
            throw ApelinError(.notFound, "请先登录该供应商。")
        }
        guard isCurrent(accountID, generation: generation) else { throw CancellationError() }
        let extra = asked.prefix(AgentModelListRequest.maximumLimitsAsked)
        if !ProviderModels.usesAPIKey(provider, credentials: credentials) {
            let ids = try await discoverModels(provider, accountID: accountID, generation: generation, credentials: credentials)
            guard let current = try await store.credentials(for: accountID),
                  isCurrent(accountID, generation: generation) else { throw CancellationError() }
            return ProviderModels.signInListing(provider, credentials: current, listed: ids, models: ids + extra, storeID: accountID)
        }
        let models = try await ProviderModels.fetch(provider, credentials: credentials, storeID: accountID)
        let result = await ProviderModels.keyListing(provider, credentials: credentials, listed: models, models: models + extra, storeID: accountID)
        guard isCurrent(accountID, generation: generation) else { throw CancellationError() }
        return result
    }

    public func activateModels(
        _ request: AgentModelActivateRequest,
        taskID: TaskID,
        reporter: SignInReporter,
    ) async throws {
        guard !request.models.isEmpty, request.models.count <= 64,
              request.models.allSatisfy({ !$0.isEmpty && $0.count <= 256 && !$0.contains(where: \.isNewline) })
        else { throw ApelinError(.badRequest, "请选择 1 到 64 个有效模型 ID。") }
        let accountID = try Self.validatedAccountID(request.accountID, for: request.provider)
        let generation = accountGenerations[accountID, default: 0]
        guard isCurrent(accountID, generation: generation),
              let credentials = try await store.credentials(for: accountID)
        else { throw ApelinError(.notFound, "请先登录该供应商。") }
        guard isCurrent(accountID, generation: generation) else { throw CancellationError() }
        let usesAPIKey = ProviderModels.usesAPIKey(request.provider, credentials: credentials)
        guard usesAPIKey || request.provider == .githubCopilot else {
            throw ApelinError(.badRequest, "该 OAuth 供应商不需要模型验证。")
        }
        await stopRunning()
        guard isCurrent(accountID, generation: generation) else { throw CancellationError() }
        let run = SignInRun(taskID: taskID, provider: request.provider, accountID: accountID, method: .apiKey, generation: generation)
        running = run
        run.work = Task { [weak self, verifyKey] in
            var currentModel = ""
            do {
                var verified = credentials
                for model in request.models {
                    currentModel = model
                    try Task.checkCancellation()
                    if usesAPIKey {
                        do {
                            try await verifyKey(request.provider, verified, model)
                        } catch ProviderEndpointRequirement.responsesOnly
                            where Self.canSwitchFormat(request.provider, verified)
                        {
                            // 站点只开 Responses API。换成 Responses 存下来再验，
                            // 之后真实会话也用这个格式，不必让用户手选。
                            try Task.checkCancellation()
                            verified = Self.switching(verified, to: .responses)
                            try await verifyKey(request.provider, verified, model)
                            try await self?.save(verified, for: run)
                        }
                    } else {
                        try await KWWKSignIn.enableCopilotModels(verified, models: [model])
                    }
                    try Task.checkCancellation()
                    reporter.emit(taskID, "modelVerified", .object(["model": .string(model)]))
                }
                reporter.finish(taskID, .succeeded, nil)
            } catch {
                reporter.finish(
                    taskID,
                    run.isCancelled ? .cancelled : .failed,
                    run.isCancelled ? nil : "无法验证模型 \(currentModel)。请检查模型 ID 与供应商访问权限后重试。",
                )
            }
            await self?.clear(run)
        }
    }

    private func isCurrent(_ accountID: String, generation: UInt64) -> Bool {
        !Task.isCancelled && !signingOut.contains(accountID)
            && accountGenerations[accountID, default: 0] == generation
    }

    /// 只有仍在运行且代次有效的登录或模型验证可以保存凭据。
    private func save(_ credentials: OAuthCredentials, for run: SignInRun) async throws {
        guard running === run, !run.isCancelled,
              isCurrent(run.accountID, generation: run.generation)
        else { throw CancellationError() }
        try Task.checkCancellation()
        checkInAccountChanges[run.accountID, default: 0] &+= 1
        try await persist(credentials, accountID: run.accountID, generation: run.generation)
    }

    private func persist(_ credentials: OAuthCredentials, accountID: String, generation: UInt64) async throws {
        guard isCurrent(accountID, generation: generation) else { throw CancellationError() }
        let previous = credentialWrites[accountID]?.task
        let id = UUID()
        let write = Task { [store] in
            if let previous { _ = await previous.result }
            var saved = credentials
            if AccountIDs.belongs(accountID, to: .trae) {
                let current = try await store.credentials(for: accountID)
                saved = TraeCNCheckInDeviceID.preservingBinding(in: credentials, current: current)
            }
            try await store.store(saved, for: accountID)
        }
        credentialWrites[accountID] = (id, write)
        defer {
            if credentialWrites[accountID]?.id == id { credentialWrites[accountID] = nil }
        }
        try await write.value
        guard isCurrent(accountID, generation: generation) else { throw CancellationError() }
    }

    private func clear(_ run: SignInRun) {
        if running === run {
            running = nil
        }
    }

    private func stopRunning() async {
        guard let previous = running else { return }
        previous.cancel()
        if let verification = keyVerification {
            verification.task.cancel()
            _ = await verification.task.result
        }
        await previous.work?.value
    }

    /// 只有 OpenAI 兼容端点能在两种接口格式之间切换：别的供应商的
    /// 传输是固定的。
    static func canSwitchFormat(_ provider: AgentProvider, _ values: [AgentSignInField: String]) -> Bool {
        guard CredentialProviderID.isOpenAICompatible(provider.storeID) else { return false }
        return values[.apiFormat] != AgentAPIFormat.responses.rawValue
    }

    /// 已保存的凭据同上：读出它的接口格式，看还能不能换。
    static func canSwitchFormat(_ provider: AgentProvider, _ credentials: OAuthCredentials) -> Bool {
        guard CredentialProviderID.isOpenAICompatible(provider.storeID) else { return false }
        let saved: String? = if case let .string(value)? = credentials.extras[AgentSignInField.apiFormat.rawValue] {
            value
        } else {
            nil
        }
        return saved != AgentAPIFormat.responses.rawValue
    }

    /// 同一个端点，接口格式换成 `format`：其余字段原样保留。
    static func switching(
        _ values: [AgentSignInField: String],
        to format: AgentAPIFormat,
    ) -> [AgentSignInField: String] {
        var switched = values
        switched[.apiFormat] = format.rawValue
        return switched
    }

    /// 已保存的凭据只改接口格式这一项。
    static func switching(
        _ credentials: OAuthCredentials,
        to format: AgentAPIFormat,
    ) -> OAuthCredentials {
        var switched = credentials
        switched.extras[AgentSignInField.apiFormat.rawValue] = .string(format.rawValue)
        return switched
    }

    /// The key and its extras, each checked on its own and refused by name
    /// alone: an error never quotes what was typed.
    static func validated(
        _ values: [AgentSignInField: String],
        for provider: AgentProvider,
        requiresDefaultModel: Bool = true,
    ) throws -> [AgentSignInField: String] {
        let fields = provider.keyFields
        for field in values.keys where !fields.contains(where: { $0.field == field }) {
            throw ApelinError(.badRequest, "\(provider.rawValue) does not ask for \(field.rawValue)")
        }
        let azure = CredentialProviderID.isOpenAICompatible(provider.storeID)
            && values[.azure]?.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        var accepted: [AgentSignInField: String] = [:]
        for field in fields {
            let value = (values[field.field] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty {
                if field.required, field.field != .defaultModel || requiresDefaultModel {
                    throw ApelinError(.badRequest, Self.missing(field.field))
                }
                continue
            }
            switch field.field {
            case .apiKey:
                guard value.count <= 4096, !value.unicodeScalars.contains(where: Self.isSpaceOrControl) else {
                    throw ApelinError(.badRequest, "请输入不含空格或换行的有效 API 密钥。")
                }
            case .baseURL:
                guard value.count <= 2048, let url = URLComponents(string: value),
                      let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                      url.host?.isEmpty == false, url.user == nil, url.password == nil,
                      url.fragment == nil,
                      (azure ? (scheme == "https" && Self.acceptsAzureQuery(url)) : url.query == nil)
                else {
                    throw ApelinError(.badRequest, "请输入有效的 HTTP 或 HTTPS 地址。")
                }
            case .defaultModel:
                guard value.count <= 256, !value.unicodeScalars.contains(where: Self.isSpaceOrControl) else {
                    throw ApelinError(.badRequest, "请输入不含空格或换行的有效模型 ID。")
                }
            case .apiFormat:
                guard AgentAPIFormat(rawValue: value) != nil else {
                    throw ApelinError(.badRequest, "请选择有效的接口格式。")
                }
            case .appendV1, .azure, .claudeCodeCompatibility:
                guard value == "true" || value == "false" else {
                    throw ApelinError(.badRequest, "请选择有效的开关值。")
                }
            case .customUserAgent:
                // A real UA often carries spaces and parentheses
                // (`claude-cli/1.0 (iOS)`); only control characters and an
                // absurd length are refused. Nothing here is logged.
                guard value.count <= 512, !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                    throw ApelinError(.badRequest, "请输入不含换行或控制字符的有效 User-Agent。")
                }
            case .imageEndpointMode:
                guard AgentImageEndpointMode(rawValue: value) != nil else {
                    throw ApelinError(.badRequest, "请选择有效的图像生成端点。")
                }
            case .callbackURL:
                throw ApelinError(.badRequest, "\(provider.rawValue) does not ask for \(field.field.rawValue)")
            }
            accepted[field.field] = value
        }
        return accepted
    }

    private static func acceptsAzureQuery(_ url: URLComponents) -> Bool {
        guard url.query != nil else { return true }
        guard let items = url.queryItems, items.count == 1, let version = items.first,
              version.name == "api-version", let value = version.value, !value.isEmpty
        else { return false }
        let allowed = CharacterSet(charactersIn: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-.")
        return value.count <= 64 && value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// The refusal for an empty required field, which names it.
    private static func missing(_ field: AgentSignInField) -> String {
        switch field {
        case .apiKey: "请输入 API 密钥。"
        case .baseURL: "请输入端点地址。"
        case .defaultModel: "请输入模型 ID。"
        case .apiFormat: "请选择接口格式。"
        case .appendV1: "请选择是否自动附加 /v1。"
        case .customUserAgent: "请输入自定义 User-Agent。"
        case .claudeCodeCompatibility: "请选择是否启用 Claude Code 兼容。"
        case .azure: "请选择是否使用 Azure OpenAI。"
        case .imageEndpointMode: "请选择图像生成端点。"
        case .callbackURL: "请粘贴浏览器打开的地址。"
        }
    }

    private static func isSpaceOrControl(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar)
    }

    /// kwwk's API-key shape (KWWKCli's `apiKeyCredentials`): the key as
    /// `access`, no refresh token, never expiring, the rest as extras.
    static func apiKeyCredentials(_ values: [AgentSignInField: String]) -> OAuthCredentials {
        var credentials = OAuthCredentials(access: values[.apiKey] ?? "", refresh: "", expires: .max)
        for field in [
            AgentSignInField.baseURL, .defaultModel, .apiFormat,
            .appendV1, .customUserAgent, .azure, .imageEndpointMode, .claudeCodeCompatibility,
        ] {
            if let value = values[field] {
                credentials.extras[field.rawValue] = .string(value)
            }
        }
        return credentials
    }

    /// What kwwk's login gets beside its callbacks: for Kimi, either site,
    /// the device id that site's stored sign-in recorded, so signing in
    /// again keeps the device Kimi knows (`KimiIdentity`).
    private func options(for run: SignInRun) async -> SignInOptions {
        guard run.provider == .kimiCoding || run.provider == .kimiCodingGlobal else { return SignInOptions() }
        let previous = try? await store.credentials(for: run.accountID)
        return SignInOptions(kimiIdentity: KimiIdentity.identity(recordedIn: previous))
    }

    private func perform(_ run: SignInRun, reporter: SignInReporter) async {
        let taskID = run.taskID
        do {
            let options = await options(for: run)
            // Not named `credentials`: Swift 6.2 reads the call in the closure
            // as the variable it initialises.
            var signedIn = try await Self.withDeadline(timeoutSeconds) { [self] in
                try await credentials(for: run, options: options, reporter: reporter)
            }
            if run.provider == .openRouter, run.method == .apiKey {
                signedIn.extras[ProviderModels.signInMethodExtra] = .string(run.method.rawValue)
            }
            try Task.checkCancellation()
            if run.method != .apiKey {
                try await rejectDuplicateIdentity(signedIn, for: run)
            }
            do {
                try await save(signedIn, for: run)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A store error names a status, never the secret.
                throw ApelinError(.internal, "无法保存登录信息：\(error.localizedDescription)。请重试。")
            }
            discoveryIDs[run.accountID] = nil
            if !(store is DeliveredCredentialSource) {
                ProviderModelCache.shared.remove(storeID: run.accountID)
                if !ProviderModels.usesAPIKey(run.provider, credentials: signedIn) {
                    let accountID = run.accountID
                    let provider = run.provider
                    let generation = run.generation
                    let initial = signedIn
                    Task { [weak self] in
                        guard let self else { return }
                        do {
                            _ = try await Self.withDeadline(5) {
                                try await self.discoverModels(provider, accountID: accountID, generation: generation, credentials: initial)
                            }
                        } catch {
                            Self.log.notice("登录后未能预取模型，将沿用内置目录。")
                        }
                    }
                }
            }
            reporter.finish(taskID, .succeeded, "登录成功。")
        } catch {
            reporter.finish(taskID, run.isCancelled ? .cancelled : Self.state(of: error), Self.message(error))
        }
        clear(run)
    }

    /// 同一服务商内核对其他槽位；先完成校验再写入，失败不改变任何已保存凭据。
    private func rejectDuplicateIdentity(_ credentials: OAuthCredentials, for run: SignInRun) async throws {
        let ids = await store.providerIds()
        for id in ids where id != run.accountID && AccountIDs.belongs(id, to: run.provider) {
            try Task.checkCancellation()
            let previous: OAuthCredentials?
            do { previous = try await store.credentials(for: id) }
            catch is CancellationError { throw CancellationError() }
            catch { throw ApelinError(.unavailable, "无法读取同一服务商的已有账号，本次登录尚未保存。请先检查原账号。") }
            if let previous, SignInIdentity.matches(credentials, previous, provider: run.provider) {
                throw ApelinError(.conflict, "本次授权仍是已添加的账号，未保存为另一个账号。请重新登录并选择其他账号；现有账号未更改。")
            }
        }
    }

    /// A cancel — the app's, a newer sign-in's, the user's "deny" on the
    /// provider's page — ends `cancelled`; everything else `failed`.
    static func state(of error: Error) -> TaskState {
        switch error {
        case is CancellationError: .cancelled
        case let error as OAuthLoginError where error == .cancelled: .cancelled
        default: .failed
        }
    }

    /// What the user reads: kwwk's own words for what went wrong, cut short
    /// — a provider's error body names the failure, and a failed exchange
    /// has no token to show.
    static func message(_ error: Error) -> String {
        switch error {
        case is CancellationError: return "Sign-in was cancelled."
        case let error as OAuthLoginError where error == .cancelled: return "Sign-in was declined or cancelled."
        case OAuthLoginError.timedOut, SignInDeadline.passed:
            return "登录超时，请重试。"
        case let error as ApelinError: return error.message
        default: break
        }
        let text = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return text.count > 300 ? String(text.prefix(300)) + "…" : text
    }

    private nonisolated func credentials(
        for run: SignInRun,
        options: SignInOptions,
        reporter: SignInReporter,
    ) async throws -> OAuthCredentials {
        let taskID = run.taskID
        switch run.method {
        case .apiKey:
            reporter.emit(taskID, "input", .object(["fields": .array(run.provider.keyFields.map { field in
                var entry: [String: ApelinCore.JSONValue] = [
                    "key": .string(field.field.rawValue),
                    "required": .bool(field.required),
                    "secure": .bool(field.secure),
                ]
                if let value = field.defaultValue {
                    entry["defaultValue"] = .string(value)
                }
                if let value = field.placeholder {
                    entry["placeholder"] = .string(value)
                }
                if let options = field.options {
                    entry["options"] = .array(options.map { option in
                        .object(["value": .string(option.value), "title": .string(option.title)])
                    })
                }
                return .object(entry)
            })]))
            return try await Self.apiKeyCredentials(run.waitForKeys())
        case .deviceCode, .browser:
            let listener = listener
            let callbacks = OAuthLogin.Callbacks(
                onDeviceCode: { code in
                    run.announcedDeviceCode()
                    reporter.emit(taskID, "deviceCode", .object([
                        "code": .string(code.code),
                        "verificationURL": .string(code.verificationURL.absoluteString),
                        "pageHoldsCode": .bool(code.pageHoldsCode),
                    ]))
                },
                browser: SignInPresenter(signIn: run, reporter: reporter),
                loopback: { host, port, path in
                    let loopback = try PasteableLoopback(inner: listener(host, port, path))
                    run.loopback = loopback
                    return loopback
                },
            )
            return try await login(run.provider, callbacks, options)
        }
    }

    /// Runs `body` for at most `seconds`; past that it throws
    /// `SignInDeadline.passed`. The clock's child answers whether it fired
    /// (nil), so a clock cancelled because the work ended is never read as
    /// the deadline.
    static func withDeadline<T: Sendable>(
        _ seconds: Double,
        _ body: @escaping @Sendable () async throws -> T,
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            guard let value = first else { throw SignInDeadline.passed }
            return value
        }
    }
}

enum SignInDeadline: Error {
    case passed
}

/// kwwk's page presenter: says what to open, once, and lets the flow's own
/// waiting run. A device flow has said it already, code and page together.
/// A flow that polls the provider (Cursor, Qoder, WorkBuddy, Z.ai) or binds
/// its own listener (Kiro) has no loopback of Apelin's, so nothing pasted
/// can stand in for its redirect.
struct SignInPresenter: OAuthBrowserPresenter {
    let signIn: SignInRun
    let reporter: SignInReporter
    var validatePage: @Sendable (AgentProvider, URL) async throws -> Void = { provider, url in
        try await SignInPageCheck.validate(provider: provider, url: url)
    }

    func run<Outcome: Sendable>(
        _ url: URL,
        while work: @escaping @Sendable () async throws -> Outcome,
    ) async throws -> Outcome {
        try await validatePage(signIn.provider, url)
        try Task.checkCancellation()
        guard !signIn.isCancelled else { throw CancellationError() }
        if !signIn.hasAnnouncedDeviceCode {
            reporter.emit(signIn.taskID, "authorize", .object([
                "url": .string(url.absoluteString),
                "acceptsCallbackURL": .bool(signIn.loopback != nil),
            ]))
        }
        return try await work()
    }
}

/// One sign-in in flight: its flow, the loopback it opened and, for a key,
/// what the user typed once it has been accepted.
final class SignInRun: @unchecked Sendable {
    let taskID: TaskID
    let provider: AgentProvider
    /// 本次操作持有的凭据存储 ID。
    let accountID: String
    let generation: UInt64
    let method: AgentSignInMethod
    var work: Task<Void, Never>?

    private let lock = NSLock()
    private var keyWaiter: CheckedContinuation<[AgentSignInField: String], Error>?
    private var keys: [AgentSignInField: String]?
    @objc private dynamic var cancelled = false
    @objc private dynamic var deviceCode = false
    private var listener: PasteableLoopback?

    init(taskID: TaskID, provider: AgentProvider, accountID: String? = nil, method: AgentSignInMethod, generation: UInt64 = 0) {
        self.taskID = taskID
        self.provider = provider
        self.accountID = AccountIDs.resolved(accountID, for: provider)
        self.generation = generation
        self.method = method
    }

    var loopback: PasteableLoopback? {
        get { lock.withLock { listener } }
        set { lock.withLock { listener = newValue } }
    }

    @objc dynamic var hasAnnouncedDeviceCode: Bool {
        lock.withLock { deviceCode }
    }

    @objc dynamic var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    @objc dynamic func announcedDeviceCode() {
        lock.withLock { deviceCode = true }
    }

    @objc dynamic func cancel() {
        let waiter = lock.withLock { () -> CheckedContinuation<[AgentSignInField: String], Error>? in
            cancelled = true
            defer { keyWaiter = nil }
            return keyWaiter
        }
        waiter?.resume(throwing: CancellationError())
        loopback?.stop()
        work?.cancel()
    }

    /// Hands the accepted key to the flow, once.
    func deliver(_ values: [AgentSignInField: String]) throws {
        let waiter = try lock.withLock { () throws -> CheckedContinuation<[AgentSignInField: String], Error>? in
            guard keys == nil, !cancelled else { throw ApelinError(.conflict, "该登录已有密钥") }
            keys = values
            defer { keyWaiter = nil }
            return keyWaiter
        }
        waiter?.resume(returning: values)
    }

    func waitForKeys() async throws -> [AgentSignInField: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[AgentSignInField: String], Error>) in
                let early = lock.withLock { () -> Result<[AgentSignInField: String], Error>? in
                    if let keys {
                        return .success(keys)
                    }
                    if cancelled || Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    keyWaiter = continuation
                    return nil
                }
                if let early {
                    continuation.resume(with: early)
                }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> CheckedContinuation<[AgentSignInField: String], Error>? in
                defer { keyWaiter = nil }
                return keyWaiter
            }
            waiter?.resume(throwing: CancellationError())
        }
    }
}
