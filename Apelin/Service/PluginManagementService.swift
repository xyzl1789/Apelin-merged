import ApelinCore
import Foundation

/// 原 URL 只在文件提供者协调回调中出现；确认页之后只持有原生冻结字节。
struct PreparedPluginImport: @unchecked Sendable {
    fileprivate let native: APPreparedPlugin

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
}

/// 原生 session 保持本次目录 FD，review 保持同一原生记录。不能从页面文字重建授权对象。
struct PluginManagementReview: @unchecked Sendable {
    fileprivate let session: APPluginManagementSession
    fileprivate let native: APPluginManagementReview
    var identifier: String { native.identifier }
    var name: String { native.displayName }
    var version: String { native.version }
    var digest: String { native.reviewDigest }
    var capabilities: [String] { native.requestedCapabilities }
    var action: APPluginManagementAction { native.action }
    var previous: InstalledPlugin? { native.previousRecord.map { InstalledPlugin(native: $0) } }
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
            return try PluginManagementReview(session: session, native: session.reviewImport(prepared.native))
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
                return PluginManagementResult(record: result.record.map { InstalledPlugin(native: $0) }, removed: result.isRemoved)
            }
        }
    }
}
