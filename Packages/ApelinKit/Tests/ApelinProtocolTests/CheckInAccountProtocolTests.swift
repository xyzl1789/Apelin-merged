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
