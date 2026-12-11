import XCTest
@testable import ApelinAgent

final class AndroidDevelopmentTests: XCTestCase {
    func testAndroidDevelopmentSkillIsRegistered() throws {
        let skill = try XCTUnwrap(BuiltInSkills.all.first { $0.name == "apelin-android-development" })
        XCTAssertTrue(skill.description.contains("Android"))
        XCTAssertTrue(skill.body.contains("apelin_project_build"))
        XCTAssertTrue(skill.body.contains("从分发页面分享 APK"))
        XCTAssertFalse(skill.body.contains("apelin_android_"))
    }

    func testAndroidDevelopmentSkillKeepsAPKSeparateFromIOSPackages() throws {
        let skill = try XCTUnwrap(BuiltInSkills.all.first { $0.name == "apelin-android-development" })
        XCTAssertTrue(skill.body.contains("APK，不是 Debian 或 IPA 包"))
        XCTAssertTrue(skill.body.contains("apksigner verify --verbose"))
        XCTAssertTrue(skill.body.contains("aapt2 dump badging"))
        XCTAssertTrue(skill.body.contains("验证前后 APK 字节发生变化时不得登记产物"))
    }

    func testAndroidDevelopmentSkillDocumentsRuntimePortsAndNDKABI() throws {
        let skill = try XCTUnwrap(BuiltInSkills.all.first { $0.name == "apelin-android-development" })
        XCTAssertTrue(skill.body.contains("arm64-v8a"))
        XCTAssertTrue(skill.body.contains("VNC 画面使用本机回环端口 5900"))
        XCTAssertTrue(skill.body.contains("转发 ADB 使用 15555"))
    }
}
