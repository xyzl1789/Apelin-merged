import ApelinAgent
@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

/// 所有凭据、续期和签到操作均为合成值，不发起真实网络请求。
@Suite("Qoder 签到续期的账号隔离", .serialized)
struct QoderCheckInAccountTests {
    private actor Store: CredentialSource {
        var entries: [String: OAuthCredentials]
        var failWrites = false
        init(_ entries: [String: OAuthCredentials]) { self.entries = entries }
        func providerIds() -> [String] { entries.keys.sorted() }
        func credentials(for id: String) -> OAuthCredentials? { entries[id] }
        func store(_ credentials: OAuthCredentials, for id: String) throws {
            if failWrites { throw CocoaError(.fileWriteNoPermission) }
            entries[id] = credentials
        }
        func remove(_ id: String) { entries.removeValue(forKey: id) }
        func refuseWrites() { failWrites = true }
    }

    private actor Probe {
        var calls: [CheckInPlatform] = []
        var renewals = 0
        var held = false
        var continuation: CheckedContinuation<Void, Never>?
        func blockRefresh() { held = true }
        func waitForRefresh() async throws {
            for _ in 0..<2_000 {
                if continuation != nil { return }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            throw ApelinError(.internal, "合成续期未到达等待点")
        }
        func release() { held = false; continuation?.resume(); continuation = nil }
        func run(_ platform: CheckInPlatform, _ credentials: OAuthCredentials?) -> CheckInResult {
            calls.append(platform)
            let ready = credentials?.extras["deviceToken"] == .string("dt-synthetic-new")
            return CheckInResult(platform: platform, outcome: ready ? .nothingToDo : .failed,
                                 reason: ready ? nil : .signedOut)
        }
        func refresh(_ platform: CheckInPlatform, _ credentials: OAuthCredentials) async -> OAuthCredentials {
            renewals += 1
            if held { await withCheckedContinuation { continuation = $0 } }
            var next = credentials
            next.extras["deviceToken"] = .string("dt-synthetic-new")
            next.extras["deviceRefresh"] = .string("drt-synthetic-new")
            return next
        }
    }

    private static func credentials(_ uid: String = "synthetic-user") -> OAuthCredentials {
        OAuthCredentials(access: "jt-synthetic-chat", refresh: "jrt-synthetic-chat", expires: .max,
                         extras: ["uid": .string(uid), "deviceToken": .string("dt-synthetic-old"),
                                  "deviceRefresh": .string("drt-synthetic-old")])
    }
    private static func home() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    @Test func `两站只续期所选账号并保存完整设备对后重试且缓存不含凭据`() async throws {
        for platform in [CheckInPlatform.qoder, .qoderCN] {
            let home = Self.home()
            defer { try? FileManager.default.removeItem(at: home) }
            let second = platform.accountID + "#2"
            let first = Self.credentials("synthetic-first")
            let source = Store([platform.accountID: first, second: Self.credentials()])
            let probe = Probe()
            let desk = AccountDesk(store: source, checkInOperation: { await probe.run($0, $1) },
                                   qoderCheckInRefresh: { await probe.refresh($0, $1) })
            let response = try await desk.checkIn(platforms: [platform], force: false, home: home, accountIDs: [second])
            #expect(response.results.count == 1 && response.results.first?.outcome == .nothingToDo)
            #expect(response.results.first?.target.accountID == second)
            #expect(await probe.calls.count == 2)
            #expect(await probe.renewals == 1)
            #expect(await source.credentials(for: platform.accountID) == first)
            let saved = try #require(await source.credentials(for: second))
            #expect(saved.access == "jt-synthetic-chat" && saved.refresh == "jrt-synthetic-chat")
            #expect(saved.extras["deviceToken"] == .string("dt-synthetic-new"))
            #expect(saved.extras["deviceRefresh"] == .string("drt-synthetic-new"))
            _ = try await desk.checkIn(platforms: [platform], force: false, home: home, accountIDs: [second])
            #expect(await probe.calls.count == 2)
            #expect(await probe.renewals == 1)
            let file = ApelinDataRoot(home: home).url.appendingPathComponent("checkin/cache.json")
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("dt-synthetic") && !text.contains("drt-synthetic") && !text.contains("jt-synthetic"))
        }
    }

    @Test func `其它服务商即使鉴权失败也不进入Qoder续期`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let platforms = CheckInPlatform.allCases.filter { $0 != .qoder && $0 != .qoderCN }
        let source = Store(Dictionary(uniqueKeysWithValues: platforms.map { ($0.accountID, Self.credentials()) }))
        let probe = Probe()
        let desk = AccountDesk(store: source, checkInOperation: { await probe.run($0, $1) },
                               qoderCheckInRefresh: { await probe.refresh($0, $1) })
        let response = try await desk.checkIn(platforms: platforms, force: true, home: home)
        #expect(response.results.count == platforms.count)
        #expect(response.results.allSatisfy { $0.outcome == .failed && $0.reason == .signedOut })
        #expect(await probe.calls.count == platforms.count)
        #expect(await probe.renewals == 0)
    }

    @Test func `保存失败不得用仅在内存中的新设备票继续领取`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let original = Self.credentials()
        let source = Store(["qoder#2": original])
        await source.refuseWrites()
        let probe = Probe()
        let desk = AccountDesk(store: source, checkInOperation: { await probe.run($0, $1) },
                               qoderCheckInRefresh: { await probe.refresh($0, $1) })
        let response = try await desk.checkIn(platforms: [.qoder], force: true, home: home, accountIDs: ["qoder#2"])
        #expect(response.results.first?.outcome == .failed && response.results.first?.reason == .server)
        #expect(await probe.calls.count == 1)
        #expect(await source.credentials(for: "qoder#2") == original)
    }

    @Test func `续期等待中退出不得复活账号或接受迟到结果`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let source = Store(["qoder-cn#2": Self.credentials()])
        let probe = Probe()
        await probe.blockRefresh()
        let desk = AccountDesk(store: source, checkInOperation: { await probe.run($0, $1) },
                               qoderCheckInRefresh: { await probe.refresh($0, $1) })
        let running = Task { try await desk.checkIn(platforms: [.qoderCN], force: true, home: home, accountIDs: ["qoder-cn#2"]) }
        try await probe.waitForRefresh()
        try await desk.signOut(.qoderCN, accountID: "qoder-cn#2", dataRoot: ApelinDataRoot(home: home))
        await probe.release()
        #expect(try await running.value.results.isEmpty)
        #expect(await source.credentials(for: "qoder-cn#2") == nil)
        #expect(await probe.calls.count == 1)
    }

    @Test func `同uid凭据已被更新也不得用旧续期覆盖`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let source = Store(["qoder#2": Self.credentials()])
        let probe = Probe()
        await probe.blockRefresh()
        let desk = AccountDesk(store: source, checkInOperation: { await probe.run($0, $1) },
                               qoderCheckInRefresh: { await probe.refresh($0, $1) })
        let running = Task { try await desk.checkIn(platforms: [.qoder], force: true, home: home, accountIDs: ["qoder#2"]) }
        try await probe.waitForRefresh()
        var newer = Self.credentials()
        newer.refresh = "jrt-synthetic-concurrent"
        try await source.store(newer, for: "qoder#2")
        await probe.release()
        #expect(try await running.value.results.isEmpty)
        #expect(await source.credentials(for: "qoder#2") == newer)
        #expect(await probe.calls.count == 1)
    }

    @Test func `签到先保存新设备对后晚到的聊天续期不能回滚设备对`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let original = Self.credentials()
        let source = Store(["qoder#2": original])
        let probe = Probe()
        let desk = AccountDesk(store: source, checkInOperation: { await probe.run($0, $1) },
                               qoderCheckInRefresh: { await probe.refresh($0, $1) })
        // 模拟普通续期在签到之前取得旧快照，网络响应却在签到落盘后才到达。
        var lateChat = original
        lateChat.access = "jt-synthetic-new"
        lateChat.refresh = "jrt-synthetic-new"
        _ = try await desk.checkIn(platforms: [.qoder], force: true, home: home, accountIDs: ["qoder#2"])
        let adopted = try await desk.persistQoderQuotaRenewal(lateChat, replacing: original,
            accountID: "qoder#2", generation: 0, change: 0)
        #expect(adopted.access == "jt-synthetic-new" && adopted.refresh == "jrt-synthetic-new")
        #expect(adopted.extras["deviceToken"] == .string("dt-synthetic-new"))
        #expect(adopted.extras["deviceRefresh"] == .string("drt-synthetic-new"))
        #expect(await source.credentials(for: "qoder#2") == adopted)
    }

    @Test func `设备聊天双续期晚到的旧快照不能覆盖先保存的主设备对`() async throws {
        let original = OAuthCredentials(access: "dt-synthetic-old", refresh: "drt-synthetic-old", expires: 1,
            extras: ["deviceChat": .bool(true)])
        var first = original
        first.access = "dt-synthetic-first"
        first.refresh = "drt-synthetic-first"
        var late = original
        late.access = "dt-synthetic-late"
        late.refresh = "drt-synthetic-late"
        let source = Store(["qoder-cn#2": first])
        let desk = AccountDesk(store: source)
        let adopted = try await desk.persistQoderQuotaRenewal(late, replacing: original,
            accountID: "qoder-cn#2", generation: 0, change: 0)
        #expect(adopted == first)
        #expect(await source.credentials(for: "qoder-cn#2") == first)
    }

    @Test func `重试后仍拒绝不会无限续期`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let probe = Probe()
        let desk = AccountDesk(store: Store(["qoder": Self.credentials()]), checkInOperation: { platform, _ in
            _ = await probe.run(platform, nil)
            return CheckInResult(platform: platform, outcome: .failed, reason: .signedOut)
        }, qoderCheckInRefresh: { await probe.refresh($0, $1) })
        let result = try await desk.checkIn(platforms: [.qoder], force: true, home: home)
        #expect(result.results.first?.reason == .signedOut)
        #expect(await probe.calls.count == 2)
        #expect(await probe.renewals == 1)
    }
}
