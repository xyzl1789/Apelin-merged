@testable import ApelinBuild
import ApelinCore
import ApelinProject
import Foundation
import XCTest

/// 真正经过扫描、SDK 排除、原生编译、缓存门禁及产物收集；不执行或安装生成程序。
final class AutoRenamePipelineTests: XCTestCase {
    func testEveryProductAndArchitectureUsesOneMapOnlyForObjC() throws {
        let registry = try NativeBuild.requireTools()
        let scratch = try scratchDirectory("apelin-objc-rename-native")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let (home, store) = try makeHome(in: scratch)
        let catalog = ExtensionCatalog(directory: Repository.extensions)
        let created = try store.create(templateID: "wiki.qaq.apelin.dev.cli/c", name: "RenameProbe",
                                       values: [:], catalog: catalog, registry: registry)
        let native = """
        #import <Foundation/Foundation.h>
        @interface ZXUniqueProbeOwner : NSObject
        - (int)performXYZLPrivateWork;
        @end
        @implementation ZXUniqueProbeOwner
        - (int)performXYZLPrivateWork { return 0; }
        @end
        int main(void) { @autoreleasepool { return [[ZXUniqueProbeOwner new] performXYZLPrivateWork]; } }
        """
        let c = "#ifdef APELIN_AUTO_OBJC_MAP_H\n#error 映射不应进入 C\n#endif\nint helper(void) { return 0; }\n"
        let objcxx = """
        #import <Foundation/Foundation.h>
        @interface ZXUniqueProbeOwner : NSObject
        - (int)performXYZLPrivateWork;
        @end
        int cpp_helper(void) { @autoreleasepool { return [[ZXUniqueProbeOwner new] performXYZLPrivateWork]; } }
        """
        try NativeBuild.write(native, to: "Sources/Probe.m", in: created.root)
        try NativeBuild.write(objcxx, to: "Sources/Reference.mm", in: created.root)
        try NativeBuild.write(c, to: "Sources/main.c", in: created.root)
        try NativeBuild.describe(["id": "tool", "type": "executable", "name": "First",
                                  "sources": ["Sources/*.m", "Sources/*.mm", "Sources/*.c"], "frameworks": ["Foundation"], "objcARC": true], in: created.root)
        var inputs = try NativeBuild.inputs(created, bootstrap: .rootless, label: "rename", store: store,
                                            catalog: catalog, registry: registry, home: home)
        var second = inputs.project.products[0]
        second.id = "other"; second.name = "Second"
        inputs.project.products.append(second)
        inputs.project.build.steps = [
            .compile(product: "tool", flags: []), .compile(product: "other", flags: []),
            .link(product: "tool", flags: []), .link(product: "other", flags: []),
            .lipo(product: "tool"), .lipo(product: "other"), .sign(product: "tool"), .sign(product: "other"),
        ]
        inputs.project.configurations.Debug.debugInfo = false
        inputs.project.configurations.Debug.obfuscation = .init(autoObjCRename: true)
        let reporter = Collector()
        let result = try BuildPipeline(inputs: inputs, reporter: reporter, cancellation: BuildCancellation()).run()
        var headerPaths: Set<String> = []
        for id in ["tool", "other"] {
            XCTAssertNotNil(result.product(id))
            for arch in ["arm64", "arm64e"] {
                for (language, source) in [("objective-c", "Sources/Probe.m"), ("objective-c++", "Sources/Reference.mm")] {
                    let command = try XCTUnwrap(NativeBuild.command(in: reporter, "/obj/\(id)/\(arch)/", "-x \(language) -c \(source)"))
                    let tail = try XCTUnwrap(command.components(separatedBy: "-include ").last)
                    let header = try XCTUnwrap(tail.components(separatedBy: " ").first)
                    headerPaths.insert(header)
                }
                let plain = try XCTUnwrap(NativeBuild.command(in: reporter, "/obj/\(id)/\(arch)/", "-x c -c Sources/main.c"))
                XCTAssertFalse(plain.contains("-include "))
            }
        }
        XCTAssertEqual(headerPaths.count, 1)
        let header = URL(fileURLWithPath: try XCTUnwrap(headerPaths.first))
        let map = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: header.deletingLastPathComponent().appendingPathComponent("objc-map.json"))) as? [String: Any])
        let classes = try XCTUnwrap(map["classes"] as? [String: String])
        let selectors = try XCTUnwrap(map["selectors"] as? [String: String])
        let owner = try XCTUnwrap(classes["ZXUniqueProbeOwner"])
        let method = try XCTUnwrap(selectors["performXYZLPrivateWork"])
        for id in ["tool", "other"] {
            for arch in ["arm64", "arm64e"] {
                let bytes = try Data(contentsOf: inputs.workDirectory.appendingPathComponent("obj/\(id)/\(arch)/clang/Sources/Probe.m.o"))
                XCTAssertNotNil(bytes.range(of: Data((owner + "\0").utf8)))
                XCTAssertNotNil(bytes.range(of: Data((method + "\0").utf8)))
                XCTAssertNil(bytes.range(of: Data("ZXUniqueProbeOwner\0".utf8)))
                XCTAssertNil(bytes.range(of: Data("performXYZLPrivateWork\0".utf8)))
            }
        }
        XCTAssertEqual(try Data(contentsOf: created.root.appendingPathComponent("Sources/Probe.m")), Data(native.utf8))
        XCTAssertFalse(reporter.lines.contains { $0.hasSuffix("— reused") })
        XCTAssertEqual(reporter.lines.filter { $0.contains("全项目共用") }.count, 1)
    }

    func testDisabledAndUnsupportedConfigurationsStopBeforeStaging() throws {
        let registry = try NativeBuild.requireTools()
        let scratch = try scratchDirectory("apelin-objc-rename-boundary")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let (home, store) = try makeHome(in: scratch)
        let catalog = ExtensionCatalog(directory: Repository.extensions)
        let created = try store.create(templateID: "wiki.qaq.apelin.dev.cli/c", name: "RenameBoundary",
                                       values: [:], catalog: catalog, registry: registry)
        try NativeBuild.write("@implementation ZXBoundaryOwner\n@end\n", to: "Sources/Probe.m", in: created.root)
        try NativeBuild.describe(["id": "tool", "type": "executable", "name": "Boundary", "sources": ["Sources/*"]], in: created.root)
        var inputs = try NativeBuild.inputs(created, bootstrap: .rootless, label: "boundary", store: store,
                                            catalog: catalog, registry: registry, home: home)
        XCTAssertNil(try StagedObjCRename.prepare(inputs, supportIncludes: [], cancelled: { false }))
        inputs.project.configurations.Debug.obfuscation = .init(autoObjCRename: true, objcHeaderMap: "Missing.h")
        XCTAssertThrowsError(try StagedObjCRename.prepare(inputs, supportIncludes: [], cancelled: { false })) { error in
            XCTAssertTrue(String(describing: error).contains("叠加"))
        }
        inputs.project.configurations.Debug.obfuscation = .init(autoObjCRename: true)
        inputs.project.configurations.Debug.cFlags = ["-I../Outside"]
        XCTAssertThrowsError(try StagedObjCRename.prepare(inputs, supportIncludes: [], cancelled: { false })) { error in
            XCTAssertTrue(String(describing: error).contains("原始编译标志"))
        }
        inputs.project.configurations.Debug.cFlags = nil
        try NativeBuild.write("let value = 0\n", to: "Sources/Unproven.swift", in: created.root)
        XCTAssertThrowsError(try StagedObjCRename.prepare(inputs, supportIncludes: [], cancelled: { false })) { error in
            XCTAssertTrue(String(describing: error).contains("Swift 混编"))
        }
    }

    func testPreparedMapRejectsChangedSourcesNewResourcesAndProjectLinks() throws {
        let registry = try NativeBuild.requireTools()
        let scratch = try scratchDirectory("apelin-objc-rename-snapshot")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let (home, store) = try makeHome(in: scratch)
        let catalog = ExtensionCatalog(directory: Repository.extensions)
        let created = try store.create(templateID: "wiki.qaq.apelin.dev.cli/c", name: "RenameSnapshot",
                                       values: [:], catalog: catalog, registry: registry)
        let source = "@interface ZXSnapshotOwner\n@end\n@implementation ZXSnapshotOwner\n@end\n"
        try NativeBuild.write(source, to: "Sources/Probe.m", in: created.root)
        try NativeBuild.describe(["id": "tool", "type": "executable", "name": "Snapshot", "sources": ["Sources/*.m"]], in: created.root)
        var inputs = try NativeBuild.inputs(created, bootstrap: .rootless, label: "snapshot", store: store,
                                            catalog: catalog, registry: registry, home: home)
        inputs.project.configurations.Debug.obfuscation = .init(autoObjCRename: true)
        try FileManager.default.createDirectory(at: inputs.workDirectory, withIntermediateDirectories: true)
        let staged = try XCTUnwrap(StagedObjCRename.prepare(inputs, supportIncludes: [], cancelled: { false }))
        try staged.verifyInputs(cancelled: { false })
        try NativeBuild.write(source + "// 改动\n", to: "Sources/Probe.m", in: created.root)
        XCTAssertThrowsError(try staged.verifyInputs(cancelled: { false }))
        try NativeBuild.write(source, to: "Sources/Probe.m", in: created.root)
        try NativeBuild.write("{}", to: "Resources/new.json", in: created.root)
        XCTAssertThrowsError(try staged.verifyInputs(cancelled: { false }))
        try FileManager.default.createSymbolicLink(at: created.root.appendingPathComponent("Sources/Alias.h"), withDestinationURL: created.root.appendingPathComponent("Sources/Probe.m"))
        XCTAssertThrowsError(try StagedObjCRename.prepare(inputs, supportIncludes: [], cancelled: { false }))
        XCTAssertThrowsError(try staged.verifyInputs(cancelled: { true }))
    }
}
