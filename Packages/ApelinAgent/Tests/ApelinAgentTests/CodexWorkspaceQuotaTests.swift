@testable import ApelinAgent
import Foundation
import KWWKAI
import ApelinProtocol
import Testing

@Suite("Codex 工作区额度", .serialized)
struct CodexWorkspaceQuotaTests {
    private final class Transport: QuotaHTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        private let handler: @Sendable (URLRequest) async throws -> (Int, String)
        init(_ handler: @escaping @Sendable (URLRequest) async throws -> (Int, String)) { self.handler = handler }
        var requestedPaths: [String] { lock.withLock { paths } }
        func send(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
            let url = request.url!
            lock.withLock { paths.append(url.path) }
            #expect(url.host == "chatgpt.com")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-access" || request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer e30.") == true)
            #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "acct-test")
            let (status, body) = try await handler(request)
            return (HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!, Data(body.utf8))
        }
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var credentials: OAuthCredentials {
        OAuthCredentials(access: "synthetic-access", refresh: "", expires: .max, extras: ["accountId": .string("acct-test")])
    }
    private func query(_ transport: Transport, credentials: OAuthCredentials? = nil) async throws -> AgentQuotaSnapshot {
        try await QuotaAdapters.query(
            provider: .openAICodex, poolID: "oauth:openai-codex#2", accountLabel: "合成账号", credentials: credentials ?? self.credentials,
            usesAPIKey: false, cachedRelayProbe: nil, transport: transport, now: now,
        ).snapshot
    }

    @Test
    func `工作区并发补充积分和月度限额且不标为美元`() async throws {
        let transport = Transport { request in
            switch request.url!.path {
            case "/backend-api/wham/usage":
                return (200, #"{"plan_type":"business","rate_limit":{"primary_window":{"used_percent":18,"limit_window_seconds":18000}}}"#)
            case "/backend-api/accounts/acct-test/remaining_balance":
                return (200, #"{"data":{"remaining_balance":"123.45"}}"#)
            case "/backend-api/accounts/acct-test/spend-controls/current-user/monthly-usage":
                #expect(request.url?.query == "supports_usage_limit_modes=true")
                return (200, #"{"balance_unit":"credits","effective_monthly_limit":{"limit":"1000"},"current_month_usage":"250"}"#)
            default: Issue.record("访问了意外的额度端点"); return (404, "{}")
            }
        }
        let snapshot = try await query(transport)
        #expect(transport.requestedPaths.count == 3)
        #expect(snapshot.status == .available)
        #expect(snapshot.poolID == "oauth:openai-codex#2")
        let balance = try #require(snapshot.balances.first { $0.id == "codex-credits" })
        #expect(balance.currency == nil)
        #expect(balance.unitLabel == "积分")
        #expect(balance.remaining == Decimal(string: "123.45"))
        let monthly = try #require(snapshot.balances.first { $0.id == "codex-spend-control" })
        #expect(monthly.total == 1000)
        #expect(monthly.used == 250)
        #expect(monthly.remaining == 750)
        #expect(snapshot.windows.first { $0.id == "spendControl" }?.usedPercent == 25)
    }

    @Test
    func `主响应已有个人支出上限时不重复请求月度用量`() async throws {
        let transport = Transport { request in
            #expect(request.url?.path == "/backend-api/wham/usage")
            return (200, #"{"plan_type":"team","credits":{"has_credits":true,"balance":"50"},"spend_control":{"reached":false,"individual_limit":{"limit":200,"used":50,"reset_after_seconds":90}}}"#)
        }
        let snapshot = try await query(transport)
        #expect(transport.requestedPaths.count == 1)
        #expect(snapshot.windows.first?.usedPercent == 25)
        #expect(snapshot.windows.first?.resetsAt == now.addingTimeInterval(90))
        #expect(snapshot.balances.first { $0.id == "codex-spend-control" }?.remaining == 150)
    }

    @Test(arguments: ["0", "25"])
    func `月度支出耗尽不能被工作区剩余积分掩盖`(limit: String) async throws {
        let transport = Transport { request in
            if request.url?.path == "/backend-api/wham/usage" {
                return (200, #"{"plan_type":"enterprise","credits":{"has_credits":true,"balance":"1000"}}"#)
            }
            return (200, "{\"balance_unit\":\"credits\",\"effective_monthly_limit\":{\"limit\":\(limit)},\"current_month_usage\":25}")
        }
        let snapshot = try await query(transport)
        #expect(snapshot.status == .exhausted)
        #expect(snapshot.balances.first { $0.id == "codex-credits" }?.isAvailable == true)
        #expect(snapshot.balances.first { $0.id == "codex-spend-control" }?.isAvailable == false)
    }

    @Test
    func `附加接口不可用时保留主接口的窗口`() async throws {
        let transport = Transport { request in
            if request.url?.path == "/backend-api/wham/usage" {
                return (200, #"{"plan_type":"education","rate_limit":{"primary_window":{"used_percent":12,"limit_window_seconds":18000}}}"#)
            }
            return (403, "{}")
        }
        let snapshot = try await query(transport)
        #expect(snapshot.status == .available)
        #expect(snapshot.windows.first?.usedPercent == 12)
        #expect(snapshot.balances.isEmpty)
    }

    @Test
    func `普通个人套餐不探测工作区端点且代码审查耗尽不等于主额度耗尽`() async throws {
        let transport = Transport { _ in
            (200, #"{"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":5,"limit_window_seconds":18000}},"code_review_rate_limit":{"primary_window":{"used_percent":100,"limit_window_seconds":604800}}}"#)
        }
        let snapshot = try await query(transport)
        #expect(transport.requestedPaths.count == 1)
        #expect(snapshot.status == .available)
        #expect(snapshot.windows.first { $0.id == "code_review:primary" }?.usedPercent == 100)
    }

    @Test
    func `主端点明确不支持时才使用兼容端点`() async throws {
        let transport = Transport { request in
            if request.url?.path == "/backend-api/wham/usage" { return (404, "{}") }
            #expect(request.url?.path == "/backend-api/codex/usage")
            return (200, #"{"rateLimits":{"primary":{"remainingPercent":65,"windowDurationMins":300,"resetAfterSeconds":60}}}"#)
        }
        let snapshot = try await query(transport)
        #expect(transport.requestedPaths == ["/backend-api/wham/usage", "/backend-api/codex/usage"])
        #expect(snapshot.windows.first?.id == "fiveHour")
        #expect(snapshot.windows.first?.usedPercent == 35)
        #expect(snapshot.windows.first?.resetsAt == now.addingTimeInterval(60))
    }

    @Test(arguments: [401, 403, 429, 500])
    func `鉴权限流和临时故障不触发端点回退`(status: Int) async throws {
        let transport = Transport { _ in (status, "{}") }
        do {
            _ = try await query(transport)
            Issue.record("失败的主接口不应返回成功")
        } catch is QuotaAdapterError {}
        #expect(transport.requestedPaths.count == 1)
    }

    @Test
    func `空响应不显示可用或伪造零余额`() async throws {
        let snapshot = try await query(Transport { _ in (200, "{}") })
        #expect(snapshot.status == .error)
        #expect(snapshot.balances.isEmpty)
        #expect(snapshot.windows.isEmpty)
        #expect(snapshot.errorSummary != nil)
    }

    @Test
    func `无限额度仍受明确超额限制影响`() async throws {
        let snapshot = try await query(Transport { _ in
            (200, #"{"rate_limit":{"allowed":false},"credits":{"unlimited":true,"overage_limit_reached":true}}"#)
        })
        #expect(snapshot.status == .exhausted)
        #expect(snapshot.balances.first?.isUnlimited == false)
        #expect(snapshot.balances.first?.isAvailable == false)
    }

    @Test
    func `额外积分允许主窗口耗尽后继续而显式支出封顶优先`() async throws {
        for reached in [false, true] {
            let transport = Transport { _ in
                (200, "{\"rate_limit\":{\"limit_reached\":true,\"primary_window\":{\"used_percent\":100}},\"credits\":{\"has_credits\":true,\"balance\":30},\"spend_control\":{\"reached\":\(reached)}}")
            }
            #expect(try await query(transport).status == (reached ? .exhausted : .available))
        }
    }

    @Test
    func `工作区只有月用量时保留实际数字而不推测剩余`() async throws {
        let transport = Transport { request in
            if request.url?.path == "/backend-api/wham/usage" { return (200, #"{"plan_type":"free_workspace"}"#) }
            if request.url?.path.hasSuffix("remaining_balance") == true { return (404, "{}") }
            return (200, #"{"balance_unit":"credits","current_month_usage":"19.75"}"#)
        }
        let snapshot = try await query(transport)
        #expect(snapshot.status == .available)
        #expect(snapshot.balances.first?.id == "codex-monthly-usage")
        #expect(snapshot.balances.first?.used == Decimal(string: "19.75"))
        #expect(snapshot.balances.first?.remaining == nil)
    }

    @Test(arguments: ["org-invalid", "acct/../../other", "acct?query", "acct\r\nheader", ""])
    func `拒绝把组织标识或非法路径当作账号发出`(identifier: String) async throws {
        let transport = Transport { _ in Issue.record("非法标识不应产生网络请求"); return (200, "{}") }
        let credentials = OAuthCredentials(access: "synthetic-access", refresh: "", expires: .max, extras: ["accountId": .string(identifier)])
        do {
            _ = try await query(transport, credentials: credentials)
            Issue.record("非法账号应返回缺少标识")
        } catch QuotaAdapterError.missingAccountIdentifier {}
        #expect(transport.requestedPaths.isEmpty)
    }

    @Test(arguments: ["account_id", "https://api.openai.com/auth/account_id"])
    func `兼容JWT中的账号声明但不校验或持久化令牌`(claim: String) async throws {
        let payload = try JSONSerialization.data(withJSONObject: [claim: "acct-test"])
            .base64EncodedString().replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let credentials = OAuthCredentials(access: "e30.\(payload).signature", refresh: "", expires: .max)
        let snapshot = try await query(Transport { _ in (200, #"{"rate_limit":{"primary_window":{"used_percent":1}}}"#) }, credentials: credentials)
        #expect(snapshot.windows.first?.usedPercent == 1)
    }

    @Test
    func `附加接口抛取消不会伪装成额度成功`() async throws {
        let transport = Transport { request in
            if request.url?.path == "/backend-api/wham/usage" {
                return (200, #"{"plan_type":"business","rate_limit":{"primary_window":{"used_percent":5}}}"#)
            }
            throw CancellationError()
        }
        do {
            _ = try await query(transport)
            Issue.record("取消应向上传递")
        } catch is CancellationError {}
    }

    @Test
    func `空刷新保留旧数字及原成功时间但不伪装成新成功`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root.home) }
        let store = QuotaCacheStore(dataRoot: root)
        let pool = "oauth:openai-codex#2"
        let original = AgentQuotaSnapshot(poolID: pool, provider: .openAICodex, kind: .window, source: .activeAPI, status: .available,
            windows: [AgentQuotaWindow(id: "fiveHour", label: "5 小时", usedPercent: 21)], updatedAt: now.addingTimeInterval(-100))
        store.upsertPool(PersistedQuotaPool(poolID: pool, snapshot: original))
        let empty = AgentQuotaSnapshot(poolID: pool, provider: .openAICodex, kind: .window, source: .activeAPI, status: .error,
            updatedAt: now, errorSummary: "没有用量数据")
        store.upsertPool(PersistedQuotaPool(poolID: pool, snapshot: empty), preserveUsageOnEmptyRefresh: true)
        let cached = try #require(store.pool(for: pool)?.snapshot)
        #expect(cached.windows == original.windows)
        #expect(cached.updatedAt == original.updatedAt)
        #expect(cached.status == .error)
    }

    @Test
    func `请求期间到达的被动数字不会被空主动响应覆盖`() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root.home) }
        let store = QuotaCacheStore(dataRoot: root)
        let pool = "oauth:openai-codex#2"
        let observedAt = now.addingTimeInterval(1)
        let transport = Transport { _ in
            store.mergePassiveUpdate(poolID: pool, provider: .openAICodex, accountLabel: nil,
                windows: [AgentQuotaWindow(id: "fiveHour", label: "5 小时", usedPercent: 37)], balances: [],
                planName: "pro", isExhausted: false, now: observedAt)
            return (200, "{}")
        }
        let clock = now
        let coordinator = QuotaCoordinator(store: store, transport: transport, clock: { clock })
        let account = QuotaAccountDescriptor(provider: .openAICodex, storeID: "openai-codex#2", accountLabel: nil, credentials: credentials, usesAPIKey: false)
        let snapshot = await coordinator.snapshot(for: account, mode: .attentionGated, foreground: true, force: false)
        #expect(snapshot.windows.first?.usedPercent == 37)
        #expect(snapshot.updatedAt == observedAt)
        #expect(snapshot.status == .available)
    }

    @Test
    func `只含套餐名的被动缓存不阻塞主动查询`() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root.home) }
        let store = QuotaCacheStore(dataRoot: root)
        let pool = "oauth:openai-codex#2"
        store.mergePassiveUpdate(poolID: pool, provider: .openAICodex, accountLabel: nil, windows: [], balances: [],
            planName: "pro", isExhausted: false, now: now)
        let transport = Transport { _ in (200, #"{"rate_limit":{"primary_window":{"used_percent":18}}}"#) }
        let clock = now
        let coordinator = QuotaCoordinator(store: store, transport: transport, clock: { clock })
        let account = QuotaAccountDescriptor(provider: .openAICodex, storeID: "openai-codex#2", accountLabel: nil, credentials: credentials, usesAPIKey: false)
        let snapshot = await coordinator.snapshot(for: account, mode: .attentionGated, foreground: true, force: false)
        #expect(transport.requestedPaths.count == 1)
        #expect(snapshot.windows.first?.usedPercent == 18)
    }

    @Test
    func `工作区响应头使用积分并保护超大窗口数值`() throws {
        let observation = try #require(PassiveQuotaHeaderParser.parse(storeID: "openai-codex", statusCode: 200, headers: [
            "x-codex-plan-type": "business",
            "x-codex-primary-used-percent": "100",
            "x-codex-primary-window-minutes": String(Int.max),
            "x-codex-credits-has-credits": "true",
            "x-codex-credits-balance": "20.5",
        ], now: now))
        #expect(observation.windows.first?.windowSeconds == nil)
        #expect(observation.balances.first?.currency == nil)
        #expect(observation.balances.first?.unitLabel == "积分")
        #expect(!observation.isExhausted)
    }

    private func makeRoot() throws -> ApelinDataRoot {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-quota-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        return ApelinDataRoot(home: home)
    }

    @Test(arguments: ["business", "team", "enterprise", "education", "edu_plus", "free_workspace", "ent26", "quorum", "k12", "sci_plus"])
    func `识别工作区套餐`(plan: String) {
        #expect(QuotaAdapters.isCodexWorkspacePlan(plan))
        #expect(!QuotaAdapters.isCodexWorkspacePlan("pro"))
        #expect(!QuotaAdapters.isCodexWorkspacePlan(nil))
    }
}
