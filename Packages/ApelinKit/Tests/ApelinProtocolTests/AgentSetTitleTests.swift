import ApelinCore
import ApelinProtocol
import Foundation
import XCTest

final class AgentSetTitleTests: XCTestCase {
    func testReadAndCASRoundTrip() throws {
        let session = UUID().uuidString
        let read = AgentSetTitleRequest(sessionID: session)
        let readAgain = try JSONCoding.decode(AgentSetTitleRequest.self, from: JSONCoding.encode(read))
        XCTAssertNil(readAgain.title)
        XCTAssertNil(readAgain.expectedRevision)
        let revision = UUID()
        let write = AgentSetTitleRequest(sessionID: session, title: "读者选择的名称", expectedRevision: revision)
        let again = try JSONCoding.decode(AgentSetTitleRequest.self, from: JSONCoding.encode(write))
        XCTAssertEqual(again.title, write.title)
        XCTAssertEqual(again.expectedRevision, revision)
        XCTAssertEqual(AgentSetTitleRequest.operation, .agentSetTitle)
        XCTAssertEqual(AppOperation.agentSetTitle.domain, .agent)
        XCTAssertTrue(AppOperation.agentSetTitle.requestType == AgentSetTitleRequest.self)
    }

    func testConflictCarriesCurrentRevision() throws {
        let value = AgentSetTitleResponse(title: "较新名称", revision: UUID(), applied: false)
        XCTAssertEqual(try JSONCoding.decode(AgentSetTitleResponse.self, from: JSONCoding.encode(value)), value)
    }
}
