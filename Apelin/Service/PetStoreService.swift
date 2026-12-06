import ApelinCore
import Foundation

struct PetStoreCatalogEntry: @unchecked Sendable {
    let native: PetStoreEntry
    var identifier: String { native.identifier }
    var name: String { native.displayName }
    var version: String { native.version }
    var author: String { native.author }
    var summary: String { native.summary }
    var builtin: Bool { native.builtin }
}

/// 仅保存原生快照，不凭版本号决定能否覆盖或删除。
struct PetStoreInstalled: @unchecked Sendable {
    let native: LPPetPackRecord
    var identifier: String { native.identifier }
    var name: String { native.displayName }
    var version: String { native.manifest["version"] as? String ?? "" }
    var builtin: Bool { PetStoreService.builtinIDs.contains(identifier) }
}
struct PetStoreListing: Sendable {
    let records: [PetStoreInstalled]
    let warnings: [String]
}

fileprivate final class PetStoreCommitToken: @unchecked Sendable {
    private let lock = NSLock()
    @objc private dynamic var consumed = false
    @objc dynamic func consume() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !consumed else { return false }
        consumed = true
        return true
    }
}

private struct PetStoreRequest: @unchecked Sendable { let client: PetStoreClient }
private struct PetStoreFrozenDownload: @unchecked Sendable { let native: PetStoreDownload }

/// 官方覆盖与普通角色各守自己的目录，不将普通导入提升为官方入口。
fileprivate enum PetStoreStorage: @unchecked Sendable {
    case ordinary(LPPetPackStore)
    case official(LPOfficialPetPackStore)
    init(root: URL, builtin: Bool, create: Bool) throws {
        if builtin { self = .official(try LPOfficialPetPackStore(dataRoot: root, create: create)) }
        else { self = .ordinary(try LPPetPackStore(dataRoot: root, create: create)) }
    }
    func snapshot(_ identifier: String) throws -> LPPetPackRecord? {
        switch self { case let .ordinary(store): return try store.snapshot(identifier: identifier); case let .official(store): return try store.snapshot(identifier: identifier) }
    }
    func install(_ pack: LPPreparedPetPack, replacing: LPPetPackRecord?) throws {
        switch self { case let .ordinary(store): try store.install(pack, replacing: replacing); case let .official(store): try store.install(pack, replacing: replacing) }
    }
    func remove(_ record: LPPetPackRecord) throws {
        switch self { case let .ordinary(store): try store.remove(record); case let .official(store): try store.remove(record) }
    }
    func validate(_ record: LPPetPackRecord) throws {
        switch self { case let .ordinary(store): try store.validate(record); case let .official(store): try store.validate(record) }
    }
}

/// 人工确认绑定这一份字节、摘要和旧目标；之后不联网、不重新解析来源。
struct PetStoreReview: @unchecked Sendable {
    fileprivate let store: PetStoreStorage
    fileprivate let download: PetStoreDownload
    fileprivate let token = PetStoreCommitToken()
    let replacing: PetStoreInstalled?
    var identifier: String { download.preparedPack.identifier }
    var name: String { download.preparedPack.manifest["name"] as? String ?? identifier }
    var version: String { download.preparedPack.manifest["version"] as? String ?? "" }
    var totalBytes: Int { Int(download.preparedPack.totalBytes) }
    var digest: String { download.reviewDigest }
    var source: String { download.source }
    var builtin: Bool { PetStoreService.builtinIDs.contains(identifier) }
}

enum PetStoreService {
    static let source = "https://raw.githubusercontent.com/1103945342/LurosPets/main/index.json"
    static let builtinIDs = ["builtin.cat", "builtin.girl", "builtin.pony", "builtin.whale"]
    private static let io = DispatchQueue(label: "com.xyzl.apelin.pet-store", qos: .userInitiated)

    private static func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            io.async {
                do { continuation.resume(returning: try autoreleasepool(invoking: work)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
    static func catalog() async throws -> [PetStoreCatalogEntry] {
        let request = PetStoreRequest(client: PetStoreClient())
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let result: [PetStoreCatalogEntry] = try await withCheckedThrowingContinuation { continuation in
                request.client.fetchCatalog { entries, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let entries { continuation.resume(returning: entries.map { PetStoreCatalogEntry(native: $0) }) }
                    else { continuation.resume(throwing: CocoaError(.fileReadUnknown)) }
                }
            }
            try Task.checkCancellation()
            return result
        }, onCancel: { request.client.cancel() })
    }
    static func listing(root: URL = DataFolder.app.root) async throws -> PetStoreListing {
        try await perform {
            let store = try LPPetPackStore(dataRoot: root, create: false)
            let ordinary = try store.readListing()
            let officialStore = try LPOfficialPetPackStore(dataRoot: root, create: false)
            let official = try officialStore.readListing()
            return PetStoreListing(records: (ordinary.records + official.records).map { PetStoreInstalled(native: $0) },
                                   warnings: ordinary.warnings + official.warnings)
        }
    }
    static func officialListing(root: URL = DataFolder.app.root) async throws -> PetStoreListing {
        try await perform {
            let store = try LPOfficialPetPackStore(dataRoot: root, create: false)
            let listing = try store.readListing()
            return PetStoreListing(records: listing.records.map { PetStoreInstalled(native: $0) }, warnings: listing.warnings)
        }
    }
    static func prepare(_ entry: PetStoreCatalogEntry, root: URL = DataFolder.app.root) async throws -> PetStoreReview {
        let request = PetStoreRequest(client: PetStoreClient())
        let frozen: PetStoreFrozenDownload = try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let result: PetStoreFrozenDownload = try await withCheckedThrowingContinuation { continuation in
                request.client.prepareEntry(entry.native) { download, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let download { continuation.resume(returning: PetStoreFrozenDownload(native: download)) }
                    else { continuation.resume(throwing: CocoaError(.fileReadUnknown)) }
                }
            }
            try Task.checkCancellation()
            return result
        }, onCancel: { request.client.cancel() })
        return try await perform {
            let store = try PetStoreStorage(root: root, builtin: entry.builtin, create: true)
            let old = try store.snapshot(entry.identifier).map { PetStoreInstalled(native: $0) }
            return PetStoreReview(store: store, download: frozen.native, replacing: old)
        }
    }
    static func install(_ review: PetStoreReview) async throws {
        try await perform {
            guard review.token.consume() else { throw CocoaError(.userCancelled) }
            try review.store.install(review.download.preparedPack, replacing: review.replacing?.native)
            guard let installed = try review.store.snapshot(review.identifier),
                  installed.manifest["version"] as? String == review.version else { throw CocoaError(.fileReadCorruptFile) }
            try review.store.validate(installed)
        }
    }
    static func restore(_ record: PetStoreInstalled, root: URL = DataFolder.app.root) async throws {
        guard record.builtin, record.native.officialOverride else { throw CocoaError(.fileReadInvalidFileName) }
        try await perform {
            let store = try PetStoreStorage(root: root, builtin: true, create: false)
            try store.remove(record.native)
            guard try store.snapshot(record.identifier) == nil else { throw CocoaError(.fileWriteUnknown) }
        }
    }
}
