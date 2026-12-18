import ApelinBuild
import ApelinProtocol
import ApelinProject
import XCTest

/// 交付给用户的包名和每个项目的版本递增。
final class BuildVersionLedgerTests: XCTestCase {
    func testADebIsNamedForThePersonInstallingIt() {
        XCTAssertEqual(
            ArtifactFileName.make(
                name: "抖音增强", packageID: "com.xyzl.douyin", version: "1.0.1",
                bootstrap: "roothide", architecture: "iphoneos-arm64e",
            ),
            "抖音增强_1.0.1_roothide-iphoneos-arm64e.deb",
        )
    }

    func testANameThatCannotBeAFileNameFallsBackToThePackage() {
        XCTAssertEqual(
            ArtifactFileName.make(
                name: "  ", packageID: "com.xyzl.dockflip", version: "2.0",
                bootstrap: "rootless", architecture: "iphoneos-arm64",
            ),
            "dockflip_2.0_rootless-iphoneos-arm64.deb",
        )
        XCTAssertEqual(
            ArtifactFileName.make(
                name: "A / B", packageID: "com.xyzl.x", version: "1",
                bootstrap: "rootless", architecture: "iphoneos-arm64",
            ),
            "A-B_1_rootless-iphoneos-arm64.deb",
            "空白与不能进文件名的字符都变成分隔，不会把名字截断",
        )
        XCTAssertEqual(
            ArtifactFileName.make(
                name: String(repeating: "长", count: 60), packageID: "com.xyzl.x", version: "1",
                bootstrap: "roothide", architecture: "iphoneos-arm64e",
            ),
            String(repeating: "长", count: ArtifactFileName.maximumStemLength) + "_1_roothide-iphoneos-arm64e.deb",
        )
    }

    func testAnEpochKeepsItsNameInTheFile() {
        XCTAssertEqual(
            ArtifactFileName.make(
                name: "Tweak", packageID: "com.xyzl.tweak", version: "1:2.0",
                bootstrap: "roothide", architecture: "iphoneos-arm64e",
            ),
            "Tweak_1%3a2.0_roothide-iphoneos-arm64e.deb",
        )
    }

    func testOneRoundOfTwoTargetsSharesAVersion() throws {
        let scratch = try scratchDirectory("apelin-versions")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let ledger = BuildVersionLedger(buildsDirectory: scratch)
        func issue(_ target: Bootstrap, base: String = "1.0.0", configuration: ConfigurationName = .release) -> BuildVersionLedger.Issue {
            ledger.issue(projectID: "p", base: base, configuration: configuration, bootstrap: target)
        }
        let first = issue(.roothide)
        XCTAssertEqual(first.version, "1.0.0", "第一个包用作者写的版本")
        XCTAssertTrue(first.isNew)
        try ledger.commit(first, projectID: "p")

        let second = issue(.rootless)
        XCTAssertEqual(second.version, "1.0.0", "同轮的另一个目标共用一个版本号")
        XCTAssertFalse(second.isNew)
        try ledger.commit(second, projectID: "p")

        let third = issue(.roothide)
        XCTAssertEqual(third.version, "1.0.1", "两个目标都出过包之后才进位")
        XCTAssertTrue(third.isNew)
    }

    func testAFailedBuildKeepsItsNumber() throws {
        let scratch = try scratchDirectory("apelin-versions")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let ledger = BuildVersionLedger(buildsDirectory: scratch)
        for _ in 0 ..< 3 {
            let issue = ledger.issue(projectID: "p", base: "1.0", configuration: .debug, bootstrap: .roothide)
            XCTAssertEqual(issue.version, "1.0", "没有提交的成功包不占号")
        }
        let committed = ledger.issue(projectID: "p", base: "1.0", configuration: .debug, bootstrap: .roothide)
        try ledger.commit(committed, projectID: "p")
        XCTAssertEqual(
            ledger.issue(projectID: "p", base: "1.0", configuration: .debug, bootstrap: .roothide).version,
            "1.1",
        )
    }

    func testDebugAndReleaseAdvanceApart() throws {
        let scratch = try scratchDirectory("apelin-versions")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let ledger = BuildVersionLedger(buildsDirectory: scratch)
        for configuration in [ConfigurationName.release, .release] {
            let issue = ledger.issue(projectID: "p", base: "1.0.0", configuration: configuration, bootstrap: .roothide)
            try ledger.commit(issue, projectID: "p")
        }
        // Release 的两个目标之外，Debug 从自己的一条链开始。
        let debug = ledger.issue(projectID: "p", base: "1.0.0", configuration: .debug, bootstrap: .roothide)
        XCTAssertEqual(debug.version, "1.0.0")
        XCTAssertTrue(debug.isNew)
    }

    func testTheAuthorsOwnVersionWins() throws {
        let scratch = try scratchDirectory("apelin-versions")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let ledger = BuildVersionLedger(buildsDirectory: scratch)
        let first = ledger.issue(projectID: "p", base: "1.0.0", configuration: .release, bootstrap: .roothide)
        try ledger.commit(first, projectID: "p")
        let second = ledger.issue(projectID: "p", base: "1.0.0", configuration: .release, bootstrap: .roothide)
        try ledger.commit(second, projectID: "p")
        XCTAssertEqual(second.version, "1.0.1")

        let bumped = ledger.issue(projectID: "p", base: "2.0.0", configuration: .release, bootstrap: .roothide)
        XCTAssertEqual(bumped.version, "2.0.0", "作者把清单版本调高时从他的版本重新开始")
    }

    func testAnUnreadableLedgerIsNotABuildFailure() throws {
        let scratch = try scratchDirectory("apelin-versions")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let ledger = BuildVersionLedger(buildsDirectory: scratch)
        try FileManager.default.createDirectory(at: ledger.directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: ledger.url(of: "p"))
        let issue = ledger.issue(projectID: "p", base: "1.0", configuration: .release, bootstrap: .roothide)
        XCTAssertEqual(issue.version, "1.0")
        try ledger.commit(issue, projectID: "p")
        XCTAssertEqual(
            ledger.issue(projectID: "p", base: "1.0", configuration: .release, bootstrap: .roothide).version,
            "1.1",
            "坏账本被这次成功打包换掉，下一次照常进位",
        )
    }

    func testIncrementKeepsTheVersionShape() {
        XCTAssertEqual(BuildVersionLedger.increment("1.0.0"), "1.0.1")
        XCTAssertEqual(BuildVersionLedger.increment("1.0"), "1.1")
        XCTAssertEqual(BuildVersionLedger.increment("1:1.0.0"), "1:1.0.1")
        XCTAssertEqual(BuildVersionLedger.increment("1.0-1"), "1.0-2", "Debian 修订号加一")
        XCTAssertEqual(BuildVersionLedger.increment("1.0~beta"), "1.0~beta.1")
    }
}