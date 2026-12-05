@testable import ApelinBuild
import ApelinCore
import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

/// 只执行生产暂存器和字节解析，不运行任何插件或编译器。
final class StagedProtectionInputTests: XCTestCase {
    func testDefaultsKeepFlagsAndCacheUnchanged() throws {
        try withInputs { inputs in
            let staged = try StagedProtectionInputs.prepare(inputs)
            XCTAssertTrue(staged.allowsCacheReuse)
            XCTAssertEqual(staged.swiftFlags, [])
            XCTAssertEqual(staged.clangFlags(for: try XCTUnwrap(SourceLanguage(path: "a.m"))), [])
            XCTAssertEqual(staged.cacheValue, .array([]))
        }
    }

    func testHeaderSnapshotIsObjCOnlyAndOriginalReplacementCannotChangeIt() throws {
        try withInputs { original in
            var inputs = original
            let file = inputs.projectRoot.appendingPathComponent("map.h")
            let bytes = Data("#define OriginalName RenamedName\n".utf8)
            try bytes.write(to: file)
            inputs.project.configurations.Release.obfuscation = .init(objcHeaderMap: "map.h")
            inputs.checkedFiles = ["map.h": CanonicalJSON.sha256Tag(bytes)]
            let staged = try StagedProtectionInputs.prepare(inputs)
            let again = try StagedProtectionInputs.prepare(inputs)
            XCTAssertEqual(staged.cacheValue, again.cacheValue, "构建目录的随机名称不能进入缓存身份")
            XCTAssertFalse(staged.allowsCacheReuse)
            XCTAssertEqual(staged.clangFlags(for: try XCTUnwrap(SourceLanguage(path: "a.c"))), [])
            let mapped = staged.clangFlags(for: try XCTUnwrap(SourceLanguage(path: "a.m")))
            let snapshot = try XCTUnwrap(staged.objcHeaderMap)
            XCTAssertTrue(mapped.contains(snapshot))
            XCTAssertFalse(mapped.contains(file.path))
            let replacement = Data("#define OriginalName OtherName\n".utf8)
            try replacement.write(to: file, options: .atomic)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: snapshot)), bytes)
            XCTAssertThrowsError(try StagedProtectionInputs.prepare(inputs))
            inputs.checkedFiles = ["map.h": CanonicalJSON.sha256Tag(replacement)]
            XCTAssertNotEqual(staged.cacheValue, try StagedProtectionInputs.prepare(inputs).cacheValue)
            XCTAssertThrowsError(try XcodeProject.write(inputs.project, name: "Protected", root: inputs.projectRoot))
            XCTAssertFalse(FileManager.default.fileExists(atPath: inputs.projectRoot.appendingPathComponent("Protected.xcodeproj").path))
        }
    }

    func testUncheckedMissingOrLinkedInputsStopBeforeAnyCompilerRuns() throws {
        try withInputs { original in
            var inputs = original
            let file = inputs.projectRoot.appendingPathComponent("map.h")
            let bytes = Data("#pragma once\n".utf8)
            try bytes.write(to: file)
            inputs.project.configurations.Release.obfuscation = .init(objcHeaderMap: "map.h")
            XCTAssertThrowsError(try StagedProtectionInputs.prepare(inputs))
            let reporter = Collector()
            XCTAssertThrowsError(try BuildPipeline(inputs: inputs, reporter: reporter, cancellation: BuildCancellation()).run())
            XCTAssertTrue(reporter.stages.isEmpty)
            XCTAssertFalse(reporter.lines.contains { $0.hasPrefix("$ ") })
            inputs.checkedFiles = ["map.h": CanonicalJSON.sha256Tag(bytes)]
            try FileManager.default.removeItem(at: file)
            XCTAssertThrowsError(try StagedProtectionInputs.prepare(inputs))
            let other = inputs.projectRoot.appendingPathComponent("other.h")
            try bytes.write(to: other)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
            XCTAssertThrowsError(try StagedProtectionInputs.prepare(inputs))
        }
    }

    func testClangAndSwiftFlagsLoadOnlySnapshotPathsInDeclaredOrder() throws {
        try withInputs { original in
            var inputs = original
            let bytes = pluginMetadata()
            for path in ["one.dylib", "two.dylib"] {
                try bytes.write(to: inputs.projectRoot.appendingPathComponent(path))
            }
            inputs.project.configurations.Release.obfuscation = .init(
                clangPassPlugins: ["two.dylib", "one.dylib"], swiftPassPlugins: ["one.dylib"])
            inputs.toolchain.swiftRequirements = .init(version: "6.0", minimumHost: "16.0", cpuFeatures: [])
            inputs.checkedFiles = ["one.dylib": CanonicalJSON.sha256Tag(bytes), "two.dylib": CanonicalJSON.sha256Tag(bytes)]
            let staged = try StagedProtectionInputs.prepare(inputs)
            let native = staged.clangFlags(for: try XCTUnwrap(SourceLanguage(path: "a.cpp")))
            XCTAssertEqual(native, staged.clangPassPlugins.map { "-fpass-plugin=" + $0 })
            XCTAssertTrue(staged.clangPassPlugins[0].hasSuffix("two.dylib"))
            XCTAssertTrue(staged.clangPassPlugins[1].hasSuffix("one.dylib"))
            XCTAssertEqual(staged.swiftFlags, staged.swiftPassPlugins.map { "-load-pass-plugin=" + $0 })
            XCTAssertFalse(staged.allowsCacheReuse)
            for path in staged.clangPassPlugins + staged.swiftPassPlugins {
                XCTAssertTrue(path.hasPrefix(inputs.workDirectory.path + "/protection-inputs-"))
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes)
            }
        }
    }

    func testUnknownAndOldSwiftVersionsAreRefusedRegardlessOfCLTVersion() throws {
        try withInputs { original in
            var inputs = original
            inputs.project.configurations.Release.obfuscation = .init(swiftPassPlugins: ["not-loaded.dylib"])
            inputs.toolchain.version = "27.0"
            for version: String? in [nil, "5.10", "5.9", "invalid"] {
                inputs.toolchain.swiftRequirements = version.map {
                    SwiftToolchainRequirements(version: $0, minimumHost: "16.0", cpuFeatures: [])
                }
                XCTAssertThrowsError(try StagedProtectionInputs.prepare(inputs)) { error in
                    XCTAssertTrue(String(describing: error).contains("Swift 6.0"))
                }
            }
        }
    }

    func testPluginMetadataRejectsObjectsUnsignedAndUnapprovedDependencies() throws {
        XCTAssertNoThrow(try StagedProtectionInputs.validatePlugin(pluginMetadata(), path: "test.dylib"))
        XCTAssertThrowsError(try StagedProtectionInputs.validatePlugin(pluginMetadata(type: 1), path: "object.o"))
        XCTAssertThrowsError(try StagedProtectionInputs.validatePlugin(pluginMetadata(signed: false), path: "unsigned.dylib"))
        for dependency in ["@loader_path/side.dylib", "@rpath/side.dylib", "relative.dylib", "/var/jb/usr/lib/side.dylib", "/usr/lib/../../tmp/side.dylib"] {
            XCTAssertThrowsError(try StagedProtectionInputs.validatePlugin(pluginMetadata(dependency: dependency), path: "test.dylib"))
        }
    }

    private func withInputs(_ body: (BuildInputs) throws -> Void) throws {
        let scratch = try scratchDirectory("apelin-staged-protection")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let root = scratch.appendingPathComponent("project")
        let work = scratch.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let data = try Data(contentsOf: Repository.root.appendingPathComponent("Documents/Schemas/Fixtures/project/valid/cli.json"))
        let project = try ProjectValidation.load(data).project
        let inputs = BuildInputs(buildID: UUID().uuidString, projectRoot: root, project: project,
                                 configuration: .release, bootstrap: .rootless,
                                 toolchain: RegisteredToolchain(id: "test", digest: "sha256:" + String(repeating: "a", count: 64),
                                                              version: "15.3", path: scratch.path, components: ["c-family"]),
                                 sdk: RegisteredSDK(id: "test", digest: "sha256:" + String(repeating: "b", count: 64),
                                                    version: "17.4", path: scratch.path),
                                 catalog: ExtensionCatalog(directory: scratch.appendingPathComponent("extensions")),
                                 workDirectory: work, installRoot: "/", home: scratch.path)
        try body(inputs)
    }

    /// 最小 Mach-O 元数据：签名命令只是结构夹具，不代表密码学签名有效，也绝不加载执行。
    private func pluginMetadata(type: UInt32 = 6, signed: Bool = true,
                                dependency: String = "/usr/lib/libSystem.B.dylib") -> Data {
        func words(_ values: [UInt32]) -> Data {
            var data = Data()
            for value in values {
                var little = value.littleEndian
                withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
            }
            return data
        }
        var name = Data(dependency.utf8)
        name.append(0)
        while name.count % 8 != 0 { name.append(0) }
        var commands = words([0xc, UInt32(24 + name.count), 24, 0, 0, 0])
        commands.append(name)
        if signed {
            let offset = UInt32(32 + commands.count + 16)
            commands.append(words([0x1d, 16, offset, 8]))
        }
        var data = words([0xfeedfacf, 0x0100000c, 0, type, signed ? 2 : 1, UInt32(commands.count), 0, 0])
        data.append(commands)
        if signed { data.append(Data(repeating: 0, count: 8)) }
        return data
    }
}
