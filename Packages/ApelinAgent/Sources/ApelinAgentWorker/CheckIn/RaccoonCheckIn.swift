import ApelinAgent
import ApelinProtocol
import Foundation
import KWWKAI

/// 每日积分由用户在官网完成验证和领取。这里只查登录账号的当日状态，
/// 不传浏览器会话，不把响应原文或网络错误带回 App。
enum RaccoonCheckIn {
    private struct Response: Decodable {
        let code: Int
        let data: Settings?

        struct Settings: Decodable {
            let dailyPointClaim: Claim?
        }

        struct Claim: Decodable {
            let enabled: Bool
            let status: String?
            let businessDateTimestamp: Int64?
        }
    }

    static func run(_ credentials: OAuthCredentials,
                    transport: any QuotaHTTPTransport = URLSessionQuotaTransport.shared,
                    clock: @Sendable () -> Date = { Date() }) async -> CheckInResult {
        guard validHeader(credentials.access),
              case let .string(office)? = credentials.extras[RaccoonOAuth.officeIdentityExtra],
              validHeader(office) else { return failure(.signedOut) }
        guard let url = URL(string: RaccoonOAuth.origin + "/api/web/office/v3/setting_info") else { return failure(.server) }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(credentials.access)", forHTTPHeaderField: "Authorization")
        request.setValue(office, forHTTPHeaderField: "X-Org-Code")
        request.setValue("zh", forHTTPHeaderField: "X-Raccoon-Language")
        request.setValue("desktop-windows", forHTTPHeaderField: "X-Client-Platform")
        let started = clock()
        do {
            let (response, data) = try await transport.send(request)
            let now = clock()
            guard CheckInPlatform.raccoon.checkInCalendar.isDate(started, inSameDayAs: now) else {
                return CheckInResult(platform: .raccoon, outcome: .failed, reason: .server, updatedAt: started)
            }
            return result(status: response.statusCode, data: data, now: now)
        } catch { return failure(.network) }
    }

    static func result(status: Int, data: Data, now: Date) -> CheckInResult {
        if status == 429 { return failure(.rateLimited) }
        if status == 401 { return failure(.signedOut) }
        if status == 403 { return failure(.rejected) }
        guard status == 200, data.count <= 1 << 20 else { return failure(.server) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let reply = try? decoder.decode(Response.self, from: data) else { return failure(.server) }
        switch reply.code {
        case 0: break
        case 200001, 200003, 200012: return failure(.signedOut)
        case 200109, 200429: return failure(.rateLimited)
        default: return failure(.rejected)
        }
        guard let claim = reply.data?.dailyPointClaim else { return failure(.server) }
        // 有业务日期时必须是北京今天。兼容 Unix 秒与毫秒，缺失日期时只认明确的状态。
        if let stamp = claim.businessDateTimestamp {
            let seconds = stamp >= 1_000_000_000_000 ? Double(stamp) / 1000 : Double(stamp)
            let date = Date(timeIntervalSince1970: seconds)
            guard CheckInPlatform.raccoon.checkInCalendar.isDate(date, inSameDayAs: now) else { return failure(.server) }
        }
        guard claim.enabled else { return CheckInResult(platform: .raccoon, outcome: .nothingToDo, updatedAt: now) }
        switch claim.status {
        case "claimable": return CheckInResult(platform: .raccoon, outcome: .claimable, updatedAt: now)
        case "claimed": return CheckInResult(platform: .raccoon, outcome: .alreadyClaimed, updatedAt: now)
        default: return failure(.server)
        }
    }

    private static func validHeader(_ value: String) -> Bool {
        !value.isEmpty && value.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.union(.controlCharacters)) == nil
    }

    private static func failure(_ reason: CheckInReason) -> CheckInResult {
        CheckInResult(platform: .raccoon, outcome: .failed, reason: reason)
    }
}
