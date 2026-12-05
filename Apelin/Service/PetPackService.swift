import ApelinCore
import Foundation

/// 原生对象只公开不可变清单／固定私有字节；不将 NSDictionary 中的字节桥成 Data。
/// 这些 Sendable 包装只持有 let，写操作仍由原生同步器和目录锁串行保护。
struct PreparedPetPack: @unchecked Sendable {
    fileprivate let native: LPPreparedPetPack

    static func read(_ coordinatedURL: URL) throws -> Self {
        var failure: NSError?
        guard let value = LPPreparePetPackAtURL(coordinatedURL, &failure) else {
            throw failure ?? CocoaError(.fileReadUnknown)
        }
        return Self(native: value)
    }
}

struct InstalledPetPack: @unchecked Sendable {
    fileprivate let native: LPPetPackRecord
    var identifier: String { native.identifier }
    var name: String { native.displayName }
    var version: String { native.manifest["version"] as? String ?? "" }
    var author: String { native.manifest["author"] as? String ?? "" }
    var totalBytes: Int { Int(native.totalBytes) }
    var summary: String {
        let localized = native.manifest["localizedDescriptions"] as? [String: String]
        return localized?["zh-Hans"] ?? localized?["zh-CN"] ?? localized?["zh"] ?? (native.manifest["description"] as? String ?? "")
    }
}

struct PetPackCatalog: Sendable {
    let records: [InstalledPetPack]
    let warnings: [String]
}

/// 确认页面持有本次冻结字节及目录 FD，之后不再持有或读取文件提供者的 URL。
struct PetPackImport: @unchecked Sendable {
    fileprivate let store: LPPetPackStore
    fileprivate let prepared: PreparedPetPack
    let replacing: InstalledPetPack?
    var identifier: String { prepared.native.identifier }
    var name: String { prepared.native.manifest["name"] as? String ?? identifier }
    var totalBytes: Int { Int(prepared.native.totalBytes) }
}

struct PetPackTemporaryExport: @unchecked Sendable {
    fileprivate let native: LPTemporaryPetPackExport
    var fileURL: URL { native.fileURL }
}

enum PetPackService {
    // 解码、目录遍历、fsync 和清理不占用主线程，也不借 actor 重入并发写文件。
    private static let io = DispatchQueue(label: "com.xyzl.apelin.pet-packs", qos: .userInitiated)

    private static func perform<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            io.async {
                do { continuation.resume(returning: try autoreleasepool(invoking: work)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func listing(root: URL = DataFolder.app.root) async throws -> PetPackCatalog {
        try await perform {
            let store = try LPPetPackStore(dataRoot: root, create: false)
            let listing = try store.readListing()
            return PetPackCatalog(records: listing.records.map { InstalledPetPack(native: $0) }, warnings: listing.warnings)
        }
    }

    static func prepareImport(_ prepared: PreparedPetPack, root: URL = DataFolder.app.root) async throws -> PetPackImport {
        try await perform {
            let store = try LPPetPackStore(dataRoot: root, create: true)
            let replacing = try store.snapshot(identifier: prepared.native.identifier).map { InstalledPetPack(native: $0) }
            return PetPackImport(store: store, prepared: prepared, replacing: replacing)
        }
    }

    static func install(_ pending: PetPackImport) async throws {
        try await perform { try pending.store.install(pending.prepared.native, replacing: pending.replacing?.native) }
    }

    static func remove(_ record: InstalledPetPack, root: URL = DataFolder.app.root) async throws {
        try await perform {
            let store = try LPPetPackStore(dataRoot: root, create: false)
            try store.remove(record.native)
        }
    }

    static func validate(_ record: InstalledPetPack, root: URL = DataFolder.app.root) async throws {
        try await perform {
            let store = try LPPetPackStore(dataRoot: root, create: false)
            try store.validate(record.native)
        }
    }

    static func export(_ record: InstalledPetPack, root: URL = DataFolder.app.root) async throws -> PetPackTemporaryExport {
        try await perform {
            let store = try LPPetPackStore(dataRoot: root, create: false)
            let value = try store.export(record.native, temporaryRoot: FileManager.default.temporaryDirectory)
            return PetPackTemporaryExport(native: value)
        }
    }

    static func finish(_ export: PetPackTemporaryExport) async -> Bool {
        // 清理不跟随调用者取消；无论分享完成或取消，都只收回本次身份未变的文件。
        await withCheckedContinuation { continuation in
            io.async { continuation.resume(returning: export.native.finish()) }
        }
    }
}
