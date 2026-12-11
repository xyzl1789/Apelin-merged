@testable import ApelinBuild
import ApelinCore
import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

final class AndroidSigningTests: XCTestCase {
    private struct MemorySecrets: AndroidSigningSecretStore {
        let values: [String: AndroidSigningSecret]
        func load(id: String) throws -> AndroidSigningSecret? { values[id] }
        func save(_: AndroidSigningSecret, id _: String) throws { XCTFail("构建不应写入密码") }
        func remove(id _: String) throws { XCTFail("构建不应删除密码") }
    }

    private let secret = AndroidSigningSecret(alias: "release", storePassword: "test-store-only", keyPassword: "test-key-only")

    func testUnboundProjectDoesNotGuessKeystoreOrReadSecrets() throws {
        let root = try scratchDirectory("android-signing-unbound")
        defer { try? FileManager.default.removeItem(at: root) }
        let project = ResolvedAndroidProject(projectID: "p", name: "p", root: root,
                                             config: AndroidProjectConfig(applicationId: "com.example.test"), autoDetected: false)
        XCTAssertNil(try AndroidGradleBuild.resolveSigning(for: project, dataFolder: DataFolder(home: root.path), secrets: MemorySecrets(values: [:])))
    }

    func testBoundKeystoreUsesRegisteredPrivateFileAndMatchingSecret() throws {
        let root = try scratchDirectory("android-signing-bound")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = DataFolder(home: root.path)
        try FileManager.default.createDirectory(at: folder.androidKeystores, withIntermediateDirectories: true)
        let key = folder.androidKeystores.appendingPathComponent("release.jks")
        try Data("fixture-not-a-real-key".utf8).write(to: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let record = AndroidKeystoreSummary(id: "release", alias: "release", relativePath: "keystores/release.jks", managed: true, createdAt: Date())
        struct Registry: Encodable { var keystores: [AndroidKeystoreSummary] }
        try JSONCoding.encode(Registry(keystores: [record])).write(to: folder.androidRegistry)
        let project = ResolvedAndroidProject(projectID: "p", name: "p", root: root,
                                             config: AndroidProjectConfig(applicationId: "com.example.test", keystoreID: "release"), autoDetected: false)
        let resolved = try XCTUnwrap(AndroidGradleBuild.resolveSigning(for: project, dataFolder: folder, secrets: MemorySecrets(values: ["release": secret])))
        XCTAssertEqual(resolved.keystorePath, CanonicalPath.resolve(key.path))
        XCTAssertEqual(resolved.alias, "release")
        XCTAssertThrowsError(try AndroidGradleBuild.resolveSigning(for: project, dataFolder: folder, secrets: MemorySecrets(values: [:])))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: key.path)
        XCTAssertThrowsError(try AndroidGradleBuild.resolveSigning(for: project, dataFolder: folder, secrets: MemorySecrets(values: ["release": secret])))
        try FileManager.default.removeItem(at: key)
        let outside = root.appendingPathComponent("outside.jks")
        try Data().write(to: outside)
        try FileManager.default.createSymbolicLink(at: key, withDestinationURL: outside)
        XCTAssertThrowsError(try AndroidGradleBuild.resolveSigning(for: project, dataFolder: folder, secrets: MemorySecrets(values: ["release": secret])))
    }

    func testSecretsStayOutOfInitScriptAndAreRemovedFromNonSigningEnvironment() {
        let signing = AndroidGradleBuild.SigningCredentials(keystorePath: "/runtime/private.jks", alias: secret.alias,
                                                          storePassword: secret.storePassword, keyPassword: secret.keyPassword)
        let environment = AndroidGradleBuild.signingEnvironment(signing, base: ["PATH": "/bin"])
        XCTAssertEqual(environment["APELIN_ANDROID_STORE_PASS"], secret.storePassword)
        let cleared = AndroidGradleBuild.signingEnvironment(nil, base: environment)
        XCTAssertEqual(cleared, ["PATH": "/bin"])
        XCTAssertFalse(AndroidGradleBuild.releaseSigningInitScript.contains(secret.storePassword))
        let log = AndroidGradleBuild.redactSigningOutput("error \(secret.storePassword) \(secret.keyPassword)", signing: signing)
        XCTAssertFalse(log.contains(secret.storePassword))
        XCTAssertFalse(log.contains(secret.keyPassword))
    }

    func testBadgingRecordsActualAPKIdentityVersionAndABI() throws {
        let parsed = try AndroidGradleBuild.parseAPKBadging("package: name='com.example.release' versionCode='42' versionName='2.4'\nnative-code: 'x86_64' 'arm64-v8a'\n")
        XCTAssertEqual(parsed.packageID, "com.example.release")
        XCTAssertEqual(parsed.versionName, "2.4")
        XCTAssertEqual(parsed.architecture, "arm64-v8a,x86_64")
        let pureJava = try AndroidGradleBuild.parseAPKBadging("package: name='com.example.java' versionCode='3' versionName=''\n")
        XCTAssertEqual(pureJava.versionName, "3")
        XCTAssertEqual(pureJava.architecture, "all")
        XCTAssertThrowsError(try AndroidGradleBuild.parseAPKBadging("package: name='../escape' versionCode='1'"))
        XCTAssertThrowsError(try AndroidGradleBuild.parseAPKBadging(""))
    }

    func testProjectReleaseSigningDetectionIgnoresCommentsAndRecognizesConfiguration() throws {
        let root = try scratchDirectory("android-project-release-signing")
        defer { try? FileManager.default.removeItem(at: root) }
        let module = root.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        let buildFile = module.appendingPathComponent("build.gradle.kts")
        let project = ResolvedAndroidProject(
            projectID: "p", name: "p", root: root,
            config: AndroidProjectConfig(applicationId: "com.example.test"), autoDetected: false
        )

        try "// signingConfigs and signingConfig = are documented here\n".write(to: buildFile, atomically: true, encoding: .utf8)
        XCTAssertFalse(AndroidGradleBuild.projectHasOwnReleaseSigning(project: project))

        try #"android { signingConfigs { create("release") }; buildTypes { getByName("release") { signingConfig = signingConfigs.getByName("release") } } }"#
            .write(to: buildFile, atomically: true, encoding: .utf8)
        XCTAssertTrue(AndroidGradleBuild.projectHasOwnReleaseSigning(project: project))
    }

    func testSecretValidationRejectsTraversalAndEmbeddedNUL() {
        XCTAssertFalse(AndroidSigningSecret.isValidID("../escape"))
        XCTAssertFalse(AndroidSigningSecret.isValidID(""))
        XCTAssertTrue(AndroidSigningSecret.isValidID("release_2026-12"))
        XCTAssertFalse(AndroidSigningSecret(alias: "release", storePassword: "tiny", keyPassword: "tiny").isValid)
        XCTAssertFalse(AndroidSigningSecret(alias: "bad\0alias", storePassword: "123456", keyPassword: "123456").isValid)
    }
}
