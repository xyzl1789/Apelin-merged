import ApelinCore
@testable import ApelinProtocol
import Foundation
import XCTest

final class PetHUDProtocolTests: XCTestCase {
    func testConfigurationHasExplicitOrderAndHostRound() throws {
        let request = PetHUDConfigureRequest(enabled: true, interactive: false, lifecycle: 3,
            applicationPID: 123, manualActivation: true, intentSequence: 7, expectedEpoch: "本轮宿主")
        let copy = try JSONCoding.decode(PetHUDConfigureRequest.self, from: JSONCoding.encode(request))
        XCTAssertEqual(copy.intentSequence, 7)
        XCTAssertEqual(copy.expectedEpoch, "本轮宿主")
        XCTAssertEqual(copy.manualActivation, true)
        XCTAssertEqual(copy.applicationPID, 123)
        let legacy = Data(#"{"enabled":true,"interactive":true,"lifecycle":3,"applicationPID":123,"manualActivation":true}"#.utf8)
        XCTAssertThrowsError(try JSONCoding.decode(PetHUDConfigureRequest.self, from: legacy), "缺少轮次或序号不能成为手动点击")
        let value = try JSONCoding.decode(JSONValue.self, from: JSONCoding.encode(request))
        XCTAssertNil(value["ownerVerified"])
        XCTAssertNil(value["command"])
        XCTAssertNil(value["approvalID"])
        XCTAssertEqual(AppOperation.petHUDConfigure.domain, .petHUD)
        XCTAssertEqual(AppOperation.petHUDStatus.domain, .petHUD)
    }

    func testApplicationPeerIsOptionalInternalChannelMetadata() throws {
        let old = Data(#"{"kind":"request","id":1,"descriptorCount":0}"#.utf8)
        XCTAssertNil(try JSONCoding.decode(FrameHeader.self, from: old).applicationPeer)
        let source = ChannelApplicationPeer(pid: 123, startedAtSeconds: 456, startedAtMicroseconds: 789)
        let header = FrameHeader(kind: .request, applicationPeer: source)
        let copy = try JSONCoding.decode(FrameHeader.self, from: JSONCoding.encode(header))
        XCTAssertEqual(copy.applicationPeer, source)
        let status = PetHUDStatus(epoch: "本轮宿主", summary: "正在等待原实例退出", manualActivation: false, windowReady: false)
        XCTAssertEqual(try JSONCoding.decode(PetHUDStatus.self, from: JSONCoding.encode(status)), status)
    }
}
