import ApelinCore
@testable import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

/// 直接调用生产配置写入、校验和参数函数；本机无 Swift 测试环境时不计为已通过。
final class ObfuscationTests: XCTestCase {
    func testFlagsDefaultsAndReflectionLevels() {
        XCTAssertEqual(BasicProtection.cxxFlags(nil), [])
        XCTAssertEqual(BasicProtection.swiftFlags(nil), [])
        XCTAssertEqual(BasicProtection.linkFlags(nil, usesSwift: true), [])
        XCTAssertFalse(ProjectDocument.Obfuscation().isActive)
        XCTAssertFalse(ProjectDocument.Obfuscation(autoObjCRename: false).isActive)
        XCTAssertTrue(ProjectDocument.Obfuscation(stringEncryption: true).isActive)
        XCTAssertTrue(ProjectDocument.Obfuscation(cxxObfusheader: true).isActive)
        XCTAssertFalse(BasicProtection.randomizesBuild(nil))
        XCTAssertTrue(BasicProtection.randomizesBuild(.init(stringEncryption: true)))
        XCTAssertTrue(BasicProtection.randomizesBuild(.init(autoObjCRename: true)))
        XCTAssertTrue(BasicProtection.rewritesIR(.init(stringEncryption: true)))
        XCTAssertFalse(BasicProtection.rewritesIR(.init(autoObjCRename: true)))
        XCTAssertFalse(ProjectDocument.Obfuscation(swiftReflection: .full).isActive)
        XCTAssertEqual(BasicProtection.cxxFlags(.init(hideInlines: true)), ["-fvisibility-inlines-hidden"])
        XCTAssertEqual(BasicProtection.swiftFlags(.init(swiftReflection: .withoutNames)), ["-Xfrontend", "-disable-reflection-names"])
        XCTAssertEqual(BasicProtection.swiftFlags(.init(swiftReflection: .some(.none))), ["-Xfrontend", "-disable-reflection-metadata"])
        XCTAssertEqual(BasicProtection.linkFlags(.init(deadStrip: true), usesSwift: false), ["-Wl,-dead_strip"])
        XCTAssertEqual(BasicProtection.linkFlags(.init(deadStrip: true), usesSwift: true), ["-Xlinker", "-dead_strip"])
    }

    func testStrippingKeepsDynamicExportsAndDebugSymbolsPolicy() {
        let options = ProjectDocument.Obfuscation(stripAll: true)
        for type: ProductType in [.dylib, .bundle, .appex] {
            XCTAssertEqual(BasicProtection.stripFlags(options, productType: type, style: .nonGlobal), ["-x"])
        }
        for type: ProductType in [.app, .executable] {
            XCTAssertEqual(BasicProtection.stripFlags(options, productType: type, style: .nonGlobal), [])
            XCTAssertEqual(BasicProtection.stripFlags(options, productType: type, style: .debug), ["-S"])
        }
        XCTAssertEqual(BasicProtection.stripFlags(nil, productType: .executable, style: .nonGlobal), ["-x"])
    }

    func testEveryOptionChangesCacheIdentity() {
        let baseline = BasicProtection.cacheValue(nil)
        for options in [
            ProjectDocument.Obfuscation(deadStrip: true), .init(hideInlines: true),
            .init(swiftReflection: .withoutNames), .init(swiftReflection: .some(.none)), .init(stripAll: true),
            .init(autoObjCRename: true), .init(objcExclude: ["SecretManager"]),
            .init(stringEncryption: true), .init(cxxObfusheader: true),
            .init(bogusControlFlow: true), .init(instructionSubstitution: true),
        ] {
            XCTAssertNotEqual(BasicProtection.cacheValue(options), baseline)
        }
        XCTAssertEqual(BasicProtection.cacheValue(.init(swiftReflection: .full)), baseline)
    }

    func testWritePreservesOtherConfigurationAndChangesOnlyBuildApproval() throws {
        try withProject { folder, root in
            let file = root.appendingPathComponent(ProjectStore.projectFileName)
            let original = try StrictJSON.parse(contentsOf: file)
            let before = try ApprovalDigests.compute(original, root: root)
            let response = try ProjectMetadata.obfuscation(
                .init(projectID: "Protection", configuration: .release, members: ["deadStrip": true]), in: folder,
            )
            let updated = try StrictJSON.parse(contentsOf: file)
            XCTAssertEqual(updated["configurations"]?["Debug"], original["configurations"]?["Debug"])
            for key in ["projectID", "package", "products", "build", "environment", "displayName"] {
                XCTAssertEqual(updated[key], original[key], key)
            }
            let after = try ApprovalDigests.compute(updated, root: root)
            XCTAssertNotEqual(before.build.digest, after.build.digest)
            XCTAssertEqual(before.packaging.digest, after.packaging.digest)
            XCTAssertEqual(response.descriptionDigests.build, after.build.digest)
            XCTAssertTrue(response.enabled)
            _ = try ProjectMetadata.obfuscation(.init(projectID: "Protection", configuration: .release, members: ["deadStrip": false]), in: folder)
            XCTAssertEqual(try StrictJSON.parse(contentsOf: file), original)
        }
    }

    func testUnknownEmptyAndInapplicableWritesDoNotChangeBytes() throws {
        try withProject { folder, root in
            let file = root.appendingPathComponent(ProjectStore.projectFileName)
            let original = try Data(contentsOf: file)
            for members: [String: Bool] in [[:], ["unknownProtection": true], ["autoObjCRename": true], ["cxxObfusheader": true], ["hideInlines": true], ["swiftReflection": true]] {
                XCTAssertThrowsError(try ProjectMetadata.obfuscation(.init(projectID: "Protection", configuration: .release, members: members), in: folder))
                XCTAssertEqual(try Data(contentsOf: file), original)
            }
        }
    }

    func testAdvancedIRWritesPreserveOtherConfigurationAndPackagingDigest() throws {
        for name in ["stringEncryption", "bogusControlFlow", "instructionSubstitution"] {
            try withProject { folder, root in
                let file = root.appendingPathComponent(ProjectStore.projectFileName)
                let original = try StrictJSON.parse(contentsOf: file)
                let before = try ApprovalDigests.compute(original, root: root)
                _ = try ProjectMetadata.obfuscation(.init(projectID: "Protection", configuration: .release, members: [name: true]), in: folder)
                let updated = try StrictJSON.parse(contentsOf: file)
                XCTAssertEqual(updated["configurations"]?["Debug"], original["configurations"]?["Debug"])
                XCTAssertEqual(updated["configurations"]?["Release"]?["obfuscation"]?[name]?.boolValue, true)
                let after = try ApprovalDigests.compute(updated, root: root)
                XCTAssertNotEqual(before.build.digest, after.build.digest)
                XCTAssertEqual(before.packaging.digest, after.packaging.digest)
                _ = try ProjectMetadata.obfuscation(.init(projectID: "Protection", configuration: .release, members: [name: false]), in: folder)
                XCTAssertEqual(try StrictJSON.parse(contentsOf: file), original)
            }
        }
    }

    func testAutoRenameWritesPreserveExclusionsAndRejectMixedSwift() throws {
        try withProject { folder, root in
            let file = root.appendingPathComponent(ProjectStore.projectFileName)
            var object = try XCTUnwrap(StrictJSON.parse(contentsOf: file).objectValue)
            var products = try XCTUnwrap(object["products"]?.arrayValue)
            var product = try XCTUnwrap(products[0].objectValue)
            product["sources"] = .array([.string("Sources/*.m")])
            products[0] = .object(product)
            object["products"] = .array(products)
            var configurations = try XCTUnwrap(object["configurations"]?.objectValue)
            var release = try XCTUnwrap(configurations["Release"]?.objectValue)
            let exclusions: JSONDocument = .array([.string("SecretManager"), .string("performSecret:")])
            release["obfuscation"] = .object(JSONObject([("objcExclude", exclusions)]))
            configurations["Release"] = .object(release)
            object["configurations"] = .object(configurations)
            try ProjectManifestFormat.data(.object(object)).write(to: file)
            try Data("int main(void) { return 0; }\n".utf8).write(to: root.appendingPathComponent("Sources/main.m"))
            let original = try StrictJSON.parse(contentsOf: file)
            _ = try ProjectMetadata.obfuscation(.init(projectID: "Protection", configuration: .release, members: ["autoObjCRename": true]), in: folder)
            let enabled = try StrictJSON.parse(contentsOf: file)
            XCTAssertEqual(enabled["configurations"]?["Release"]?["obfuscation"]?["objcExclude"], exclusions)
            XCTAssertEqual(enabled["configurations"]?["Debug"], original["configurations"]?["Debug"])
            _ = try ProjectMetadata.obfuscation(.init(projectID: "Protection", configuration: .release, members: ["autoObjCRename": false]), in: folder)
            XCTAssertEqual(try StrictJSON.parse(contentsOf: file), original)

            product["sources"] = .array([.string("Sources/*.m"), .string("Sources/*.swift")])
            products[0] = .object(product)
            object["products"] = .array(products)
            try ProjectManifestFormat.data(.object(object)).write(to: file)
            try Data("func helper() {}\n".utf8).write(to: root.appendingPathComponent("Sources/Helper.swift"))
            let mixed = try Data(contentsOf: file)
            XCTAssertThrowsError(try ProjectMetadata.obfuscation(.init(projectID: "Protection", configuration: .release, members: ["autoObjCRename": true]), in: folder))
            XCTAssertEqual(try Data(contentsOf: file), mixed)
        }
    }

    func testMissingStripStepCannotBeSavedAsEnabled() throws {
        try withProject { folder, root in
            let file = root.appendingPathComponent(ProjectStore.projectFileName)
            var object = try XCTUnwrap(StrictJSON.parse(contentsOf: file).objectValue)
            var build = try XCTUnwrap(object["build"]?.objectValue)
            let steps = try XCTUnwrap(build["steps"]?.arrayValue)
            build["steps"] = .array(steps.filter { $0["type"]?.stringValue != "strip" })
            object["build"] = .object(build)
            try ProjectManifestFormat.data(.object(object)).write(to: file)
            let original = try Data(contentsOf: file)
            XCTAssertThrowsError(try ProjectMetadata.obfuscation(.init(projectID: "Protection", configuration: .release, members: ["stripAll": true]), in: folder))
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
    }

    func testLinkedManifestAndTraversalAreRejected() throws {
        try withProject { folder, root in
            let file = root.appendingPathComponent(ProjectStore.projectFileName)
            let outside = root.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("outside.json")
            let original = try Data(contentsOf: file)
            try original.write(to: outside)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
            for name in ["Protection", "../outside"] {
                XCTAssertThrowsError(try ProjectMetadata.obfuscation(.init(projectID: name, configuration: .release, members: ["deadStrip": true]), in: folder))
            }
            XCTAssertEqual(try Data(contentsOf: outside), original)
        }
    }

    private func withProject(_ body: (DataFolder, URL) throws -> Void) throws {
        let home = try scratchDirectory("apelin-protection")
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = DataFolder(home: home.path)
        let root = folder.projects.appendingPathComponent("Protection")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        let data = try Data(contentsOf: Repository.fixtures.appendingPathComponent("project/valid/cli.json"))
        var object = try XCTUnwrap(StrictJSON.parse(data).objectValue)
        var products = try XCTUnwrap(object["products"]?.arrayValue)
        var product = try XCTUnwrap(products[0].objectValue)
        product["entitlements"] = nil
        products[0] = .object(product)
        object["products"] = .array(products)
        try ProjectManifestFormat.data(.object(object)).write(to: root.appendingPathComponent(ProjectStore.projectFileName))
        try Data("int main(void) { return 0; }\n".utf8).write(to: root.appendingPathComponent("Sources/main.c"))
        try body(folder, root)
    }
}
