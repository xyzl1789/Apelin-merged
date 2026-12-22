import ApelinCore
import ApelinProtocol
import Foundation

extension Notification.Name {
    static let providerAccountSnapshotChanged = Notification.Name("wiki.qaq.apelin.providerAccountSnapshotChanged")
}

/// 最近一次成功列出的服务商快照。数据只含 AgentAccount 的展示字段，绝不含 OAuth 或 API 凭据。
@MainActor
final class ProviderAccountSnapshotStore {
    static let shared = ProviderAccountSnapshotStore()

    private struct Snapshot: Codable {
        var version: Int
        var updatedAt: Date
        var accounts: [AgentAccount]
    }

    private let folder: DataFolder
    private let fetch: @Sendable () async throws -> [AgentAccount]
    private var writable = true
    private var cachedAccounts: [AgentAccount]?
    private var cachedAt: Date?
    // 仅复用本次运行中成功刷新的快照。磁盘数据负责首屏，不阻止启动后第一次校验。
    private var lastRefresh: ContinuousClock.Instant?
    var recentlyRefreshed: Bool {
        guard let lastRefresh else { return false }
        return lastRefresh.duration(to: .now) < .seconds(60)
    }
    private var generation = UUID()
    private var pendingID: UUID?
    private var pending: Task<[AgentAccount], Error>?
    private(set) var isRefreshing = false

    private var file: URL { folder.root.appendingPathComponent("ProviderAccountSnapshot.json") }

    var accounts: [AgentAccount]? { cachedAccounts }
    var updatedAt: Date? { cachedAt }

    init(
        folder: DataFolder = .app,
        fetch: @escaping @Sendable () async throws -> [AgentAccount] = {
            try await ApelinService.app.agentAccountsWithKnownModels()
        },
    ) {
        self.folder = folder
        self.fetch = fetch

        do {
            let data = try Data(contentsOf: file)
            do {
                let snapshot = try JSONCoding.decode(Snapshot.self, from: data)
                guard snapshot.version == 1 else {
                    writable = false
                    return
                }
                cachedAccounts = snapshot.accounts
                cachedAt = snapshot.updatedAt
            } catch {
                writable = UnreadableFile.setAside(file) != nil
            }
        } catch {
            let missing = (error as NSError).domain == NSCocoaErrorDomain
                && (error as NSError).code == NSFileReadNoSuchFileError
            writable = missing
        }
    }

    /// 同一时间只发起一次请求。每位等待者都能取得同一份成功快照，离开页面不取消共享刷新。
    @discardableResult
    func refresh() async throws -> [AgentAccount] {
        let id: UUID
        let token: UUID
        let work: Task<[AgentAccount], Error>
        if let pending, let pendingID {
            id = pendingID
            token = generation
            work = pending
        } else {
            id = UUID()
            token = generation
            let fetch = self.fetch
            work = Task { try await fetch() }
            pendingID = id
            pending = work
            isRefreshing = true
            publish()
        }

        do {
            let fresh = try await work.value
            if pendingID == id {
                if generation == token {
                    cachedAccounts = fresh
                    cachedAt = Date()
                    lastRefresh = .now
                    persist()
                }
                pendingID = nil
                pending = nil
                isRefreshing = false
                publish()
            }
            // A sign-out/configuration change invalidates an in-flight reply;
            // never return or save its now-stale account list.
            guard generation == token else { throw CancellationError() }
            try Task.checkCancellation()
            return cachedAccounts ?? fresh
        } catch {
            if pendingID == id {
                pendingID = nil
                pending = nil
                isRefreshing = false
                publish()
            }
            throw error
        }
    }

    /// Called after a successful credential change, before another list read begins.
    func invalidateInFlight() {
        discardPendingRequest()
        publish()
    }

    private func discardPendingRequest() {
        lastRefresh = nil
        generation = UUID()
        pending?.cancel()
        pending = nil
        pendingID = nil
        isRefreshing = false
    }

    /// An account explicitly signed out must not reappear from a stale disk snapshot.
    func removeSignedOutAccount(provider: AgentProvider, accountID: String?) {
        discardPendingRequest()
        guard let cachedAccounts else {
            publish()
            return
        }
        let identity = accountID ?? provider.rawValue
        let next = cachedAccounts.filter { account in
            !(account.provider == provider && (account.storeID ?? account.provider.rawValue) == identity)
        }
        guard next != cachedAccounts else {
            publish()
            return
        }
        self.cachedAccounts = next
        persist()
        publish()
    }

    private func persist() {
        guard writable, let cachedAccounts, let cachedAt else { return }
        do {
            try folder.makeLevels(to: folder.root)
            let snapshot = Snapshot(version: 1, updatedAt: cachedAt, accounts: cachedAccounts)
            try JSONCoding.encode(snapshot).write(to: file, options: .atomic)
        } catch {
            // A failed write must not hide the snapshot already available in memory.
        }
    }

    private func publish() {
        NotificationCenter.default.post(name: .providerAccountSnapshotChanged, object: nil)
    }
}
