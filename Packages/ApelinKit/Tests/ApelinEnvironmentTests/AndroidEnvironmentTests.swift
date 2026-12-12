import ApelinCore
import ApelinProtocol
@testable import ApelinEnvironment
import Darwin
import Foundation
import XCTest

final class AndroidEnvironmentTests: XCTestCase {
    func testCatalogOffersReviewedBaseAndNDKComponents() throws {
        let home = try TemporaryHome(self)
        let catalog = AndroidEnvironmentService(layout: home.layout).catalog().items
        XCTAssertEqual(catalog.map(\.id), [
            "jdk-17", "platform-36", "platform-34", "platform-33", "platform-35",
            "build-tools-36.0.0", "build-tools-34.0.0", "build-tools-35.0.1",
            "platform-tools-37.0.3", "gradle-8.13", "gradle-8.11.1", "gradle-8.9", "gradle-8.7",
            "cmake-3.31.6", "cmake-3.22.1", "ndk-30.0.16248370", "ndk-29.0.14206865",
            "ndk-28.2.13676358", "ndk-27.2.12479018", "ndk-27.3.13750724",
            "ndk-26.3.11579264", "ndk-25.2.9519653",
            "android-vm-qemu-ios", "android-vm-lineage-arm64",
            "android-vm-kernarium-ios17", "android-vm-kernarium-lineage24"
        ])
        XCTAssertEqual(catalog.filter(\.requiredForBase).count, 5)
        XCTAssertEqual(catalog.first(where: { $0.id == "ndk-27.3.13750724" })?.kind, .ndk)
    }

    func testStatusUsesSafeEmptyDefaults() throws {
        let home = try TemporaryHome(self)
        let status = AndroidEnvironmentService(layout: home.layout).status()
        XCTAssertFalse(status.baseReady)
        XCTAssertFalse(status.ndkReady)
        XCTAssertTrue(status.components.isEmpty)
        XCTAssertEqual(status.buildPerformanceProfile, .balanced)
        XCTAssertEqual(AndroidLocalRuntimeService(layout: home.layout).status().adbPort, 15555)
        XCTAssertFalse(status.localRuntimeReady ?? true)
    }

    func testDefaultsRejectVersionsThatAreNotInstalled() throws {
        let home = try TemporaryHome(self)
        let service = AndroidEnvironmentService(layout: home.layout)
        XCTAssertThrowsError(try service.setDefaults(AndroidSetDefaultsRequest(defaultVersions: ["gradle": "8.7"])))
    }

    func testPerformanceProfileCanBeSavedWithoutInstalledComponents() throws {
        let home = try TemporaryHome(self)
        let service = AndroidEnvironmentService(layout: home.layout)
        let status = try service.setDefaults(AndroidSetDefaultsRequest(buildPerformanceProfile: .conservative))
        XCTAssertEqual(status.buildPerformanceProfile, .conservative)
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.layout.data.androidRegistry.path))
    }

    func testQEMUArm64VirtioNetworkDisablesMissingPXEOptionROM() {
        XCTAssertEqual(
            AndroidLocalRuntimeService.qemuVirtioNetworkDeviceArgument,
            "virtio-net-pci,netdev=net0,romfile="
        )
    }

    func testQEMUTCGUsesSplitWXForIOSJIT() {
        XCTAssertEqual(
            AndroidLocalRuntimeService.qemuTCGAcceleratorArgument,
            "tcg,tb-size=256,thread=multi,split-wx=on"
        )
    }

    func testVNCReadinessProbeDetectsLoopbackListener() throws {
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { _ = Darwin.close(listener) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian)
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindResult, 0)

        var boundAddress = sockaddr_in()
        var addressLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listener, $0, &addressLength)
            }
        }
        XCTAssertEqual(nameResult, 0)
        XCTAssertEqual(Darwin.listen(listener, 1), 0)
        XCTAssertTrue(AndroidLocalRuntimeService.isLoopbackPortListening(port: UInt16(bigEndian: boundAddress.sin_port)))
    }

    func testQEMUKeymapIsRepairedAsARegularFile() throws {
        let home = try TemporaryHome(self)
        let qemu = home.layout.data.androidRuntime.appendingPathComponent("qemu", isDirectory: true)
        try home.layout.make(qemu.appendingPathComponent("share/qemu", isDirectory: true))
        try AndroidLocalRuntimeService.prepareQEMUKeymap(at: qemu)

        let keymap = qemu.appendingPathComponent("share/qemu/keymaps/en-us")
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: keymap.path))
        XCTAssertTrue(String(data: try Data(contentsOf: keymap), encoding: .utf8)?.contains("Escape 0x01") == true)
        var metadata = stat()
        XCTAssertEqual(lstat(keymap.path, &metadata), 0)
        XCTAssertEqual(metadata.st_mode & S_IFMT, S_IFREG)
    }

    func testLocalRuntimeReadyRequiresEngineFirmwareAndEveryImage() throws {
        let home = try TemporaryHome(self)
        let runtime = home.layout.data.androidRuntime
        let qemu = runtime.appendingPathComponent("qemu", isDirectory: true)
        let vm = runtime.appendingPathComponent("vm-image", isDirectory: true)
        try home.layout.make(qemu.appendingPathComponent("bin", isDirectory: true))
        try home.layout.make(qemu.appendingPathComponent("share/qemu", isDirectory: true))
        try home.layout.make(vm)
        let executable = qemu.appendingPathComponent("bin/qemu-system-aarch64")
        try Data([0x7F, 0x45, 0x4C, 0x46]).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try Data().write(to: qemu.appendingPathComponent("share/qemu/edk2-aarch64-code.fd"))
        try Data().write(to: vm.appendingPathComponent("vda.qcow2"))
        try Data([0xEF, 0x49]).write(to: vm.appendingPathComponent("efi_vars.fd"))
        XCTAssertFalse(AndroidEnvironmentService(layout: home.layout).status().localRuntimeReady ?? true)
        try Data().write(to: vm.appendingPathComponent("vdb.qcow2"))
        XCTAssertTrue(AndroidEnvironmentService(layout: home.layout).status().localRuntimeReady ?? false)
    }

    func testEfiVarsAreExpandedToQemuRequiredSize() throws {
        let home = try TemporaryHome(self)
        let vars = home.layout.data.androidRuntime.appendingPathComponent("efi_vars.fd")
        try home.layout.make(vars.deletingLastPathComponent())
        try Data([0xEF, 0x49]).write(to: vars)
        try AndroidLocalRuntimeService.prepareEFIVars(at: vars)
        XCTAssertTrue(AndroidLocalRuntimeService.isValidEFIVars(at: vars))
        let handle = try FileHandle(forReadingFrom: vars)
        defer { try handle.close() }
        XCTAssertEqual(try handle.read(upToCount: 2), Data([0xEF, 0x49]))
        let size = try FileManager.default.attributesOfItem(atPath: vars.path)[.size] as? NSNumber
        XCTAssertEqual(size?.uint64Value, AndroidLocalRuntimeService.requiredEFIVarsBytes)
    }

    func testEfiVarsLargerThanQemuRequirementAreNotTruncated() throws {
        let home = try TemporaryHome(self)
        let vars = home.layout.data.androidRuntime.appendingPathComponent("efi_vars.fd")
        try home.layout.make(vars.deletingLastPathComponent())
        XCTAssertTrue(FileManager.default.createFile(atPath: vars.path, contents: Data()))
        let handle = try FileHandle(forWritingTo: vars)
        defer { try? handle.close() }
        try handle.truncate(atOffset: AndroidLocalRuntimeService.requiredEFIVarsBytes + 1)
        XCTAssertThrowsError(try AndroidLocalRuntimeService.prepareEFIVars(at: vars))
        XCTAssertFalse(AndroidLocalRuntimeService.isUsableEFIVars(at: vars))
        let size = try FileManager.default.attributesOfItem(atPath: vars.path)[.size] as? NSNumber
        XCTAssertEqual(size?.uint64Value, AndroidLocalRuntimeService.requiredEFIVarsBytes + 1)
    }

    func testMalformedRuntimeStateIsSetAsideWithoutStartingAnything() throws {
        let home = try TemporaryHome(self)
        try home.layout.make(home.layout.data.androidRuntime)
        let state = home.layout.data.androidRuntime.appendingPathComponent("state.json")
        try Data("{not json".utf8).write(to: state)
        let response = AndroidLocalRuntimeService(layout: home.layout).status()
        XCTAssertEqual(response.state, .notInstalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: state.deletingLastPathComponent().path)
        XCTAssertTrue(siblings.contains(where: { $0.hasPrefix("state.json.unreadable-") }))
    }
}
