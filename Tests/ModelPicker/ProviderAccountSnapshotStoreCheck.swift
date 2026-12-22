import ApelinCore
import ApelinProtocol
import Foundation

// 独立编译生产快照存储；测试只用合成账号、临时目录和假传输。
extension ApelinService {
    static var app: ApelinService { fatalError("测试必须注入服务") }

    func agentAccountsWithKnownModels() async throws -> [AgentAccount] {
        try await agentAccountList().accounts
    }
}

extension DataFolder {
    static var app: DataFolder { fatalError("测试必须注入目录") }
}

private actor AccountSnapshotTransport: ApelinTransport {
    private var accounts: [AgentAccount] = []
    private var failing = false
    private var paused = false
    private var requests = 0
    private var pending: [CheckedContinuation<Void, Never>] = []

    var requestCount: Int { requests }

    func configure(_ accounts: [AgentAccount], failing: Bool = false, paused: Bool = false) {
        self.accounts = accounts
        self.failing = failing
        self.paused = paused
    }

    func resume() {
        let all = pending
        pending.removeAll()
        for continuation in all { continuation.resume() }
    }

    func call(_ request: WireRequest, descriptors: [OwnedDescriptor]) async throws -> (WireReply, [OwnedDescriptor]) {
        switch request.operation {
        case .agentAccountList:
            requests += 1
            let answer = accounts
            let fail = failing
            if paused { await withCheckedContinuation { pending.append($0) } }
            if fail { throw CocoaError(.fileReadUnknown) }
            return (.success(request.requestID, AgentAccountListResponse(accounts: answer)), [])
        default:
            preconditionFailure("账号快照不应调用其他服务")
        }
    }
}

@main
struct ProviderAccountSnapshotStoreCheck {
    @MainActor
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let folder = DataFolder(root: root)
        let transport = AccountSnapshotTransport()
        let service = ApelinService(transport: transport)
        let original = account("old-model")
        await transport.configure([original])
        let store = ProviderAccountSnapshotStore(folder: folder) {
            try await service.agentAccountsWithKnownModels()
        }
        precondition(store.accounts == nil, "首次运行没有快照时才需要等待首次请求")
        let initial = try await store.refresh()
        precondition(initial == [original])
        precondition(store.accounts == [original] && store.updatedAt != nil)

        let file = root.appendingPathComponent("ProviderAccountSnapshot.json")
        let data = try Data(contentsOf: file)
        let json = String(decoding: data, as: UTF8.self)
        precondition(json.contains("old-model"), "只持久化无凭据的展示数据")
        let restored = ProviderAccountSnapshotStore(folder: folder) {
            try await service.agentAccountsWithKnownModels()
        }
        precondition(store.recentlyRefreshed, "本次运行刚成功的快照可复用")
        precondition(restored.accounts == [original], "重启后应立即读取上次成功快照")
        precondition(!restored.recentlyRefreshed, "磁盘快照不能跳过启动后第一次校验")

        let fresh = account("new-model")
        await transport.configure([fresh])
        let latest = try await restored.refresh()
        precondition(latest == [fresh])
        let reopened = ProviderAccountSnapshotStore(folder: folder) {
            try await service.agentAccountsWithKnownModels()
        }
        precondition(reopened.accounts == [fresh], "成功刷新才替换磁盘快照")

        await transport.configure([], failing: true)
        do {
            _ = try await restored.refresh()
            preconditionFailure("应保留失败并暴露刷新错误")
        } catch is CocoaError {
            precondition(restored.accounts == [fresh], "网络失败不得覆盖最近有效数据")
            precondition(!restored.isRefreshing)
        }

        await transport.configure([fresh], paused: true)
        let beforeJoined = await transport.requestCount
        let first = Task { try await restored.refresh() }
        await waitForRequests(beforeJoined + 1, in: transport)
        let second = Task { try await restored.refresh() }
        await Task.yield()
        let joined = await transport.requestCount
        precondition(joined == beforeJoined + 1, "同一快照的等待者必须共用单个在途请求")
        await transport.resume()
        let firstResult = try await first.value
        let secondResult = try await second.value
        precondition(firstResult == [fresh] && secondResult == [fresh])

        await transport.configure([account("obsolete-after-relogin")], paused: true)
        let beforeInvalidation = await transport.requestCount
        let stale = Task { try await restored.refresh() }
        await waitForRequests(beforeInvalidation + 1, in: transport)
        restored.invalidateInFlight()
        precondition(!restored.recentlyRefreshed, "重登或编辑后不能复用旧快照的时效")
        await transport.resume()
        do {
            _ = try await stale.value
            preconditionFailure("重登后的旧回包必须作废")
        } catch is CancellationError {
            precondition(restored.accounts == [fresh], "失效请求不能覆盖旧的有效缓存")
        }

        restored.removeSignedOutAccount(provider: .deepSeek, accountID: "deepseek")
        precondition(restored.accounts?.isEmpty == true, "退出账号应立即从内存快照移除")
        let afterSignOut = ProviderAccountSnapshotStore(folder: folder) {
            try await service.agentAccountsWithKnownModels()
        }
        precondition(afterSignOut.accounts?.isEmpty == true, "退出账号不能在重新启动后复现")
    }

    private static func account(_ model: String) -> AgentAccount {
        AgentAccount(
            provider: .deepSeek,
            method: .apiKey,
            signedIn: true,
            account: "synthetic-account",
            models: [model],
            poolID: "synthetic-pool",
            storeID: "deepseek",
        )
    }

    private static func waitForRequests(_ count: Int, in transport: AccountSnapshotTransport) async {
        for _ in 0..<10_000 {
            if await transport.requestCount >= count { return }
            await Task.yield()
        }
        preconditionFailure("超时：账号快照请求未发出")
    }
}
