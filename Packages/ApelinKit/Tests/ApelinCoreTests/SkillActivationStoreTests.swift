import ApelinCore
import Foundation
import XCTest

final class SkillActivationStoreTests: XCTestCase {
    func testDisabledLocationsRoundTripAndReenable() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillActivationStore(root: root)

        XCTAssertEqual(try store.disabledLocations(), [])
        try store.setEnabled(false, for: "theme/colors")
        try store.setEnabled(false, for: "lint")
        XCTAssertEqual(try store.disabledLocations(), ["theme/colors", "lint"])

        try store.setEnabled(true, for: "theme/colors")
        XCTAssertEqual(try store.disabledLocations(), ["lint"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("skill-activation.json").path))
    }

    func testRejectsInvalidLocations() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillActivationStore(root: root)

        for location in ["", "/absolute", "../outside", "nested/../outside", "nested//skill", "bad\u{0}path"] {
            XCTAssertThrowsError(try store.setEnabled(false, for: location)) { error in
                XCTAssertEqual(error as? SkillActivationStoreError, .invalidLocation, location)
            }
        }
    }

    func testKeepsUnreadableListEntriesWhenUpdatingAState() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("skill-activation.json")
        try Data(#"[{"location":"kept"},{"location":"../invalid"}]"#.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let store = SkillActivationStore(root: root)

        XCTAssertEqual(try store.disabledLocations(), ["kept"])
        try store.setEnabled(false, for: "new")
        XCTAssertEqual(try store.disabledLocations(), ["kept", "new"])
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: String]])
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(records[2]["location"], "../invalid")
    }

    func testRejectsASymlinkAsTheStoreRoot() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        XCTAssertThrowsError(try SkillActivationStore(root: link).disabledLocations()) { error in
            XCTAssertEqual(error as? SkillActivationStoreError, .unsafeFile)
        }
    }
}
