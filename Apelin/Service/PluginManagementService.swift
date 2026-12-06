import ApelinCore
import CryptoKit
import Foundation

/// 原 URL 只在文件提供者协调回调中出现；确认页之后只持有原生冻结字节。
struct PreparedPluginImport: @unchecked Sendable {
    fileprivate let native: APPreparedPlugin
    fileprivate var catalogItem: PluginCatalogItem? = nil

    static func read(_ coordinatedURL: URL) throws -> Self {
        var error: NSError?
        guard let value = APPreparePluginAtURL(coordinatedURL, &error) else {
            throw error ?? CocoaError(.fileReadUnknown)
        }
        return Self(native: value)
    }
}

struct PluginCatalog: Sendable {
    let records: [InstalledPlugin]
    let warnings: [String]
}

struct PluginManagementResult: Sendable {
    let record: InstalledPlugin?
    let removed: Bool
    var warnings: [String] = []
}

/// 原生 session 保持本次目录 FD，review 保持同一原生记录。不能从页面文字重建授权对象。
struct PluginManagementReview: @unchecked Sendable {
    fileprivate let session: APPluginManagementSession
    fileprivate let native: APPluginManagementReview
    fileprivate var catalogItem: PluginCatalogItem? = nil
    fileprivate var dataRoot: URL? = nil
    var identifier: String { native.identifier }
    var name: String { native.displayName }
    var version: String { native.version }
    var digest: String { native.reviewDigest }
    var capabilities: [String] { native.requestedCapabilities }
    var action: APPluginManagementAction { native.action }
    var previous: InstalledPlugin? { native.previousRecord.map { InstalledPlugin(native: $0) } }
    var manifestJSON: String { native.reviewedManifestJSON }
    var entrySource: String { native.reviewedEntrySource }
    var resourcePaths: [String] { native.reviewedResourcePaths }
}

enum PluginManagementService {
    private static let io = DispatchQueue(label: "com.xyzl.apelin.plugin-management", qos: .userInitiated)

    private static func perform<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        // 文件事务一旦入队就等原生操作及回读真正结束；取消不会提前释放维护租约。
        return try await withCheckedThrowingContinuation { continuation in
            io.async {
                do { continuation.resume(returning: try autoreleasepool(invoking: work)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func listing(root: URL = DataFolder.app.root) async throws -> PluginCatalog {
        try await perform {
            let store = try APPluginStore(dataRoot: root, create: false)
            let listing = try store.readListing()
            return PluginCatalog(records: listing.records.map { InstalledPlugin(native: $0) }, warnings: listing.warnings)
        }
    }

    static func snapshot(_ identifier: String, root: URL = DataFolder.app.root) async throws -> InstalledPlugin? {
        try await perform {
            let store = try APPluginStore(dataRoot: root, create: false)
            return try store.snapshot(identifier: identifier).map { InstalledPlugin(native: $0) }
        }
    }

    static func reviewImport(_ prepared: PreparedPluginImport, root: URL = DataFolder.app.root) async throws -> PluginManagementReview {
        try await perform {
            let store = try APPluginStore(dataRoot: root, create: true)
            let session = APPluginManagementSession(store: store)
            return try PluginManagementReview(session: session, native: session.reviewImport(prepared.native), catalogItem: prepared.catalogItem, dataRoot: root)
        }
    }

    static func review(_ record: InstalledPlugin, action: APPluginManagementAction, root: URL = DataFolder.app.root) async throws -> PluginManagementReview {
        try await perform {
            let store = try APPluginStore(dataRoot: root, create: false)
            let session = APPluginManagementSession(store: store)
            return try PluginManagementReview(session: session, native: session.reviewRecord(record.native, action: action))
        }
    }

    static func commit(_ review: PluginManagementReview) async throws -> PluginManagementResult {
        try await PluginSupervisor.shared.withStoppedPlugin(review.identifier) {
            try await perform {
                let result = try review.session.commit(review.native)
                let record = result.record.map { InstalledPlugin(native: $0) }
                var warnings: [String] = []
                if let item = review.catalogItem, let root = review.dataRoot, let record {
                    do { try PluginStoreService.rememberSource(item, record: record, root: root) }
                    catch { warnings.append("插件事务已回读，但来源信息未保存：\(error.localizedDescription)") }
                }
                return PluginManagementResult(record: record, removed: result.isRemoved, warnings: warnings)
            }
        }
    }
}

struct PluginExportArtifact: @unchecked Sendable {
    fileprivate let native: APPluginPackageExport
    var url: URL { native.url }
    func finish() async throws { try await PluginManagementService.finishExport(self) }
}

extension Notification.Name {
    static let apelinPluginConfigurationChanged = Notification.Name("com.xyzl.apelin.plugin-configuration-changed")
    static let apelinOpenPluginCreatorPrompt = Notification.Name("com.xyzl.apelin.plugin-creator-prompt")
}

extension PluginManagementService {
    static func prepareDownload(_ data: Data, item: PluginCatalogItem) async throws -> PreparedPluginImport {
        try await perform {
            guard data.count <= PluginCatalogService.archiveLimit else { throw PluginCatalogFailure.tooLarge }
            if let expected = item.entry.sha256 {
                let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard actual == expected.lowercased() else { throw PluginCatalogFailure.checksum }
            }
            var error: NSError?
            guard let prepared = APPrepareManagedPluginArchive(data, item.entry.id, item.entry.version, &error) else {
                throw error ?? PluginCatalogFailure.identity
            }
            return PreparedPluginImport(native: prepared, catalogItem: item)
        }
    }
    static func create(identifier: String, name: String, root: URL = DataFolder.app.root) async throws -> PluginManagementReview {
        let prepared: PreparedPluginImport = try await perform {
            var error: NSError?
            guard let native = APCreateManagedPlugin(identifier, name, &error) else { throw error ?? PluginManagementDataFailure.invalidValue }
            return PreparedPluginImport(native: native)
        }
        let review = try await reviewImport(prepared, root: root)
        guard review.previous == nil else { throw PluginManagementDataFailure.sourceExists }
        return review
    }
    static func export(_ record: InstalledPlugin, root: URL = DataFolder.app.root) async throws -> PluginExportArtifact {
        try await perform {
            let store = try APPluginStore(dataRoot: root, create: false)
            var error: NSError?
            guard let native = APExportManagedPlugin(store, record.native, FileManager.default.temporaryDirectory, &error) else {
                throw error ?? CocoaError(.fileWriteUnknown)
            }
            return PluginExportArtifact(native: native)
        }
    }
    fileprivate static func finishExport(_ artifact: PluginExportArtifact) async throws {
        // 页面任务取消后仍要收回本对象创建的导出；只清理身份未变文件，不能因取消跳过。
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            io.async {
                do { try artifact.native.finish(); continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
    static func configuration(_ record: InstalledPlugin, root: URL = DataFolder.app.root) async throws -> PluginConfigurationSnapshot {
        try await perform {
            let store = try APPluginStore(dataRoot: root, create: false)
            try store.validate(record.native)
            let snapshot = try PluginStoreService.configuration(record, root: root)
            try store.validate(record.native)
            return snapshot
        }
    }
    static func saveConfiguration(_ snapshot: PluginConfigurationSnapshot, key: String, value: JSONValue, root: URL = DataFolder.app.root) async throws -> PluginConfigurationSnapshot {
        let updated: PluginConfigurationSnapshot = try await perform {
            let store = try APPluginStore(dataRoot: root, create: false)
            try store.validate(snapshot.record.native)
            let result = try PluginStoreService.saveConfiguration(snapshot, key: key, value: value)
            try store.validate(snapshot.record.native)
            return result
        }
        // 只通知已运行实例重新读取，不启动实例、不转交来自插件或索引的提示文字。
        await MainActor.run {
            NotificationCenter.default.post(name: .apelinPluginConfigurationChanged, object: snapshot.record.identifier)
        }
        return updated
    }
}
