import ApelinCore
@testable import ApelinProtocol
import Foundation
import XCTest

/// 协议编码回归仍需具备 Swift/Xcode 的环境执行；不以语法解析冒充运行通过。
final class PetHUDPresentationTests: XCTestCase {
    func testLegacyStatusDoesNotInventPresentation() throws {
        let bytes = Data(#"{"epoch":"本轮宿主","summary":"未知窗口状态","manualActivation":false,"windowReady":false}"#.utf8)
        let status = try JSONCoding.decode(PetHUDStatus.self, from: bytes)
        XCTAssertNil(status.presentation)
        XCTAssertFalse(status.windowReady)
        XCTAssertEqual(status.summary, "未知窗口状态")
    }

    func testKnownPresentationRoundTripsWithoutChangingExistingFields() throws {
        let values: [PetHUDPresentation] = [.stopped, .starting, .stopping, .runningInteractive, .runningPassThrough]
        for value in values {
            let status = PetHUDStatus(epoch: "本轮宿主", summary: "保留诊断", manualActivation: true,
                windowReady: value == .runningInteractive || value == .runningPassThrough, presentation: value)
            let copy = try JSONCoding.decode(PetHUDStatus.self, from: JSONCoding.encode(status))
            XCTAssertEqual(copy, status)
        }
    }

    func testFuturePresentationFallsBackWithoutGuessingRunningOrOff() throws {
        let bytes = Data(#"{"epoch":"本轮宿主","summary":"保留未来诊断","manualActivation":false,"windowReady":false,"presentation":"future-stage"}"#.utf8)
        let status = try JSONCoding.decode(PetHUDStatus.self, from: bytes)
        XCTAssertNil(status.presentation)
        XCTAssertEqual(status.summary, "保留未来诊断")
    }

    func testPresentationDoesNotRelaxRequiredIdentityFields() throws {
        let missingEpoch = Data(#"{"summary":"保留诊断","manualActivation":false,"windowReady":false,"presentation":"stopped"}"#.utf8)
        XCTAssertThrowsError(try JSONCoding.decode(PetHUDStatus.self, from: missingEpoch))
    }
}
