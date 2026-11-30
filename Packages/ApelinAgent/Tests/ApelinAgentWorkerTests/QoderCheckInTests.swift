import ApelinAgent
@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

/// 全部响应均为合成值，传输必须显式注入，禁止访问真实签到接口。
@Suite("Qoder 设备凭据与奖励判定", .serialized)
struct QoderCheckInTests {
    private final class Transport: QuotaHTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [URLRequest] = []
        private let respond: @Sendable (URLRequest) throws -> (Int, String)
        init(_ respond: @escaping @Sendable (URLRequest) throws -> (Int, String)) { self.respond = respond }
        var requests: [URLRequest] { lock.withLock { recorded } }
        func send(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
            lock.withLock { recorded.append(request) }
            let (status, text) = try respond(request)
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!, Data(text.utf8))
        }
    }

    private static let credentials = OAuthCredentials(access: "jt-synthetic-chat", refresh: "jrt-synthetic-chat", expires: 123,
        extras: ["uid": .string("synthetic-user"), "machineId": .string("synthetic-machine"),
                 "deviceToken": .string("dt-synthetic-device"), "deviceRefresh": .string("drt-synthetic-device")])
    private static let usage = #"{"user_quota":{"remaining":"12.5","used":"2.5"},"add_on_quota":{"remaining":"3.25","used":"1.25"}}"#
    private static let campaign = #"{"campaigns":[{"campaignId":"daily-credit","actionType":"CLAIM_BENEFIT","claimStatus":"CLAIMABLE","benefit":{"amount":100}}]}"#

    @Test func `两站的所有权益请求只使用设备票并保留各自域名`() async throws {
        for platform in [CheckInPlatform.qoder, .qoderCN] {
            let transport = Transport { request in
                #expect(request.url?.host == (platform == .qoder ? "openapi.qoder.sh" : "openapi.qoder.com.cn"))
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer dt-synthetic-device")
                #expect(request.value(forHTTPHeaderField: "User-Agent") == "Qoder")
                #expect(request.value(forHTTPHeaderField: "Cosy-Version") == "0.3.3")
                #expect(request.value(forHTTPHeaderField: "Cosy-MachineId") == "synthetic-machine")
                if request.url?.path == "/api/v1/me/usage" { return (200, Self.usage) }
                if request.httpMethod == "POST" {
                    #expect(request.httpBody == Data("{}".utf8))
                    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
                    return (200, #"{"benefit":{"amount":100}}"#)
                }
                #expect(request.url?.query == "clientType=10")
                return (200, Self.campaign)
            }
            let result = try await QoderCheckIn.run(platform, credentials: Self.credentials, transport: transport)
            #expect(result.outcome == .claimed && result.credit == "100")
            #expect(result.available == "15.75" && result.used == "3.75")
            #expect(transport.requests.count == 3)
            #expect(!transport.requests.contains { $0.value(forHTTPHeaderField: "Authorization")?.contains("jt-") == true })
        }
    }

    @Test func `纯聊天票不发送而旧国内设备聊天凭据仍可使用`() async throws {
        let transport = Transport { _ in (200, #"{"campaigns":[]}"#) }
        let job = OAuthCredentials(access: "jt-synthetic", refresh: "jrt-synthetic", expires: .max)
        do {
            _ = try await QoderCheckIn.run(.qoder, credentials: job, transport: transport)
            Issue.record("聊天票不能发送到权益接口")
        } catch let error as CheckInProblem { #expect(error.reason == .signedOut) }
        #expect(transport.requests.isEmpty)
        var legacy = job
        legacy.access = "dt-synthetic-legacy"
        legacy.refresh = "drt-synthetic-legacy"
        #expect(QoderCheckIn.deviceToken(legacy) == legacy.access)
        legacy.extras["deviceChat"] = .bool(true)
        #expect(QoderCheckIn.deviceToken(legacy) == legacy.access)
    }

    @Test func `设备续期编码真实字段并保存完整设备对而不覆盖聊天对`() async throws {
        let transport = Transport { request in
            #expect(request.url?.path == "/api/v1/deviceToken/refresh")
            let body = try #require(request.httpBody)
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
            #expect(object == ["refresh_token": "drt-synthetic-device"])
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (200, #"{"device_token":"dt-synthetic-new","refresh_token":"drt-synthetic-new","expires_in":3600}"#)
        }
        let renewed = try await QoderCheckIn.refresh(.qoder, credentials: Self.credentials, transport: transport)
        #expect(renewed.access == Self.credentials.access)
        #expect(renewed.refresh == Self.credentials.refresh)
        #expect(renewed.expires == Self.credentials.expires)
        #expect(renewed.extras["deviceToken"] == .string("dt-synthetic-new"))
        #expect(renewed.extras["deviceRefresh"] == .string("drt-synthetic-new"))
        #expect(renewed.extras["uid"] == Self.credentials.extras["uid"])
    }

    @Test func `设备聊天账号同步更新主凭据而且续期体不会被引号破坏`() async throws {
        var legacy = OAuthCredentials(access: "dt-synthetic-old", refresh: "drt-synthetic-\"quoted\\value", expires: 1,
                                      extras: ["deviceChat": .bool(true)])
        let originalRefresh = legacy.refresh
        let transport = Transport { request in
            let body = try #require(request.httpBody)
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
            #expect(object["refresh_token"] == originalRefresh)
            return (200, #"{"token":"dt-synthetic-new","refresh_token":"drt-synthetic-new","expires_at":"2099-01-01T00:00:00Z"}"#)
        }
        legacy = try await QoderCheckIn.refresh(.qoderCN, credentials: legacy, transport: transport)
        #expect(legacy.access == "dt-synthetic-new" && legacy.refresh == "drt-synthetic-new")
        #expect(legacy.expires > 1)
        #expect(legacy.extras["deviceToken"] == .string(legacy.access))
    }

    @Test func `坏活动列表和业务错误绝不能显示无活动或已签`() async throws {
        for text in ["{}", "<html>拒绝</html>", #"{"campaigns":{}}"#, #"{"code":"DENIED","campaigns":[]}"#,
                     #"{"success":false,"campaigns":[]}"#, #"{"error":"拒绝","campaigns":[]}"#] {
            let transport = Transport { _ in (200, text) }
            do {
                _ = try await QoderCheckIn.run(.qoder, credentials: Self.credentials, transport: transport)
                Issue.record("坏活动响应不可以当作无奖励")
            } catch is CheckInProblem {}
            #expect(transport.requests.count == 1)
        }
    }

    @Test func `无活动与明确已领分开并且都不重复领取`() async throws {
        for (text, expected) in [(#"{"campaigns":[]}"#, CheckInOutcome.nothingToDo),
                                 (#"{"campaigns":[{"actionType":"CLAIM_BENEFIT","claimStatus":"CLAIMED"}]}"#, .alreadyClaimed),
                                 (#"{"campaigns":[{"actionType":"CLAIM_BENEFIT","claimStatus":"UNCLAIMED"}]}"#, .nothingToDo)] {
            let transport = Transport { request in
                request.url?.path == "/api/v1/me/usage" ? (200, Self.usage) : (200, text)
            }
            let result = try await QoderCheckIn.run(.qoderCN, credentials: Self.credentials, transport: transport)
            #expect(result.outcome == expected)
            #expect(transport.requests.allSatisfy { $0.httpMethod == "GET" })
        }
    }

    @Test func `领取空对象和字符串业务失败都不能成为领取成功`() async throws {
        for answer in ["{}", #"{"amount":0}"#, #"{"benefit":{"amount":0}}"#,
                       #"{"code":"DENIED","benefit":{"amount":100}}"#, #"{"error":"拒绝"}"#, #"{"success":false}"#] {
            let transport = Transport { request in request.httpMethod == "POST" ? (200, answer) : (200, Self.campaign) }
            do {
                _ = try await QoderCheckIn.run(.qoder, credentials: Self.credentials, transport: transport)
                Issue.record("领取失败不能报成功")
            } catch is CheckInProblem {}
        }
    }

    @Test func `部分领取只合计成功活动不把失败面额充入奖励`() async throws {
        let transport = Transport { request in
            if request.url?.path == "/api/v1/me/usage" { return (200, Self.usage) }
            if request.url?.path.hasSuffix("/first/claim") == true { return (200, #"{"code":0}"#) }
            if request.httpMethod == "POST" { return (200, #"{"code":"DENIED"}"#) }
            return (200, #"{"campaigns":[{"campaignId":"first","actionType":"CLAIM_BENEFIT","claimStatus":"CLAIMABLE","benefit":{"amount":"12.5"}},{"campaignId":"second","actionType":"CLAIM_BENEFIT","claimStatus":"CLAIMABLE","benefit":{"amount":100}}]}"#)
        }
        let result = try await QoderCheckIn.run(.qoder, credentials: Self.credentials, transport: transport)
        #expect(result.outcome == .claimed && result.credit == "12.5")
        #expect(result.details?.count == 1 && result.details?.first?.succeeded == false)
    }

    @Test func `成功活动缺少任一奖励金额时不显示部分合计`() async throws {
        let transport = Transport { request in
            if request.url?.path == "/api/v1/me/usage" { return (200, Self.usage) }
            if request.httpMethod == "POST" { return (200, #"{"code":0}"#) }
            return (200, #"{"campaigns":[{"campaignId":"known","actionType":"CLAIM_BENEFIT","claimStatus":"CLAIMABLE","benefit":{"amount":100}},{"campaignId":"unknown","actionType":"CLAIM_BENEFIT","claimStatus":"CLAIMABLE"}]}"#)
        }
        let result = try await QoderCheckIn.run(.qoder, credentials: Self.credentials, transport: transport)
        #expect(result.outcome == .claimed && result.credit == nil)
    }

    @Test func `鉴权拒绝与限流按结构分类而不是伪装成无活动`() async throws {
        for (status, text, reason) in [(401, "", CheckInReason.signedOut), (403, "", .signedOut),
                                       (200, #"{"code":"TOKEN_EXPIRE"}"#, .signedOut), (429, "", .rateLimited)] {
            do {
                _ = try await QoderCheckIn.run(.qoder, credentials: Self.credentials, transport: Transport { _ in (status, text) })
                Issue.record("应报告真实错误")
            } catch let error as CheckInProblem { #expect(error.reason == reason) }
        }
    }

    @Test func `余额字段缺失不显示假的零也不把总额当剩余`() async throws {
        let transport = Transport { request in
            request.url?.path == "/api/v1/me/usage" ? (200, #"{"total":999,"user_quota":{"remaining":10},"add_on_quota":{}}"#)
                : (200, #"{"campaigns":[]}"#)
        }
        let result = try await QoderCheckIn.run(.qoder, credentials: Self.credentials, transport: transport)
        #expect(result.available == nil && result.used == nil)
    }

    @Test func `适配器不接受其它签到服务商且Qoder身份不随令牌轮换变化`() {
        for platform in CheckInPlatform.allCases where platform != .qoder && platform != .qoderCN {
            #expect(!QoderCheckIn.handles(platform))
        }
        var renewed = Self.credentials
        renewed.access = "jt-synthetic-new"
        renewed.refresh = "jrt-synthetic-new"
        #expect(SignInIdentity.cacheIdentity(renewed, provider: .qoder) == SignInIdentity.cacheIdentity(Self.credentials, provider: .qoder))
        #expect(SignInIdentity.cacheIdentity(renewed, provider: .qoder) != SignInIdentity.cacheIdentity(renewed, provider: .qoderCN))
    }
}
