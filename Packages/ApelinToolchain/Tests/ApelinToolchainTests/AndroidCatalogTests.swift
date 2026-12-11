@testable import ApelinToolchain
import Foundation
import XCTest

final class AndroidCatalogTests: XCTestCase {
    func testCatalogKeepsBaseAndNDKPresetsSeparate() {
        XCTAssertEqual(AndroidCatalog.basePresetIDs.count, 5)
        XCTAssertEqual(AndroidCatalog.ndkPresetIDs, ["cmake-3.22.1", "ndk-27.3.13750724"])
        XCTAssertTrue(AndroidCatalog.releases.contains(where: { $0.archiveKind == .selectiveNDKZip }))
    }

    func testLocalRuntimePresetProvidesCompleteQEMUAndOptionalKernariumPairs() {
        XCTAssertEqual(AndroidCatalog.expand(componentIDs: ["local-runtime"]).map(\.id), ["android-vm-qemu-ios", "android-vm-lineage-arm64"])
        let runtimes = AndroidCatalog.releases.filter { $0.kind == "localRuntime" }
        XCTAssertEqual(runtimes.count, 4)
        XCTAssertTrue(runtimes.allSatisfy { !$0.urls.isEmpty && $0.relativeDestination.hasPrefix("runtime/") && !$0.requiredForBase })
        XCTAssertEqual(AndroidCatalog.release(id: "android-vm-qemu-ios")?.archiveKind, .tarArchive)
    }

    func testNDKFilterSelectsArm64ToolsAndSysroot() {
        XCTAssertTrue(AndroidCatalog.shouldIncludeNDKEntry("android-ndk-r27d/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang"))
        XCTAssertTrue(AndroidCatalog.shouldIncludeNDKEntry("android-ndk-r30/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang-19"))
        XCTAssertTrue(AndroidCatalog.shouldIncludeNDKEntry("android-ndk-r30/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang++-19"))
        XCTAssertTrue(AndroidCatalog.shouldIncludeNDKEntry("android-ndk-r27d/toolchains/llvm/prebuilt/darwin-x86_64/sysroot/usr/lib/aarch64-linux-android/libc.so"))
        XCTAssertFalse(AndroidCatalog.shouldIncludeNDKEntry("android-ndk-r27d/toolchains/llvm/prebuilt/darwin-x86_64/sysroot/usr/lib/x86_64-linux-android/libc.so"))
        XCTAssertFalse(AndroidCatalog.shouldIncludeNDKEntry("android-ndk-r30/toolchains/llvm/prebuilt/darwin-x86_64/bin/clangd"))
        XCTAssertFalse(AndroidCatalog.shouldIncludeNDKEntry("android-ndk-r27d/toolchains/llvm/prebuilt/darwin-x86_64/lib/linux/host/libclang_rt.a"))
        XCTAssertFalse(AndroidCatalog.shouldIncludeNDKEntry("android-ndk-r27d//toolchains/llvm/prebuilt/darwin-x86_64/bin/clang"))
        XCTAssertFalse(AndroidCatalog.shouldIncludeNDKEntry("android-ndk-r27d/toolchains/llvm/./bin/clang"))
        XCTAssertFalse(AndroidCatalog.shouldIncludeNDKEntry("android-ndk-r27d/toolchains/llvm/../escape"))
    }

    func testRemoteZIPRejectsTraversalBeforeAnyExtraction() {
        let directory = centralDirectoryEntry("android-ndk-r27d/toolchains/llvm/../escape")
        XCTAssertThrowsError(try AndroidRemoteZip.parseCentralDirectory(directory) { _ in true })
    }

    func testRemoteZIPParsesFilteredCentralDirectoryEntry() throws {
        let name = "android-ndk-r27d/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang"
        let directory = centralDirectoryEntry(name)
        let entries = try AndroidRemoteZip.parseCentralDirectory(directory) { AndroidCatalog.shouldIncludeNDKEntry($0) }
        XCTAssertEqual(entries.map(\.relativePath), ["toolchains/llvm/prebuilt/darwin-x86_64/bin/clang"])
        XCTAssertEqual(AndroidRemoteZip.coalesceBatches(entries: entries, archiveTotalSize: 2048).count, 1)
    }

    func testEOCDParsesEntryCountAndMaximumComment() throws {
        let directory = centralDirectoryEntry("android-ndk-r27d/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang")
        let comment = Data(repeating: 0x41, count: Int(UInt16.max))
        let parsed = try AndroidRemoteZip.parseEOCD(tail: endOfCentralDirectory(directory, comment: comment))
        XCTAssertEqual(parsed.cdOffset, 0)
        XCTAssertEqual(parsed.cdSize, UInt64(directory.count))
        XCTAssertEqual(parsed.entryCount, 1)
    }

    func testEOCDSkipsSignatureLikeBytesInsideComment() throws {
        let directory = centralDirectoryEntry("android-ndk-r27d/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang")
        var comment = Data([0x50, 0x4B, 0x05, 0x06])
        comment.append(Data(repeating: 0x42, count: 30))
        let parsed = try AndroidRemoteZip.parseEOCD(tail: endOfCentralDirectory(directory, comment: comment))
        XCTAssertEqual(parsed.entryCount, 1)
    }

    func testEOCDRejectsMultiDiskAndInvalidCommentLength() {
        let directory = centralDirectoryEntry("android-ndk-r27d/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang")
        XCTAssertThrowsError(try AndroidRemoteZip.parseEOCD(tail: endOfCentralDirectory(directory, disk: 1)))
        var invalid = endOfCentralDirectory(directory)
        invalid[invalid.count - 2] = 1
        XCTAssertThrowsError(try AndroidRemoteZip.parseEOCD(tail: invalid))
    }

    func testCentralDirectoryRejectsEncryptionAndEntryCountMismatch() {
        let name = "android-ndk-r27d/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang"
        XCTAssertThrowsError(try AndroidRemoteZip.parseCentralDirectory(centralDirectoryEntry(name, flags: 1)) { _ in true })
        XCTAssertThrowsError(try AndroidRemoteZip.parseCentralDirectory(centralDirectoryEntry(name), expectedEntryCount: 2) { _ in true })
    }

    private func centralDirectoryEntry(_ name: String, flags: UInt16 = 0) -> Data {
        var data = Data()
        append32(0x0201_4B50, to: &data)
        append16(20, to: &data)
        append16(20, to: &data)
        append16(flags, to: &data)
        append16(8, to: &data)
        append16(0, to: &data)
        append16(0, to: &data)
        append32(0, to: &data)
        append32(4, to: &data)
        append32(4, to: &data)
        append16(UInt16(name.utf8.count), to: &data)
        append16(0, to: &data)
        append16(0, to: &data)
        append16(0, to: &data)
        append16(0, to: &data)
        append32(0, to: &data)
        append32(0, to: &data)
        data.append(contentsOf: name.utf8)
        return data
    }

    private func endOfCentralDirectory(_ directory: Data, disk: UInt16 = 0, comment: Data = Data()) -> Data {
        var data = Data()
        append32(0x0605_4B50, to: &data)
        append16(disk, to: &data)
        append16(0, to: &data)
        append16(1, to: &data)
        append16(1, to: &data)
        append32(UInt32(directory.count), to: &data)
        append32(0, to: &data)
        append16(UInt16(comment.count), to: &data)
        data.append(comment)
        return data
    }

    private func append16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    private func append32(_ value: UInt32, to data: inout Data) {
        append16(UInt16(truncatingIfNeeded: value), to: &data)
        append16(UInt16(truncatingIfNeeded: value >> 16), to: &data)
    }
}
