import ApelinProtocol
import Foundation
import Testing

@Suite("多账号签到协议兼容")
struct CheckInAccountProtocolTests {
    @Test func `旧请求未带账号列表时仍表示全部账号`() throws {
        let old = Data(#"{"platforms":["trae-cn"],"force":false}"#.utf8)
        let query = try JSONDecoder().decode(AgentCheckInRequest.self, from: old)
        #expect(query.platforms == [.traeCN])
        #expect(query.accountIDs == nil)
        let targeted = AgentCheckInRequest(platforms: [.traeCN], force: true, accountIDs: ["trae#2"])
        let roundTrip = try JSONDecoder().decode(AgentCheckInRequest.self, from: JSONEncoder().encode(targeted))
        #expect(roundTrip.accountIDs == ["trae#2"])
        let empty = AgentCheckInRequest(accountIDs: [])
        let emptyRoundTrip = try JSONDecoder().decode(AgentCheckInRequest.self, from: JSONEncoder().encode(empty))
        #expect(emptyRoundTrip.accountIDs == [])
    }

    @Test func `小浣熊待领不算完成且不会发起额度刷新`() throws {
        let pending = CheckInResult(platform: .raccoon, outcome: .claimable, accountID: "raccoon#2")
        let copy = try JSONDecoder().decode(CheckInResult.self, from: JSONEncoder().encode(pending))
        #expect(copy == pending)
        #expect(copy.target == CheckInTarget(platform: .raccoon, accountID: "raccoon#2"))
        #expect(copy.platform.provider == .raccoon)
        #expect(!copy.isDone && !copy.shouldRefreshQuota)
        let claimed = CheckInResult(platform: .raccoon, outcome: .alreadyClaimed)
        #expect(claimed.isDone && !claimed.shouldRefreshQuota)
        #expect(CheckInResult(platform: .traeCN, outcome: .alreadyClaimed).shouldRefreshQuota)
    }

    @Test func `小浣熊只在北京时间零点换日`() throws {
        let midnight = try #require(ISO8601DateFormatter().date(from: "2026-12-14T16:00:00Z"))
        let before = CheckInResult(platform: .raccoon, outcome: .alreadyClaimed, updatedAt: midnight.addingTimeInterval(-1))
        #expect(!before.isCurrentDay(at: midnight))
        let today = CheckInResult(platform: .raccoon, outcome: .claimable, updatedAt: midnight)
        #expect(today.isCurrentDay(at: midnight.addingTimeInterval(86_399)))
        #expect(!today.isCurrentDay(at: midnight.addingTimeInterval(86_400)))
    }

    @Test func `旧结果只归平台首账号而附加账号独立往返编码`() throws {
        let old = Data(#"{"platform":"trae-cn","outcome":"alreadyClaimed","updatedAt":0}"#.utf8)
        let result = try JSONDecoder().decode(CheckInResult.self, from: old)
        #expect(result.accountID == nil)
        #expect(result.target == CheckInTarget(platform: .traeCN, accountID: "trae"))
        let second = CheckInResult(platform: .traeCN, outcome: .claimed, credit: "8", accountID: "trae#2")
        let roundTrip = try JSONDecoder().decode(CheckInResult.self, from: JSONEncoder().encode(second))
        #expect(roundTrip == second)
        #expect(roundTrip.target != result.target)
    }
}
