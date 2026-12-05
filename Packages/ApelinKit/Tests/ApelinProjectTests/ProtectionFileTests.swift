import ApelinCore
@testable import ApelinProject
import Foundation
import XCTest

/// 直接调用生产文件读取及审批函数；Swift 测试须在完整工具链环境执行。
final class ProtectionFileTests: XCTestCase {
    func testDefaultsAndExplicitSwiftVersionGate() {
        XCTAssertTrue(ProtectionFiles.references(nil).isEmpty)
        XCTAssertTrue(ProtectionFiles.references(.init()).isEmpty)
        XCTAssertFalse(ProjectDocument.Obfuscation(clangPassPlugins: [], swiftPassPlugins: []).isActive)
        for version: String? in [nil, "", "5.10", "5.9.2", "6..0", "27.0-unknown"] {
            XCTAssertFalse(ProtectionFiles.supportsSwiftPassPlugins(version: version))
        }
        for version in ["6.0", "6.2.3", "7.0"] {
            XCTAssertTrue(ProtectionFiles.supportsSwiftPassPlugins(version: version))
        }
    }

    func testReadingRefusesLinksTraversalAndSizeOverflow() throws {
        let root = try scratchDirectory("apelin-protection-files")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("map.h")
        try Data("1234".utf8).write(to: file)
        XCTAssertEqual(try ProtectionFiles.read("map.h", in: root, maximumByteCount: 4), Data("1234".utf8))
        XCTAssertThrowsError(try ProtectionFiles.read("map.h", in: root, maximumByteCount: 3))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked.h"), withDestinationURL: file)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: root)
        for path in ["", "./map.h", "../map.h", "/map.h", "a/../map.h", "linked.h", "linked/map.h", "missing.h"] {
            XCTAssertThrowsError(try ProtectionFiles.read(path, in: root), path)
        }
    }

    func testBothConfigurationsDigestEveryFileAndKeepPackagingUnchanged() throws {
        let root = try scratchDirectory("apelin-protection-digest")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = Repository.fixtures.appendingPathComponent("project/valid/cli.json")
        for name in ["Debug", "Release"] {
            for kind in ["objcHeaderMap", "clangPassPlugins", "swiftPassPlugins"] {
                var document = try XCTUnwrap(StrictJSON.parse(Data(contentsOf: fixture)).objectValue)
                var products = try XCTUnwrap(document["products"]?.arrayValue)
                var product = try XCTUnwrap(products[0].objectValue)
                product["entitlements"] = nil
                products[0] = .object(product)
                document["products"] = .array(products)
                var configurations = try XCTUnwrap(document["configurations"]?.objectValue)
                var configuration = try XCTUnwrap(configurations[name]?.objectValue)
                let path = "input.bin"
                configuration["obfuscation"] = .object(JSONObject([(kind,
                    kind == "objcHeaderMap" ? .string(path) : .array([.string(path)]))]))
                configurations[name] = .object(configuration)
                document["configurations"] = .object(configurations)
                let json = JSONDocument.object(document)
                let file = root.appendingPathComponent(path)
                try Data("first".utf8).write(to: file)
                let before = try ApprovalDigests.compute(json, root: root)
                try Data("second".utf8).write(to: file)
                let after = try ApprovalDigests.compute(json, root: root)
                XCTAssertNotEqual(before.build.digest, after.build.digest)
                XCTAssertNotEqual(before.build.files[path], after.build.files[path])
                XCTAssertEqual(before.packaging, after.packaging)
                try FileManager.default.removeItem(at: file)
                XCTAssertThrowsError(try ApprovalDigests.compute(json, root: root))
            }
        }
    }
}
