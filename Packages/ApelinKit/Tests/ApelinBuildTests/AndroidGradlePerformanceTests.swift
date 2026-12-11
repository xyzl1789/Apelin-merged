@testable import ApelinBuild
import ApelinCore
import ApelinProtocol
import Foundation
import XCTest

final class AndroidGradlePerformanceTests: XCTestCase {
    func testProfilesChangeCPUMemoryAndWorkerBudgets() {
        let conservative = AndroidGradleBuild.buildBudget(profile: .conservative, processors: 6, physicalMemoryMB: 6144)
        let balanced = AndroidGradleBuild.buildBudget(profile: .balanced, processors: 6, physicalMemoryMB: 6144)
        let fast = AndroidGradleBuild.buildBudget(profile: .fast, processors: 6, physicalMemoryMB: 6144)
        XCTAssertLessThan(conservative.processors, balanced.processors)
        XCTAssertLessThan(balanced.processors, fast.processors)
        XCTAssertLessThan(conservative.hardHeapMB, balanced.hardHeapMB)
        XCTAssertLessThan(balanced.hardHeapMB, fast.hardHeapMB)
        XCTAssertEqual(conservative.maxWorkers, 1)
        XCTAssertEqual(balanced.maxWorkers, 2)
        for budget in [conservative, balanced, fast] {
            XCTAssertLessThanOrEqual(budget.softHeapMB, budget.hardHeapMB)
            XCTAssertLessThan(budget.hardHeapMB, 6144 - 2048)
        }
    }

    func testR8AndExplicitHeapBudget() {
        let budget = AndroidGradleBuild.buildBudget(profile: .fast, processors: 6, physicalMemoryMB: 6144, explicitHeapMB: 1536, isReleaseR8: true)
        XCTAssertEqual(budget.maxWorkers, 1)
        XCTAssertEqual(budget.processors, 4)
        XCTAssertEqual(budget.hardHeapMB, 1536)
        let args = AndroidGradleBuild.gradleJVMArguments(budget: budget, temporaryDirectory: URL(fileURLWithPath: "/tmp/Android Project"))
        XCTAssertTrue(args.contains("-Xmx1536m"))
        XCTAssertTrue(args.contains("-XX:ActiveProcessorCount=4"))
        XCTAssertTrue(args.contains("\"-Djava.io.tmpdir=/tmp/Android Project\""))
    }

    func testSavedProfileAndPropertyComments() throws {
        let root = try scratchDirectory("android-performance")
        defer { try? FileManager.default.removeItem(at: root) }
        let data = DataFolder(home: root.path)
        XCTAssertEqual(AndroidGradleBuild.savedPerformanceProfile(dataFolder: data), .balanced)
        try FileManager.default.createDirectory(at: data.android, withIntermediateDirectories: true)
        try Data(#"{"buildPerformanceProfile":"conservative"}"#.utf8).write(to: data.androidRegistry)
        XCTAssertEqual(AndroidGradleBuild.savedPerformanceProfile(dataFolder: data), .conservative)
        let properties = root.appendingPathComponent("gradle.properties")
        try "# org.gradle.workers.max=9\n! org.gradle.parallel=true\norg.gradle.workers.max = 2\n".write(to: properties, atomically: true, encoding: .utf8)
        XCTAssertTrue(AndroidGradleBuild.hasGradleProperty("org.gradle.workers.max", in: root))
        XCTAssertFalse(AndroidGradleBuild.hasGradleProperty("org.gradle.parallel", in: root))
    }
}
