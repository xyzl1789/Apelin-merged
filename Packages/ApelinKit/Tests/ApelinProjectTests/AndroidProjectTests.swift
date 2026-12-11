@testable import ApelinProject
import Foundation
import XCTest

final class AndroidProjectTests: XCTestCase {
    func testDetectsStandardGradleAndroidProject() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AndroidProject-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let module = root.appendingPathComponent("app", isDirectory: true)
        let wrapper = root.appendingPathComponent("gradle/wrapper", isDirectory: true)
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wrapper, withIntermediateDirectories: true)
        try Data("rootProject.name = \"Demo\"\ninclude(\":app\")\n".utf8)
            .write(to: root.appendingPathComponent("settings.gradle.kts"))
        try Data("""
        plugins { id("com.android.application") }
        android {
            namespace = "com.example.demo"
            compileSdk = 35
            defaultConfig {
                applicationId = "com.example.demo"
                minSdk = 24
                targetSdk = 35
            }
        }
        """.utf8).write(to: module.appendingPathComponent("build.gradle.kts"))
        try Data("distributionUrl=https\\://services.gradle.org/distributions/gradle-8.7-bin.zip\n".utf8)
            .write(to: wrapper.appendingPathComponent("gradle-wrapper.properties"))

        let project = try XCTUnwrap(AndroidProject.resolve(projectID: "project-1", name: "Demo", root: root))
        XCTAssertTrue(project.autoDetected)
        XCTAssertEqual(project.config.applicationId, "com.example.demo")
        XCTAssertEqual(project.config.compileSdk, 35)
        XCTAssertEqual(project.config.minSdk, 24)
        XCTAssertEqual(project.config.targetSdk, 35)
        XCTAssertEqual(project.config.gradleVersion, "8.7")
    }

    func testReadsExplicitAndroidConfiguration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AndroidManifest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let manifest = """
        {
          "schemaVersion": 1,
          "projectID": "project-2",
          "kind": "android",
          "buildSystem": "gradle",
          "android": {
            "applicationId": "com.example.explicit",
            "module": "mobile",
            "compileSdk": 34,
            "minSdk": 23,
            "targetSdk": 34,
            "ndkEnabled": true,
            "maxHeapMB": 2048
          }
        }
        """
        try Data(manifest.utf8).write(to: root.appendingPathComponent(ProjectStore.projectFileName))

        let project = try XCTUnwrap(AndroidProject.resolve(projectID: "project-2", name: "Explicit", root: root))
        XCTAssertFalse(project.autoDetected)
        XCTAssertEqual(project.config.applicationId, "com.example.explicit")
        XCTAssertEqual(project.config.module, "mobile")
        XCTAssertEqual(project.config.compileSdk, 34)
        XCTAssertTrue(project.config.ndkEnabled)
        XCTAssertEqual(project.config.maxHeapMB, 2048)
    }

    func testRejectsGradleFilesOutsideProjectRoot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AndroidProject-\(UUID().uuidString)")
        let external = FileManager.default.temporaryDirectory.appendingPathComponent("AndroidProjectExternal-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: external)
        }
        let module = root.appendingPathComponent("app", isDirectory: true)
        let externalModule = external.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalModule, withIntermediateDirectories: true)
        let externalSettings = external.appendingPathComponent("settings.gradle.kts")
        let externalBuild = externalModule.appendingPathComponent("build.gradle.kts")
        try Data("include(\":app\")\n".utf8).write(to: externalSettings)
        try Data("plugins { id(\"com.android.application\") }\n".utf8).write(to: externalBuild)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("settings.gradle.kts"),
            withDestinationURL: externalSettings,
        )
        try FileManager.default.createSymbolicLink(
            at: module.appendingPathComponent("build.gradle.kts"),
            withDestinationURL: externalBuild,
        )

        XCTAssertFalse(AndroidProject.isGradleAndroidProject(root: root))
        XCTAssertNil(AndroidProject.resolve(projectID: "project-3", name: "Escaping", root: root))
    }
}
