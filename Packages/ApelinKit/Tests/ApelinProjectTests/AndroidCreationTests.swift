import ApelinCore
import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

final class AndroidCreationTests: XCTestCase {
    func testCreatesEachTemplateWithItsManifestAndSources() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("AndroidCreation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = ProjectStore(dataFolder: DataFolder(root: scratch))
        for template in AndroidTemplateID.allCases {
            let name = template.rawValue.components(separatedBy: "/").last!
            let response = try store.createAndroid(name: name, template: template, applicationId: "com.example.android_demo", automaticallyName: true)
            let root = URL(fileURLWithPath: response.path)
            let manifest = try XCTUnwrap(AndroidProject.loadManifest(in: root))
            XCTAssertEqual(manifest.projectID, response.projectID)
            XCTAssertEqual(manifest.android.templateID, template.rawValue)
            XCTAssertEqual(manifest.android.ndkEnabled, template.requiresNDK)
            XCTAssertEqual(manifest.autoName, true)
            XCTAssertEqual(try store.root(of: response.projectID).name, name)
            XCTAssertNil(response.baseline)
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(".git/HEAD")), "ref: refs/heads/main\n")
            let source = try String(contentsOf: root.appendingPathComponent("app/src/main/java/com/example/android_demo/MainActivity.kt"))
            XCTAssertTrue(source.contains("package com.example.android_demo"))
            XCTAssertTrue(source.contains("class MainActivity"))
            let gradle = try String(contentsOf: root.appendingPathComponent("app/build.gradle.kts"))
            XCTAssertTrue(gradle.contains("jvmTarget = \"17\""))
            if template == .kotlinCompose {
                XCTAssertTrue(source.contains("mutableIntStateOf(0)"))
                XCTAssertTrue(gradle.contains("androidx.compose.material3:material3"))
            }
            if template.requiresNDK {
                let native = try String(contentsOf: root.appendingPathComponent("app/src/main/cpp/native-lib.cpp"))
                XCTAssertTrue(native.contains("Java_com_example_android_1demo_MainActivity_nativeGreeting"))
                let cmake = try String(contentsOf: root.appendingPathComponent("app/src/main/cpp/CMakeLists.txt"))
                XCTAssertTrue(cmake.contains("-Wl,-z,max-page-size=16384"))
                XCTAssertTrue(gradle.contains("externalNativeBuild"))
            }
            let manifestBytes = try Data(contentsOf: root.appendingPathComponent(ProjectStore.projectFileName))
            XCTAssertEqual(ProjectManifestFormat.formatted(manifestBytes), manifestBytes)
        }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: store.projectsDirectory.path).contains { $0.hasPrefix(".creating-") })
    }

    func testCreationDoesNotReplaceExistingProject() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("AndroidCollision-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = ProjectStore(dataFolder: DataFolder(root: scratch))
        let response = try store.createAndroid(name: "Same", template: .kotlinViews, applicationId: "com.example.first")
        let manifest = URL(fileURLWithPath: response.path).appendingPathComponent(ProjectStore.projectFileName)
        let before = try Data(contentsOf: manifest)
        XCTAssertThrowsError(try store.createAndroid(name: "Same", template: .kotlinCompose, applicationId: "com.example.second"))
        XCTAssertEqual(try Data(contentsOf: manifest), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.projectsDirectory.path), ["Same"])
    }

    func testProjectNameIsEscapedForKotlinGradleAndXML() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("AndroidEscaping-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = ProjectStore(dataFolder: DataFolder(root: scratch))
        let name = "演示 \"${danger}\" & <项目> '"
        let response = try store.createAndroid(name: name, template: .kotlinViews, applicationId: "com.example.escaped")
        let root = URL(fileURLWithPath: response.path)
        let settings = try String(contentsOf: root.appendingPathComponent("settings.gradle.kts"))
        XCTAssertTrue(settings.contains("\\\"\\${danger}\\\""))
        let activity = try String(contentsOf: root.appendingPathComponent("app/src/main/java/com/example/escaped/MainActivity.kt"))
        XCTAssertTrue(activity.contains("\\\"\\${danger}\\\""))
        let strings = try String(contentsOf: root.appendingPathComponent("app/src/main/res/values/strings.xml"))
        XCTAssertTrue(strings.contains("&amp; &lt;项目&gt;"))
        XCTAssertTrue(strings.contains("\\'"))
    }

    func testRequestRejectsUnknownValuesWrongTypesFractionsAndIOSFormats() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("AndroidParameters-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = ProjectStore(dataFolder: DataFolder(root: scratch))
        for values: [String: JSONValue] in [
            ["unknown": .string("x")], ["compileSdk": .number(35.5)], ["compileSdk": .bool(true)],
            ["applicationId": .string("../outside")], ["buildToolsVersion": .string("35.0.1\";evil")],
            ["minSdk": .number(40)], ["ndkVersion": .string("27.3.13750724")],
        ] {
            let request = ProjectCreateRequest(templateID: AndroidTemplateID.kotlinViews.rawValue, name: "Invalid", values: values)
            XCTAssertThrowsError(try store.createAndroid(request, template: .kotlinViews))
        }
        for format in ProjectOutputFormat.allCases {
            let request = ProjectCreateRequest(templateID: AndroidTemplateID.kotlinViews.rawValue, name: "Invalid", outputFormat: format)
            XCTAssertThrowsError(try store.createAndroid(request, template: .kotlinViews))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.projectsDirectory.path), "无效参数在创建任何目录前拒绝")
        let request = ProjectCreateRequest(templateID: AndroidTemplateID.kotlinViews.rawValue, name: "中文项目")
        let response = try store.createAndroid(request, template: .kotlinViews)
        let manifest = try XCTUnwrap(AndroidProject.loadManifest(in: URL(fileURLWithPath: response.path)))
        XCTAssertEqual(manifest.android.applicationId, "com.xyzl.app")
    }

    func testInvalidExplicitManifestNeverFallsBackToGradleDetection() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("AndroidStrictManifest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = ProjectStore(dataFolder: DataFolder(root: scratch))
        let response = try store.createAndroid(name: "Strict", template: .kotlinViews, applicationId: "com.example.strict")
        let root = URL(fileURLWithPath: response.path)
        let path = root.appendingPathComponent(ProjectStore.projectFileName)
        let original = try String(contentsOf: path)
        for (old, new) in [
            ("\"compileSdk\": 35", "\"compileSdk\": \"35\""),
            ("\"module\": \"app\"", "\"module\": \"../outside\""),
            ("\"applicationId\": \"com.example.strict\"", "\"applicationId\": \"../outside\""),
            ("\"kind\": \"android\"", "\"kind\": \"app\""),
        ] {
            XCTAssertTrue(original.contains(old))
            try Data(original.replacingOccurrences(of: old, with: new).utf8).write(to: path)
            XCTAssertThrowsError(try AndroidProject.resolveChecked(projectID: response.projectID, name: "Strict", root: root))
            XCTAssertNil(AndroidProject.resolve(projectID: response.projectID, name: "Strict", root: root))
        }
        try Data(original.utf8).write(to: path)
        XCTAssertThrowsError(try AndroidProject.resolveChecked(projectID: "wrong-id", name: "Strict", root: root))
    }

    func testGradleWorkspaceKeepsSelectedKeystore() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("AndroidSigning-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = ProjectStore(dataFolder: DataFolder(root: scratch))
        let response = try store.createAndroid(name: "Signing", template: .kotlinViews, applicationId: "com.example.signing")
        let root = URL(fileURLWithPath: response.path)
        let path = root.appendingPathComponent(ProjectStore.projectFileName)
        let data = #"{"kind":"workspace","projectID":"\#(response.projectID)","android":{"keystoreID":"release_test"}}"#
        try Data(data.utf8).write(to: path)
        let resolved = try XCTUnwrap(AndroidProject.resolveChecked(projectID: response.projectID, name: "Signing", root: root))
        XCTAssertTrue(resolved.autoDetected)
        XCTAssertEqual(resolved.config.keystoreID, "release_test")
        XCTAssertThrowsError(try AndroidProject.resolveChecked(projectID: "other", name: "Signing", root: root))
        try Data(data.replacingOccurrences(of: "release_test", with: "../invalid").utf8).write(to: path)
        XCTAssertThrowsError(try AndroidProject.resolveChecked(projectID: response.projectID, name: "Signing", root: root))
    }

    func testGradleSamplesDoNotOverrideNativeManifestOrExternalScript() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("AndroidBoundaries-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = ProjectStore(dataFolder: DataFolder(root: scratch))
        let response = try store.createAndroid(name: "Boundaries", template: .kotlinViews, applicationId: "com.example.boundary")
        let root = URL(fileURLWithPath: response.path)
        let path = root.appendingPathComponent(ProjectStore.projectFileName)
        for kind in ["app", "tweak", "cli", "preferences"] {
            try Data("{\"kind\":\"\(kind)\"}".utf8).write(to: path)
            XCTAssertNil(try AndroidProject.resolveChecked(projectID: response.projectID, name: "Boundaries", root: root))
        }
        try Data(#"{"kind":"workspace","external":{"script":"build.sh"}}"#.utf8).write(to: path)
        XCTAssertNil(try AndroidProject.resolveChecked(projectID: response.projectID, name: "Boundaries", root: root))
    }
}
