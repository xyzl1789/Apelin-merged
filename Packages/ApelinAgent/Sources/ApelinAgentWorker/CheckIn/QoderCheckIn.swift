import ApelinAgent
import ApelinProtocol
import CoreFoundation
import Foundation
import KWWKAI

/// Qoder 权益接口只用设备凭据；聊天的 job token 和刷新链路保持原样。
/// 所有网络请求均可注入合成传输，测试不会访问真实账号。
enum QoderCheckIn {
    private static let maximumBodyBytes = 1 << 20
    private static let timeout: TimeInterval = 20

    static func handles(_ platform: CheckInPlatform) -> Bool {
        platform == .qoder || platform == .qoderCN
    }

    static func deviceToken(_ credentials: OAuthCredentials) -> String? {
        if let token = text(credentials, "deviceToken") { return token }
        // 国内 CLI 与旧版导入可能直接用 dt- 聊天，不能把普通 jt- 当作设备票。
        if deviceChat(credentials) || credentials.access.hasPrefix("dt-") {
            return nonempty(credentials.access)
        }
        return nil
    }

    static func refresh(_ platform: CheckInPlatform, credentials: OAuthCredentials,
                        transport: any QuotaHTTPTransport = URLSessionQuotaTransport.shared) async throws -> OAuthCredentials {
        let usesDeviceForChat = deviceChat(credentials) || credentials.access.hasPrefix("dt-")
        let refresh = text(credentials, "deviceRefresh")
            ?? (usesDeviceForChat || credentials.refresh.hasPrefix("drt-") ? nonempty(credentials.refresh) : nil)
        guard let refresh else { throw CheckInProblem(.signedOut, "Qoder 缺少设备续期凭据，请重新登录此账号") }
        let base = try baseURL(platform)
        let root = try await request("POST", url: base.appendingPathComponent("api/v1/deviceToken/refresh"),
                                     headers: ["User-Agent": "Qoder"],
                                     body: try JSONSerialization.data(withJSONObject: ["refresh_token": refresh]), transport: transport)
        guard let token = nonempty(root["device_token"] as? String) ?? nonempty(root["token"] as? String) else {
            throw CheckInProblem(.server, "Qoder 续期响应缺少设备令牌")
        }
        let nextRefresh = nonempty(root["refresh_token"] as? String) ?? refresh
        var renewed = credentials
        renewed.extras["deviceToken"] = .string(token)
        renewed.extras["deviceRefresh"] = .string(nextRefresh)
        if usesDeviceForChat {
            renewed.access = token
            renewed.refresh = nextRefresh
            if let expiry = expiry(root) { renewed.expires = expiry }
        }
        return renewed
    }

    /// 普通聊天续期晚于签到续期返回时，不能回滚已保存的新设备票。
    static func mergingQuotaRenewal(_ renewed: OAuthCredentials, replacing expected: OAuthCredentials,
                                    current: OAuthCredentials) -> OAuthCredentials {
        // 主令牌对已变化说明另一次刷新或登录已先完成，整份旧快照不再适用。
        guard current.access == expected.access, current.refresh == expected.refresh else { return current }
        var merged = renewed
        for key in ["deviceToken", "deviceRefresh"] where current.extras[key] != expected.extras[key] {
            merged.extras[key] = current.extras[key]
        }
        return merged
    }

    static func run(_ platform: CheckInPlatform, credentials: OAuthCredentials,
                    transport: any QuotaHTTPTransport = URLSessionQuotaTransport.shared) async throws -> CheckInResult {
        guard let token = deviceToken(credentials) else {
            throw CheckInProblem(.signedOut, "Qoder 缺少权益接口使用的设备令牌")
        }
        let base = try baseURL(platform)
        var headers = [
            "Accept": "application/json",
            "Authorization": "Bearer \(token)",
            "User-Agent": "Qoder",
            "Cosy-ClientType": "10",
            "Cosy-Version": "0.3.3",
            "Cosy-MachineOS": "arm64_darwin",
            "Cosy-MachineHostname": "iPhone",
        ]
        if let machine = text(credentials, "machineId") { headers["Cosy-MachineId"] = machine }
        let campaignsURL = base.appendingPathComponent("sash/api/v1/me/campaigns")
            .appending(queryItems: [URLQueryItem(name: "clientType", value: "10")])
        let listing = try await request("GET", url: campaignsURL, headers: headers, body: nil, transport: transport)
        // 缺字段、业务拒绝、坏类型都不是「今天没有活动」。
        guard let campaigns = listing["campaigns"] as? [[String: Any]] else {
            throw CheckInProblem(.server, "Qoder 活动列表结构不可识别")
        }
        var claimable: [(id: String, amount: Decimal?)] = []
        var claimedBefore = false
        var seen: Set<String> = []
        guard campaigns.count <= 128 else { throw CheckInProblem(.server, "Qoder 活动数量超出合理上限") }
        for campaign in campaigns {
            guard campaign["actionType"] as? String == "CLAIM_BENEFIT" else { continue }
            guard let state = (campaign["claimStatus"] as? String)?.uppercased(), !state.isEmpty else {
                throw CheckInProblem(.server, "Qoder 积分活动缺少领取状态")
            }
            if state == "CLAIMED" { claimedBefore = true }
            guard state == "CLAIMABLE" else { continue }
            guard let id = nonempty(campaign["campaignId"] as? String), validID(id) else {
                throw CheckInProblem(.server, "Qoder 可领取活动缺少有效标识")
            }
            if seen.insert(id).inserted {
                claimable.append((id, decimal((campaign["benefit"] as? [String: Any])?["amount"])))
            }
        }
        if claimable.isEmpty {
            let balance = await usage(base: base, headers: headers, transport: transport)
            return CheckInResult(platform: platform, outcome: claimedBefore ? .alreadyClaimed : .nothingToDo,
                                 available: balance?.available, used: balance?.used)
        }

        var claimed = 0
        var amount = Decimal.zero
        var amountComplete = true
        var failure: CheckInProblem?
        var details: [CheckInDetail] = []
        for campaign in claimable {
            do {
                let url = base.appendingPathComponent("sash/api/v1/me/campaigns/\(campaign.id)/claim")
                let root = try await request("POST", url: url, headers: headers, body: Data("{}".utf8), transport: transport)
                let gained = decimal((root["benefit"] as? [String: Any])?["amount"]) ?? decimal(root["amount"])
                // 空对象不证明领取成功；只有明确成功码或真实奖励字段才接受。
                guard decimal(root["code"]) == 0 || root["success"] as? Bool == true || (gained ?? 0) > 0 else {
                    throw CheckInProblem(.server, "Qoder 未返回可确认的领取结果")
                }
                claimed += 1
                if let value = gained ?? campaign.amount {
                    amount += value
                } else {
                    amountComplete = false
                }
            } catch let problem as CheckInProblem {
                failure = problem
                details.append(CheckInDetail(title: "Qoder 积分活动", succeeded: false, note: problem.detail))
            } catch is CancellationError { throw CancellationError() }
            catch {
                failure = CheckInProblem(.network, "Qoder 领取请求未能完成")
                details.append(CheckInDetail(title: "Qoder 积分活动", succeeded: false, note: "领取请求未能完成，请稍后核对活动状态"))
            }
        }
        guard claimed > 0 else { throw failure ?? CheckInProblem(.rejected, "Qoder 活动未领取成功") }
        let balance = await usage(base: base, headers: headers, transport: transport)
        return CheckInResult(platform: platform, outcome: .claimed,
                             credit: amountComplete ? encode(amount) : nil,
                             available: balance?.available, used: balance?.used,
                             message: details.isEmpty ? nil : "部分活动尚未领取，请查看明细",
                             details: details.isEmpty ? nil : details)
    }

    private static func baseURL(_ platform: CheckInPlatform) throws -> URL {
        guard handles(platform) else { throw CheckInProblem(.server, "此适配器只处理 Qoder 两站") }
        return URL(string: platform == .qoder ? "https://openapi.qoder.sh" : "https://openapi.qoder.com.cn")!
    }

    private static func request(_ method: String, url: URL, headers: [String: String], body: Data?,
                                transport: any QuotaHTTPTransport) async throws -> [String: Any] {
        try Task.checkCancellation()
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let response: HTTPURLResponse
        let data: Data
        do { (response, data) = try await transport.send(request) }
        catch is CancellationError { throw CancellationError() }
        catch { throw CheckInProblem(.network, "Qoder 网络请求未能完成") }
        try Task.checkCancellation()
        if response.statusCode == 401 || response.statusCode == 403 {
            throw CheckInProblem(.signedOut, "Qoder 鉴权失败 HTTP \(response.statusCode)")
        }
        if response.statusCode == 429 { throw CheckInProblem(.rateLimited, "Qoder 服务端限流") }
        guard (200..<300).contains(response.statusCode) else {
            throw CheckInProblem(.server, "Qoder 请求 HTTP \(response.statusCode)")
        }
        guard data.count <= maximumBodyBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CheckInProblem(.server, "Qoder 响应不可识别或过大")
        }
        if let code = root["code"], !(code is NSNull), decimal(code) != 0 {
            let name = (code as? String)?.uppercased() ?? ""
            let auth = ["TOKEN_EXPIRE", "TOKEN_EXPIRED", "UNAUTHORIZED", "INVALID_TOKEN"].contains(name)
                || decimal(code) == 401 || decimal(code) == 403
            throw CheckInProblem(auth ? .signedOut : .rejected, auth ? "Qoder 设备令牌已失效" : "Qoder 返回业务拒绝")
        }
        if root["success"] as? Bool == false {
            throw CheckInProblem(.rejected, "Qoder 未接受此请求")
        }
        if let error = root["error"], !(error is NSNull), (error as? String)?.isEmpty != true {
            throw CheckInProblem(.rejected, "Qoder 返回错误，不能视为已领取或无活动")
        }
        return root
    }

    private struct Usage {
        var available: String?
        var used: String?
    }

    private static func usage(base: URL, headers: [String: String], transport: any QuotaHTTPTransport) async -> Usage? {
        guard let root = try? await request("GET", url: base.appendingPathComponent("api/v1/me/usage"),
                                          headers: headers, body: nil, transport: transport),
              let user = root["user_quota"] as? [String: Any],
              let addon = root["add_on_quota"] as? [String: Any] else { return nil }
        func sum(_ key: String) -> String? {
            guard let first = decimal(user[key]), let second = decimal(addon[key]) else { return nil }
            return encode(first + second)
        }
        return Usage(available: sum("remaining"), used: sum("used"))
    }

    private static func deviceChat(_ credentials: OAuthCredentials) -> Bool {
        if case .bool(true)? = credentials.extras["deviceChat"] { return true }
        return false
    }

    private static func text(_ credentials: OAuthCredentials, _ key: String) -> String? {
        guard case let .string(value)? = credentials.extras[key] else { return nil }
        return nonempty(value)
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\r"), !trimmed.contains("\n") else { return nil }
        return trimmed
    }

    private static func validID(_ value: String) -> Bool {
        value.count <= 160 && value != "." && value != ".." && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.").contains($0)
        }
    }

    private static func decimal(_ value: Any?) -> Decimal? {
        let string: String
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            string = number.stringValue
        } else if let text = value as? String {
            string = text
        } else { return nil }
        guard string.count <= 64, string.range(of: #"^[0-9]+(?:\.[0-9]+)?$"#, options: .regularExpression) != nil,
              let number = Decimal(string: string, locale: Locale(identifier: "en_US_POSIX")), !number.isNaN else { return nil }
        return number
    }

    private static func encode(_ value: Decimal) -> String { NSDecimalNumber(decimal: value).stringValue }

    private static func expiry(_ root: [String: Any]) -> Int64? {
        if let at = root["expires_at"] as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let date = formatter.date(from: at) ?? ISO8601DateFormatter().date(from: at)
            if let date { return Int64(date.timeIntervalSince1970 * 1000) - 300_000 }
        }
        if let seconds = decimal(root["expires_in"]), seconds > 0, seconds < 31_536_000 {
            return Int64(Date().timeIntervalSince1970 * 1000) + NSDecimalNumber(decimal: seconds * 1000).int64Value - 300_000
        }
        return nil
    }
}
