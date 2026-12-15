import ApelinAgent
@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

/// 所有凭据和领取结果都是合成值；注入操作禁止访问真实签到接口。
@Suite("多账号签到隔离", .serialized)
struct CheckInAccountTests {
    private actor Store: CredentialSource {
        var entries: [String: OAuthCredentials]
        var unreadable: Set<String>
        init(_ entries: [String: OAuthCredentials], unreadable: Set<String> = []) {
            self.entries = entries
            self.unreadable = unreadable
        }
        func providerIds() -> [String] { entries.keys.sorted() }
        func credentials(for id: String) throws -> OAuthCredentials? {
            if unreadable.contains(id) { throw CocoaError(.fileReadCorruptFile) }
            return entries[id]
        }
        func store(_ credentials: OAuthCredentials, for id: String) { entries[id] = credentials }
        func remove(_ id: String) { entries.removeValue(forKey: id) }
    }

    private actor Probe {
        var calls: [String] = []
        var blocked: Set<String> = []
        var failures: Set<String> = []
        var pending: [String: CheckedContinuation<Void, Never>] = [:]
        func configure(blocked: Set<String> = [], failures: Set<String> = []) {
            self.blocked = blocked
            self.failures = failures
        }
        func run(_ platform: CheckInPlatform, _ saved: OAuthCredentials?) async -> CheckInResult {
            let token = saved?.access ?? "未登录"
            calls.append(token)
            if blocked.contains(token) { await withCheckedContinuation { pending[token] = $0 } }
            if saved == nil { return CheckInResult(platform: platform, outcome: .notSignedIn, reason: .signedOut) }
            return CheckInResult(platform: platform, outcome: failures.contains(token) ? .failed : .nothingToDo,
                                 reason: failures.contains(token) ? .network : nil)
        }
        func release(_ token: String) { blocked.remove(token); pending.removeValue(forKey: token)?.resume() }
        func waitUntilBlocked(_ token: String) async throws {
            for _ in 0..<2_000 {
                if pending[token] != nil { return }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            throw ApelinError(.internal, "合成签到没有到达等待点")
        }
    }

    private static func credentials(_ id: String, token: String? = nil) -> OAuthCredentials {
        OAuthCredentials(access: token ?? "synthetic-\(id)", refresh: "", expires: .max,
                         extras: ["uid": .string(id), "userId": .string(id)])
    }
    private static func home() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
    private static func file(_ home: URL) -> URL {
        ApelinDataRoot(home: home).url.appendingPathComponent("checkin/cache.json")
    }
    private static func writeLegacy(_ results: [CheckInResult], home: URL) throws {
        struct Cache: Encodable { var day: String; var results: [CheckInResult] }
        let formatter = DateFormatter()
        formatter.calendar = Calendar.current
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        try FileManager.default.createDirectory(at: file(home).deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Cache(day: formatter.string(from: Date()), results: results)).write(to: file(home))
    }

    @Test func `各平台的首账号与附加账号分别执行并复用自己的当天缓存`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        var entries: [String: OAuthCredentials] = [:]
        for platform in CheckInPlatform.allCases {
            for id in [platform.accountID, AgentAccountID.extra(platform.accountID, 2)] { entries[id] = Self.credentials(id) }
        }
        let probe = Probe()
        let desk = AccountDesk(store: Store(entries), checkInOperation: { await probe.run($0, $1) })
        let first = try await desk.checkIn(platforms: [], force: false, home: home)
        #expect(entries.count == 2 * CheckInPlatform.allCases.count)
        #expect(first.results.count == entries.count)
        #expect(Set(first.results.map(\.target)).count == entries.count)
        #expect(Set(first.results.compactMap(\.accountID)) == Set(entries.keys))
        #expect(await probe.calls.count == entries.count)
        let second = try await desk.checkIn(platforms: [], force: false, home: home)
        #expect(second == first)
        #expect(await probe.calls.count == entries.count, "缓存命中不能重复调用任何账号")
        let text = try String(contentsOf: Self.file(home), encoding: .utf8)
        #expect(!text.contains("synthetic-"), "缓存不得包含令牌")
    }

    @Test func `其它平台的无账号旧记录只归首账号而新增账号仍单独请求`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try Self.writeLegacy([CheckInResult(platform: .workBuddy, outcome: .alreadyClaimed, credit: "8")], home: home)
        let targets = [CheckInTarget(platform: .workBuddy), CheckInTarget(platform: .workBuddy, accountID: "workbuddy#2")]
        let entries = ["workbuddy": Self.credentials("one"), "workbuddy#2": Self.credentials("two")]
        let probe = Probe()
        let plan = CheckInService.prepare(targets: targets, credentials: entries, force: false, home: home)
        let response = await CheckInService.run(plan, operation: { await probe.run($0, $1) })
        #expect(response.results.first?.accountID == "workbuddy")
        #expect(response.results.first?.credit == "8")
        #expect(response.results.last?.accountID == "workbuddy#2")
        #expect(response.results.last?.outcome == .nothingToDo)
        #expect(await probe.calls == ["synthetic-two"])
        CheckInService.commit(response, plan: plan)
        let next = CheckInService.prepare(targets: targets, credentials: entries, force: false, home: home)
        #expect(next.cached.count == 2)
    }

    @Test func `Trae不沿用无法确认DID来源的旧缓存`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try Self.writeLegacy([CheckInResult(platform: .traeCN, outcome: .alreadyClaimed, credit: "8")], home: home)
        let plan = CheckInService.prepare(targets: [CheckInTarget(platform: .traeCN)],
            credentials: ["trae": Self.credentials("one")], force: false, home: home)
        #expect(plan.cached.isEmpty)
    }

    @Test func `只点第二账号不调用首账号且空选择不扩大为全部`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let probe = Probe()
        let desk = AccountDesk(store: Store(["qoder": Self.credentials("one"), "qoder#2": Self.credentials("two")]),
                               checkInOperation: { await probe.run($0, $1) })
        let response = try await desk.checkIn(platforms: [.qoder], force: true, home: home, accountIDs: ["qoder#2"])
        #expect(response.results.map(\.target.accountID) == ["qoder#2"])
        #expect(await probe.calls == ["synthetic-two"])
        let empty = try await desk.checkIn(platforms: [.qoder], force: true, home: home, accountIDs: [])
        #expect(empty.results.isEmpty)
        #expect(await probe.calls.count == 1)
        do {
            _ = try await desk.checkIn(platforms: [.qoder], force: true, home: home, accountIDs: ["trae#2"])
            Issue.record("跨平台账号请求应被拒绝")
        } catch let error as ApelinError { #expect(error.code == .badRequest) }
        #expect(await probe.calls.count == 1)
    }

    @Test func `同日换号不能沿用原槽位缓存但稳定身份令牌轮换可以`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let source = Store(["workbuddy#2": Self.credentials("one")])
        let probe = Probe()
        let desk = AccountDesk(store: source, checkInOperation: { await probe.run($0, $1) })
        _ = try await desk.checkIn(platforms: [.workBuddy], force: false, home: home, accountIDs: ["workbuddy#2"])
        await source.store(Self.credentials("one", token: "rotated"), for: "workbuddy#2")
        _ = try await desk.checkIn(platforms: [.workBuddy], force: false, home: home, accountIDs: ["workbuddy#2"])
        #expect(await probe.calls.count == 1)
        await source.store(Self.credentials("two"), for: "workbuddy#2")
        _ = try await desk.checkIn(platforms: [.workBuddy], force: false, home: home, accountIDs: ["workbuddy#2"])
        #expect(await probe.calls == ["synthetic-one", "synthetic-two"])
    }

    @Test func `退出第二账号的迟到结果不能回写且不抹掉首账号`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let source = Store(["trae": Self.credentials("one"), "trae#2": Self.credentials("two")])
        let probe = Probe()
        await probe.configure(blocked: ["synthetic-two"])
        let desk = AccountDesk(store: source, checkInOperation: { await probe.run($0, $1) })
        let running = Task { try await desk.checkIn(platforms: [.traeCN], force: true, home: home) }
        try await probe.waitUntilBlocked("synthetic-two")
        try await desk.signOut(.trae, accountID: "trae#2", dataRoot: ApelinDataRoot(home: home))
        await probe.release("synthetic-two")
        let response = try await running.value
        #expect(response.results.map(\.target.accountID) == ["trae"])
        let text = try String(contentsOf: Self.file(home), encoding: .utf8)
        #expect(!text.contains("trae#2"))
        await source.store(Self.credentials("two"), for: "trae#2")
        _ = try await desk.checkIn(platforms: [.traeCN], force: false, home: home, accountIDs: ["trae#2"])
        #expect(await probe.calls.filter { $0 == "synthetic-two" }.count == 2)
    }

    @Test func `在途换身份不得接受旧回包`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let source = Store(["workbuddy-ai#2": Self.credentials("one")])
        let probe = Probe()
        await probe.configure(blocked: ["synthetic-one"])
        let desk = AccountDesk(store: source, checkInOperation: { await probe.run($0, $1) })
        let running = Task { try await desk.checkIn(platforms: [.workBuddyAI], force: true, home: home, accountIDs: ["workbuddy-ai#2"]) }
        try await probe.waitUntilBlocked("synthetic-one")
        await source.store(Self.credentials("two"), for: "workbuddy-ai#2")
        await probe.release("synthetic-one")
        #expect(try await running.value.results.isEmpty)
        let plan = CheckInService.prepare(targets: [CheckInTarget(platform: .workBuddyAI, accountID: "workbuddy-ai#2")],
            credentials: ["workbuddy-ai#2": Self.credentials("two")], force: false, home: home)
        #expect(plan.cached.isEmpty)
    }

    @Test func `一个账号失败不覆盖同平台另一个账号的结果`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let probe = Probe()
        await probe.configure(failures: ["synthetic-two"])
        let desk = AccountDesk(store: Store(["qoder-cn": Self.credentials("one"), "qoder-cn#2": Self.credentials("two")]),
                               checkInOperation: { await probe.run($0, $1) })
        let response = try await desk.checkIn(platforms: [.qoderCN], force: true, home: home)
        #expect(response.results.first(where: { $0.accountID == "qoder-cn" })?.outcome == .nothingToDo)
        #expect(response.results.first(where: { $0.accountID == "qoder-cn#2" })?.reason == .network)
    }

    @Test func `单账号凭据不可读只报告本账号失败不阻断其余账号`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let source = Store(["trae": Self.credentials("one"), "trae#2": Self.credentials("two")], unreadable: ["trae#2"])
        let probe = Probe()
        let desk = AccountDesk(store: source, checkInOperation: { await probe.run($0, $1) })
        let response = try await desk.checkIn(platforms: [.traeCN], force: true, home: home)
        #expect(response.results.count == 2)
        #expect(response.results.first(where: { $0.accountID == "trae" })?.outcome == .nothingToDo)
        #expect(response.results.first(where: { $0.accountID == "trae#2" })?.reason == .server)
        #expect(await probe.calls == ["synthetic-one"])
        let text = try String(contentsOf: Self.file(home), encoding: .utf8)
        #expect(!text.contains("trae#2"), "无法识别身份的失败不得缓存到该槽位")
    }

    @Test func `同身份重新登录也必须拒绝重登前的在途签到结果`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let old = Self.credentials("one")
        let renewed = Self.credentials("one", token: "synthetic-renewed")
        let source = Store(["workbuddy#2": old])
        let probe = Probe()
        await probe.configure(blocked: [old.access])
        let desk = AccountDesk(store: source, login: { _, _, _ in renewed }, checkInOperation: { await probe.run($0, $1) })
        let running = Task { try await desk.checkIn(platforms: [.workBuddy], force: true, home: home, accountIDs: ["workbuddy#2"]) }
        try await probe.waitUntilBlocked(old.access)
        let recorder = SignInRecorder()
        try await desk.start(AgentSignInRequest(provider: .workBuddy, accountID: "workbuddy#2"),
            taskID: TaskID("checkin-same-user-relogin"), reporter: recorder.reporter)
        try await recorder.waitFor { $0.state != nil }
        #expect(recorder.state == .succeeded)
        await probe.release(old.access)
        #expect(try await running.value.results.isEmpty)
    }

    @Test func `不同账号并发请求排队后返回各自结果而不是借用前一个请求`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let probe = Probe()
        await probe.configure(blocked: ["synthetic-one"])
        let desk = AccountDesk(store: Store(["qoder": Self.credentials("one"), "qoder#2": Self.credentials("two")]),
                               checkInOperation: { await probe.run($0, $1) })
        let first = Task { try await desk.checkIn(platforms: [.qoder], force: true, home: home, accountIDs: ["qoder"]) }
        try await probe.waitUntilBlocked("synthetic-one")
        let second = Task { try await desk.checkIn(platforms: [.qoder], force: true, home: home, accountIDs: ["qoder#2"]) }
        await probe.release("synthetic-one")
        #expect(try await first.value.results.map(\.target.accountID) == ["qoder"])
        #expect(try await second.value.results.map(\.target.accountID) == ["qoder#2"])
        #expect(await probe.calls.count == 2)
    }

    @Test func `单条未知缓存保留且不会让其他账号记录丢失`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try Self.writeLegacy([CheckInResult(platform: .traeCN, outcome: .nothingToDo)], home: home)
        var root = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.file(home))) as! [String: Any]
        var rows = root["results"] as! [[String: Any]]
        rows.append(["future": "保留未知签到记录"])
        root["results"] = rows
        try JSONSerialization.data(withJSONObject: root).write(to: Self.file(home))
        let target = CheckInTarget(platform: .traeCN)
        let plan = CheckInService.prepare(targets: [target], credentials: ["trae": Self.credentials("one")], force: false, home: home)
        #expect(plan.cached.count == 1)
        CheckInService.commit(AgentCheckInResponse(results: plan.cached), plan: plan)
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.file(home))) as! [String: Any]
        let result = saved["results"] as! [[String: Any]]
        #expect(result.count == 2)
        #expect(result.contains { ($0["future"] as? String) == "保留未知签到记录" })
    }
}
