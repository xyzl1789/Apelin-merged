import Foundation
import KWWKAI
import ApelinProtocol

/// Codex 的订阅窗口与工作区支出分开读取；积分不是美元，月度限额不是余额。
extension QuotaAdapters {
    static func queryCodexOAuth(
        poolID: String,
        provider: AgentProvider,
        accountLabel: String?,
        credentials: OAuthCredentials,
        transport: any QuotaHTTPTransport,
        now: Date,
    ) async throws -> AgentQuotaSnapshot {
        try Task.checkCancellation()
        guard let accountId = resolveCodexAccountID(credentials: credentials) else {
            throw QuotaAdapterError.missingAccountIdentifier
        }
        let endpoints = [
            "https://chatgpt.com/backend-api/wham/usage",
            "https://chatgpt.com/backend-api/codex/usage",
        ]
        var responseData: Data?
        var lastError: Error?
        for endpoint in endpoints {
            try Task.checkCancellation()
            let request = makeCodexRequest(url: URL(string: endpoint)!, accessToken: credentials.access, accountId: accountId)
            do {
                responseData = try await sendChecked(request, transport: transport)
                break
            } catch let error as QuotaAdapterError where error.isPermanentEndpointFailure {
                lastError = error
            }
        }
        try Task.checkCancellation()
        guard let data = responseData else { throw lastError ?? QuotaAdapterError.invalidResponse }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QuotaAdapterError.undecodable
        }

        let rateLimit = (root["rate_limit"] as? [String: Any]) ?? (root["rateLimits"] as? [String: Any])
        let primaryWindows = rateLimit.map { parseCodexRateLimit($0, prefixID: nil, prefixName: nil, now: now) } ?? []
        let rateLimitReached = rateLimit.map {
            (boolValue($0["limit_reached"]) ?? boolValue($0["limitReached"])) == true || boolValue($0["allowed"]) == false
        } ?? false
        var windows = primaryWindows
        if let codeReview = root["code_review_rate_limit"] as? [String: Any] {
            windows.append(contentsOf: parseCodexRateLimit(codeReview, prefixID: "code_review", prefixName: "代码审查", now: now))
        }
        for item in root["additional_rate_limits"] as? [[String: Any]] ?? [] {
            let feature = (item["metered_feature"] as? String) ?? (item["limit_name"] as? String)
            guard let feature, !feature.isEmpty, let limit = item["rate_limit"] as? [String: Any] else { continue }
            windows.append(contentsOf: parseCodexRateLimit(limit, prefixID: feature, prefixName: item["limit_name"] as? String ?? feature, now: now))
        }

        let planName = (root["plan_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isWorkspace = isCodexWorkspacePlan(planName)
        var spendControlReached = false
        var hasIndividualSpendLimit = false
        var balances: [AgentQuotaBalance] = []
        if let spendControl = root["spend_control"] as? [String: Any] {
            spendControlReached = boolValue(spendControl["reached"]) == true
            if let individual = spendControl["individual_limit"] as? [String: Any] {
                let parsed = parseCodexSpendControlLimit(individual, reached: spendControlReached, now: now)
                hasIndividualSpendLimit = parsed.window != nil || parsed.balance != nil
                if let window = parsed.window { windows.append(window) }
                if let balance = parsed.balance { balances.append(balance) }
            }
        }

        let credits = root["credits"] as? [String: Any]
        let hasCredits = credits.flatMap { boolValue($0["has_credits"]) } ?? false
        let unlimited = credits.flatMap { boolValue($0["unlimited"]) } ?? false
        let overageLimitReached = credits.flatMap { boolValue($0["overage_limit_reached"]) } ?? false
        var creditBalance = credits.flatMap { decimalValue($0["balance"]) }
        let needsBalance = creditBalance == nil && !unlimited && (hasCredits || isWorkspace)
        let needsMonthly = !hasIndividualSpendLimit && isWorkspace
        if needsBalance || needsMonthly {
            async let fetchedBalance = fetchCodexWorkspaceRemainingBalance(
                enabled: needsBalance, accountId: accountId, accessToken: credentials.access, transport: transport,
            )
            async let fetchedMonthly = fetchCodexWorkspaceMonthlyUsage(
                enabled: needsMonthly, accountId: accountId, accessToken: credentials.access, transport: transport,
            )
            let (workspaceBalance, monthlyUsage) = try await (fetchedBalance, fetchedMonthly)
            try Task.checkCancellation()
            if let workspaceBalance { creditBalance = workspaceBalance }
            if let monthlyUsage {
                if let limit = monthlyUsage.limit, limit >= 0 {
                    let used = monthlyUsage.used.map { max(0, $0) }
                    let remaining = used.map { max(0, limit - $0) }
                    let capped = spendControlReached || limit == 0 || remaining == 0
                    if limit > 0, let used {
                        windows.append(AgentQuotaWindow(
                            id: "spendControl", label: "每月支出上限",
                            usedPercent: spendControlReached ? 100 : min(100, (used / limit) * 100),
                            status: capped ? "reached" : nil,
                        ))
                    }
                    balances.append(AgentQuotaBalance(
                        id: "codex-spend-control", unitLabel: monthlyUsage.unitLabel, isAvailable: !capped,
                        total: limit, used: used, remaining: remaining, label: "每月支出上限",
                    ))
                } else if let used = monthlyUsage.used {
                    balances.append(AgentQuotaBalance(
                        id: "codex-monthly-usage", unitLabel: monthlyUsage.unitLabel, isAvailable: !spendControlReached,
                        used: max(0, used), isUnlimited: true, label: "本月用量",
                    ))
                }
            }
        }
        let creditsAvailable = !overageLimitReached && (unlimited || (creditBalance.map { $0 > 0 } ?? hasCredits))
        if hasCredits || unlimited || creditBalance != nil {
            balances.append(AgentQuotaBalance(
                id: "codex-credits", currency: isWorkspace ? nil : "USD", unitLabel: isWorkspace ? "积分" : nil,
                isAvailable: creditsAvailable, total: creditBalance, remaining: creditBalance,
                isUnlimited: unlimited && !overageLimitReached, label: isWorkspace ? "工作区积分" : "额外额度",
            ))
        }

        let reachedKind = (root["rate_limit_reached_type"] as? [String: Any])?["type"] as? String
        let hasReachedType = reachedKind != nil && reachedKind != "unknown"
        let spendLimitExhausted = balances.contains { $0.id == "codex-spend-control" && !$0.isAvailable }
            || windows.contains { $0.id == "spendControl" && $0.usedPercent >= 100 }
        let exhausted = spendControlReached || spendLimitExhausted || hasReachedType
            || ((rateLimitReached || primaryWindows.contains { $0.usedPercent >= 100 }) && !creditsAvailable)
        let hasFigures = !windows.isEmpty || !balances.isEmpty
        let status: AgentQuotaStatus = exhausted ? .exhausted : (hasFigures ? .available : .error)
        return AgentQuotaSnapshot(
            poolID: poolID, provider: provider, accountLabel: accountLabel,
            kind: windows.isEmpty && !balances.isEmpty ? .balance : .window, source: .activeAPI, status: status,
            balances: balances, windows: windows, planName: planName,
            billingURL: QuotaPoolIdentity.billingURL(for: provider), updatedAt: now,
            errorSummary: status == .error ? "服务商未返回用量窗口或积分余额。" : nil,
        )
    }

    private struct CodexMonthlyUsage: Sendable {
        var unitLabel: String
        var limit: Decimal?
        var used: Decimal?
    }

    private static func makeCodexRequest(url: URL, accessToken: String, accountId: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("codex_cli_rs", forHTTPHeaderField: "User-Agent")
        request.setValue("codex_cli_rs", forHTTPHeaderField: "Originator")
        request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private static func resolveCodexAccountID(credentials: OAuthCredentials) -> String? {
        if case let .string(stored)? = credentials.extras["accountId"], let id = sanitizedCodexAccountID(stored) { return id }
        if let id = sanitizedCodexAccountID(OpenAICodexOAuthProvider.extractAccountId(fromJWT: credentials.access)) { return id }
        let parts = credentials.access.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload.append("=") }
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return sanitizedCodexAccountID(object["https://api.openai.com/auth/account_id"] as? String)
            ?? sanitizedCodexAccountID(object["account_id"] as? String)
    }

    private static func sanitizedCodexAccountID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              !trimmed.hasPrefix("org-"),
              trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        else { return nil }
        return trimmed
    }

    static func isCodexWorkspacePlan(_ planName: String?) -> Bool {
        guard let plan = planName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !plan.isEmpty else { return false }
        if ["team", "business", "enterprise", "education", "edu", "edu_plus", "edu_pro", "free_workspace", "ent26", "quorum", "k12", "sci", "sci_plus"].contains(plan) { return true }
        return plan.contains("team") || plan.contains("business") || plan.contains("enterprise") || plan.contains("workspace")
    }

    /// 附加接口可能对普通成员不可见；失败不抹掉已读到的窗口，但取消必须传递。
    private static func codexSupplement(_ request: URLRequest, transport: any QuotaHTTPTransport) async throws -> Data? {
        try Task.checkCancellation()
        do {
            let data = try await sendChecked(request, transport: transport)
            try Task.checkCancellation()
            return data
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            try Task.checkCancellation()
            return nil
        }
    }

    private static func fetchCodexWorkspaceRemainingBalance(
        enabled: Bool, accountId: String, accessToken: String, transport: any QuotaHTTPTransport,
    ) async throws -> Decimal? {
        guard enabled, let url = URL(string: "https://chatgpt.com/backend-api/accounts/\(accountId)/remaining_balance") else { return nil }
        let request = makeCodexRequest(url: url, accessToken: accessToken, accountId: accountId)
        guard let data = try await codexSupplement(request, transport: transport),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let nested = root["data"] as? [String: Any]
        return [root["balance"], root["remaining_balance"], nested?["balance"], nested?["remaining_balance"]].lazy.compactMap(decimalValue).first
    }

    private static func fetchCodexWorkspaceMonthlyUsage(
        enabled: Bool, accountId: String, accessToken: String, transport: any QuotaHTTPTransport,
    ) async throws -> CodexMonthlyUsage? {
        guard enabled,
              let url = URL(string: "https://chatgpt.com/backend-api/accounts/\(accountId)/spend-controls/current-user/monthly-usage?supports_usage_limit_modes=true")
        else { return nil }
        let request = makeCodexRequest(url: url, accessToken: accessToken, accountId: accountId)
        guard let data = try await codexSupplement(request, transport: transport),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let rawUnit = (root["balance_unit"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let unit: String
        if let rawUnit, !rawUnit.isEmpty, rawUnit != "credit", rawUnit != "credits" { unit = rawUnit }
        else { unit = "积分" }
        let limit = (root["effective_monthly_limit"] as? [String: Any]).flatMap { decimalValue($0["limit"]) }
        let used = decimalValue(root["current_month_usage"])
        guard limit != nil || used != nil else { return nil }
        return CodexMonthlyUsage(unitLabel: unit, limit: limit, used: used)
    }

    private static func parseCodexSpendControlLimit(
        _ detail: [String: Any], reached: Bool, now: Date,
    ) -> (window: AgentQuotaWindow?, balance: AgentQuotaBalance?) {
        let limit = decimalValue(detail["limit"])
        let used = decimalValue(detail["used"])
        let remaining = decimalValue(detail["remaining"]) ?? limit.flatMap { limit in used.map { max(0, limit - $0) } }
        let percent: Decimal?
        if reached { percent = 100 }
        else if let limit, limit > 0, let used { percent = min(100, max(0, (used / limit) * 100)) }
        else if let value = decimalValue(detail["used_percent"]) { percent = min(100, max(0, value)) }
        else if let value = decimalValue(detail["remaining_percent"]) { percent = min(100, max(0, 100 - value)) }
        else { percent = nil }
        let resetAt = parseTimestamp(detail["reset_at"])
            ?? intValue(detail["reset_after_seconds"]).flatMap { $0 >= 0 ? now.addingTimeInterval(TimeInterval($0)) : nil }
        let capped = reached || (remaining ?? limit).map { $0 <= 0 } == true || percent == 100
        let window = percent.map {
            AgentQuotaWindow(id: "spendControl", label: "每月支出上限", usedPercent: $0, resetsAt: resetAt, status: capped ? "reached" : nil)
        }
        let balance: AgentQuotaBalance?
        if limit != nil || used != nil || remaining != nil {
            balance = AgentQuotaBalance(
                id: "codex-spend-control", unitLabel: "积分", isAvailable: !capped,
                total: limit, used: used, remaining: remaining, label: "每月支出上限",
            )
        } else { balance = nil }
        return (window, balance)
    }

    private static func parseCodexRateLimit(
        _ limit: [String: Any], prefixID: String?, prefixName: String?, now: Date,
    ) -> [AgentQuotaWindow] {
        let slots: [(String, [String: Any]?)] = [
            ("primary", (limit["primary_window"] as? [String: Any]) ?? (limit["primary"] as? [String: Any])),
            ("secondary", (limit["secondary_window"] as? [String: Any]) ?? (limit["secondary"] as? [String: Any])),
        ]
        var result: [AgentQuotaWindow] = []
        for (slot, object) in slots {
            guard let object else { continue }
            let remaining = decimalValue(object["remaining_percent"]) ?? decimalValue(object["remainingPercent"])
            let used = decimalValue(object["used_percent"]) ?? decimalValue(object["usedPercent"]) ?? remaining.map { 100 - $0 }
            guard let used else { continue }
            let minutes = intValue(object["window_duration_mins"]) ?? intValue(object["windowDurationMins"])
            let seconds = intValue(object["limit_window_seconds"]) ?? minutes.flatMap { (0...(Int.max / 60)).contains($0) ? $0 * 60 : nil }
            if let seconds, seconds <= 0 { continue }
            let resetAfter = intValue(object["reset_after_seconds"]) ?? intValue(object["resetAfterSeconds"])
            let resetAt = parseTimestamp(object["reset_at"]) ?? parseTimestamp(object["resetsAt"])
                ?? resetAfter.flatMap { $0 >= 0 ? now.addingTimeInterval(TimeInterval($0)) : nil }
            let id: String
            let label: String
            if let prefixID {
                id = "\(prefixID):\(slot)"
                label = windowDisplayLabel(seconds: seconds, prefix: prefixName ?? prefixID, fallbackSlot: slot)
            } else {
                switch seconds {
                case 18000: id = "fiveHour"; label = "5 小时窗口"
                case 604_800: id = "sevenDay"; label = "每周窗口"
                default: id = slot; label = windowDisplayLabel(seconds: seconds, prefix: nil, fallbackSlot: slot)
                }
            }
            result.append(AgentQuotaWindow(id: id, label: label, usedPercent: used, windowSeconds: seconds, resetsAt: resetAt))
        }
        return result
    }
}
