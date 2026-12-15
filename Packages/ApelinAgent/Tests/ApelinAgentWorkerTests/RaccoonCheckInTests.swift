import ApelinAgent
@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

/// 所有凭据与响应均为合成值，不访问真实账号或领取端点。
@Suite("小浣熊官网领取状态", .serialized)
struct RaccoonCheckInTests {
    private final class Transport: QuotaHTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [URLRequest] = []
        private let response: @Sendable (URLRequest) throws -> (Int, String)
        init(_ response: @escaping @Sendable (URLRequest) throws -> (Int, String)) { self.response = response }
        var requests: [URLRequest] { lock.withLock { recorded } }
        func send(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
            lock.withLock { recorded.append(request) }
            let (status, text) = try response(request)
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!, Data(text.utf8))
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var dates: [Date]
        init(_ dates: [Date]) { self.dates = dates }
        func next() -> Date { lock.withLock { dates.removeFirst() } }
    }

    private static func credentials(token: String = "synthetic-access", office: String = "synthetic-office") -> OAuthCredentials {
        OAuthCredentials(access: token, refresh: "", expires: .max,
                         extras: [RaccoonOAuth.officeIdentityExtra: .string(office)])
    }

    @Test func `只读已登录账号的状态且绝不调用领取和账单接口`() async throws {
        for (status, expected) in [("claimable", CheckInOutcome.claimable), ("claimed", .alreadyClaimed)] {
            let transport = Transport { request in
                #expect(request.url?.absoluteString == "https://xiaohuanxiong.com/api/web/office/v3/setting_info")
                #expect(request.httpMethod == "GET" && request.httpBody == nil)
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-access")
                #expect(request.value(forHTTPHeaderField: "X-Org-Code") == "synthetic-office")
                #expect(request.value(forHTTPHeaderField: "X-Raccoon-Language") == "zh")
                #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
                return (200, "{\"code\":0,\"data\":{\"daily_point_claim\":{\"enabled\":true,\"status\":\"\(status)\"}}}")
            }
            let result = await RaccoonCheckIn.run(Self.credentials(), transport: transport)
            #expect(result.outcome == expected)
            #expect(result.credit == nil && result.available == nil && result.used == nil && result.total == nil)
            #expect(!result.shouldRefreshQuota)
            #expect(transport.requests.count == 1)
        }
    }

    @Test func `缺凭据和非法请求头在发送前失败`() async {
        let transport = Transport { _ in Issue.record("不应发送请求"); return (200, "{}") }
        let missing = OAuthCredentials(access: "synthetic-access", refresh: "", expires: .max)
        for credential in [missing, Self.credentials(token: ""), Self.credentials(office: ""),
                           Self.credentials(token: "bad\r\nheader"), Self.credentials(office: "bad\nheader")] {
            let result = await RaccoonCheckIn.run(credential, transport: transport)
            #expect(result.outcome == .failed && result.reason == .signedOut)
        }
        #expect(transport.requests.isEmpty)
    }

    @Test func `明确关闭时没有奖励但未知字段和空响应不能算已领取`() {
        let now = Date()
        let disabled = RaccoonCheckIn.result(status: 200,
            data: Data(#"{"code":0,"data":{"daily_point_claim":{"enabled":false,"status":"claimed"}}}"#.utf8), now: now)
        #expect(disabled.outcome == .nothingToDo && !disabled.isDone)
        for text in ["{}", "", "<html>失败</html>", #"{"code":0,"data":{}}"#,
                     #"{"code":0,"data":{"daily_point_claim":null}}"#,
                     #"{"code":0,"data":{"daily_point_claim":{"enabled":true}}}"#,
                     #"{"code":0,"data":{"daily_point_claim":{"enabled":"true","status":"claimed"}}}"#,
                     #"{"code":0,"data":{"daily_point_claim":{"enabled":true,"status":"future-status"}}}"#,
                     #"{"code":0,"data":{"daily_point_claim":{"enabled":true,"status":"claimed","business_date_timestamp":"bad"}}}"#] {
            let result = RaccoonCheckIn.result(status: 200, data: Data(text.utf8), now: now)
            #expect(result.outcome == .failed && result.reason == .server)
        }
        let oversized = RaccoonCheckIn.result(status: 200, data: Data(repeating: 32, count: (1 << 20) + 1), now: now)
        #expect(oversized.reason == .server)
    }

    @Test func `业务日期秒和毫秒都校验北京今天而昨日记录不计完成`() throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-15T03:00:00Z"))
        for multiplier in [Int64(1), 1000] {
            for (date, expected) in [(now, CheckInOutcome.alreadyClaimed), (now.addingTimeInterval(-86_400), .failed)] {
                let stamp = Int64(date.timeIntervalSince1970) * multiplier
                let text = "{\"code\":0,\"data\":{\"daily_point_claim\":{\"enabled\":true,\"status\":\"claimed\",\"business_date_timestamp\":\(stamp)}}}"
                let result = RaccoonCheckIn.result(status: 200, data: Data(text.utf8), now: now)
                #expect(result.outcome == expected)
            }
        }
    }

    @Test func `跨北京零点的迟到成功不能写成新一天已领取`() async throws {
        let midnight = try #require(ISO8601DateFormatter().date(from: "2026-12-14T16:00:00Z"))
        let clock = Clock([midnight.addingTimeInterval(-1), midnight])
        let transport = Transport { _ in (200, #"{"code":0,"data":{"daily_point_claim":{"enabled":true,"status":"claimed"}}}"#) }
        let result = await RaccoonCheckIn.run(Self.credentials(), transport: transport, clock: { clock.next() })
        #expect(result.outcome == .failed && !result.isDone)
        #expect(!result.isCurrentDay(at: midnight))
    }

    @Test func `鉴权限流拒绝和网络异常只返回安全原因`() async throws {
        for (status, text, reason) in [(401, "synthetic-secret", CheckInReason.signedOut), (403, "", .rejected),
                                       (429, "", .rateLimited), (502, "", .server),
                                       (200, #"{"code":200003}"#, .signedOut),
                                       (200, #"{"code":200109,"message":"synthetic-secret"}"#, .rateLimited),
                                       (200, #"{"code":999,"data":{"daily_point_claim":{"enabled":true,"status":"claimed"}}}"#, .rejected)] {
            let result = await RaccoonCheckIn.run(Self.credentials(), transport: Transport { _ in (status, text) })
            #expect(result.outcome == .failed && result.reason == reason)
            #expect(result.message == nil && result.details == nil)
            #expect(!(try String(decoding: JSONEncoder().encode(result), as: UTF8.self)).contains("synthetic-secret"))
        }
        let network = await RaccoonCheckIn.run(Self.credentials(), transport: Transport { _ in throw CocoaError(.fileReadUnknown) })
        #expect(network.outcome == .failed && network.reason == .network && network.message == nil)
    }

    @Test func `缓存分别绑定账号授权与组织且北京旧日结果不能沿用`() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let target = CheckInTarget(platform: .raccoon, accountID: "raccoon#2")
        let credential = Self.credentials()
        let plan = CheckInService.prepare(targets: [target], credentials: [target.accountID: credential], force: false, home: home)
        let response = AgentCheckInResponse(results: [CheckInResult(platform: .raccoon, outcome: .claimable, accountID: target.accountID)])
        CheckInService.commit(response, plan: plan)
        let hit = CheckInService.prepare(targets: [target], credentials: plan.credentials, force: false, home: home)
        #expect(hit.cached == response.results)
        for changed in [Self.credentials(token: "other-user"), Self.credentials(office: "other-office")] {
            let miss = CheckInService.prepare(targets: [target], credentials: [target.accountID: changed], force: false, home: home)
            #expect(miss.cached.isEmpty)
        }
        let first = CheckInService.prepare(targets: [CheckInTarget(platform: .raccoon)], credentials: ["raccoon": credential], force: false, home: home)
        #expect(first.cached.isEmpty)
        let forced = CheckInService.prepare(targets: [target], credentials: plan.credentials, force: true, home: home)
        #expect(forced.cached.isEmpty)
        let file = ApelinDataRoot(home: home).url.appendingPathComponent("checkin/cache.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var results = try #require(json["results"] as? [[String: Any]])
        results[0]["updatedAt"] = Date().addingTimeInterval(-86_400).timeIntervalSinceReferenceDate
        json["results"] = results
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        let stale = CheckInService.prepare(targets: [target], credentials: plan.credentials, force: false, home: home)
        #expect(stale.cached.isEmpty)
    }
}
