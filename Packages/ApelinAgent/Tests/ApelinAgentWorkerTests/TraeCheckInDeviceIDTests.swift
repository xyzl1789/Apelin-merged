import ApelinAgent
@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

@Suite("Trae CN 签到 DID 按账号绑定", .serialized)
struct TraeCheckInDeviceIDTests {
    private actor Store: CredentialSource {
        var entries: [String: OAuthCredentials]
        var failWrites = false
        private var holdRead = false
        private var waitingRead: CheckedContinuation<Void, Never>?
        init(_ entries: [String: OAuthCredentials]) { self.entries = entries }
        func providerIds() -> [String] { entries.keys.sorted() }
        func credentials(for id: String) async -> OAuthCredentials? {
            let snapshot = entries[id]
            if holdRead {
                holdRead = false
                await withCheckedContinuation { waitingRead = $0 }
            }
            return snapshot
        }
        func store(_ credentials: OAuthCredentials, for id: String) throws {
            if failWrites { throw CocoaError(.fileWriteNoPermission) }
            entries[id] = credentials
        }
        func remove(_ id: String) { entries.removeValue(forKey: id) }
        func refuseWrites() { failWrites = true }
        func blockNextRead() { holdRead = true }
        func waitUntilReadBlocked() async throws {
            for _ in 0 ..< 2_000 {
                if waitingRead != nil { return }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            throw ApelinError(.internal, "合成 DID 保存没有到达凭据读取等待点")
        }
        func releaseRead() { waitingRead?.resume(); waitingRead = nil }
    }

    private actor Probe {
        var deviceIDs: [String?] = []
        func check(_ platform: CheckInPlatform, _ credentials: OAuthCredentials?) -> CheckInResult {
            deviceIDs.append(credentials.flatMap(TraeCNCheckInDeviceID.stored(in:)))
            return CheckInResult(platform: platform, outcome: .nothingToDo)
        }
    }

    private static func credentials(_ id: String, deviceID: String? = nil) -> OAuthCredentials {
        var extras: [String: KWWKAI.JSONValue] = [
            "uid": .string(id),
            TraeOAuth.userIDExtra: .string(id),
            "preserveMe": .string("synthetic-other-credential"),
        ]
        if let deviceID { extras[TraeCNCheckInDeviceID.credentialKey] = .string(deviceID) }
        return OAuthCredentials(access: "trae-synthetic-access-\(id)", refresh: "trae-synthetic-refresh-\(id)",
                                expires: .max, extras: extras)
    }

    private static func home() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    @Test func `只接受官方字段或纯数字且不从UUID抽取数字`() {
        let did = "12345678901234567890"
        #expect(TraeCNCheckInDeviceID.parse(did) == did)
        #expect(TraeCNCheckInDeviceID.parse("iCubeAuthInfo://icube-dc:\(did)") == did)
        #expect(TraeCNCheckInDeviceID.parse("{\"iCubeAuthInfo://icube-dc:\(did)\":true}") == did)
        #expect(TraeCNCheckInDeviceID.parse("550e8400-e29b-41d4-a716-446655440000") == nil)
        #expect(TraeCNCheckInDeviceID.parse("device-\(did)") == nil)
        #expect(TraeCNCheckInDeviceID.parse("iCubeAuthInfo://icube-dc:550e8400-e29b-41d4-a716-446655440000") == nil)
        #expect(TraeCNCheckInDeviceID.parse("iCubeAuthInfo://icube-dc:\(did)trailing") == nil)
        #expect(TraeCNCheckInDeviceID.parse("iCubeAuthInfo://icube-dc:\(did).1") == nil)
        #expect(TraeCNCheckInDeviceID.parse("iCubeAuthInfo://icube-dc:\(did) iCubeAuthInfo://icube-dc:98765432109876543210") == nil)
        #expect(TraeCNCheckInDeviceID.parse("0012345678901234567890") == "0012345678901234567890")
        #expect(TraeCNCheckInDeviceID.parse(String(repeating: "1", count: 65)) == nil)
        #expect(TraeCNCheckInDeviceID.parse("１２３４５６７８９０１２３４５") == nil)
    }

    @Test func `续期只保留当前同用户绑定且旧快照不能复活已清除DID`() {
        let did = "12345678901234567890"
        let bound = Self.credentials("same-user", deviceID: did)
        let renewed = Self.credentials("same-user")
        let preserved = TraeCNCheckInDeviceID.preservingBinding(in: renewed, current: bound)
        #expect(TraeCNCheckInDeviceID.stored(in: preserved) == did)

        let stale = Self.credentials("same-user", deviceID: did)
        let cleared = TraeCNCheckInDeviceID.preservingBinding(in: stale, current: Self.credentials("same-user"))
        #expect(TraeCNCheckInDeviceID.stored(in: cleared) == nil)

        let switched = TraeCNCheckInDeviceID.preservingBinding(in: Self.credentials("new-user", deviceID: did), current: bound)
        #expect(TraeCNCheckInDeviceID.stored(in: switched) == nil)
    }

    @Test func `设置只更新目标Trae账号并让该账号签到缓存按新DID重算`() async throws {
        let home = Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let original = Self.credentials("first")
        let second = Self.credentials("second")
        let store = Store(["trae": original, "trae#2": second])
        let probe = Probe()
        let desk = AccountDesk(store: store, checkInOperation: { await probe.check($0, $1) })
        let firstDID = "12345678901234567890"
        let secondDID = "98765432109876543210"

        try await desk.setTraeCNCheckInDeviceID(firstDID, accountID: "trae#2")
        let saved = try #require(await store.credentials(for: "trae#2"))
        #expect(TraeCNCheckInDeviceID.stored(in: saved) == firstDID)
        #expect(saved.access == second.access && saved.refresh == second.refresh)
        #expect(saved.extras["preserveMe"] == .string("synthetic-other-credential"))
        #expect(await store.credentials(for: "trae") == original)

        _ = try await desk.checkIn(platforms: [.traeCN], force: false, home: home, accountIDs: ["trae#2"])
        #expect(await probe.deviceIDs == [firstDID])
        try await desk.setTraeCNCheckInDeviceID(secondDID, accountID: "trae#2")
        _ = try await desk.checkIn(platforms: [.traeCN], force: false, home: home, accountIDs: ["trae#2"])
        #expect(await probe.deviceIDs == [firstDID, secondDID])
        #expect(await store.credentials(for: "trae") == original)

        try await desk.setTraeCNCheckInDeviceID("  ", accountID: "trae#2")
        let cleared = try #require(await store.credentials(for: "trae#2"))
        #expect(TraeCNCheckInDeviceID.stored(in: cleared) == nil)
        #expect(cleared.extras["preserveMe"] == .string("synthetic-other-credential"))
    }

    @Test func `keychain 写入失败时不伪报 DID 已保存`() async throws {
        let original = Self.credentials("second")
        let store = Store(["trae#2": original])
        await store.refuseWrites()
        let desk = AccountDesk(store: store)
        do {
            try await desk.setTraeCNCheckInDeviceID("12345678901234567890", accountID: "trae#2")
            Issue.record("keychain 写入失败必须向调用方报错")
        } catch { }
        #expect(await store.credentials(for: "trae#2") == original)
    }

    @Test func `退出与初始凭据读取并发时绑定不能复活账号`() async throws {
        let store = Store(["trae#2": Self.credentials("second")])
        await store.blockNextRead()
        let desk = AccountDesk(store: store)
        let binding = Task {
            try await desk.setTraeCNCheckInDeviceID("12345678901234567890", accountID: "trae#2")
        }
        try await store.waitUntilReadBlocked()
        try await desk.signOut(.trae, accountID: "trae#2")
        await store.releaseRead()
        do {
            try await binding.value
            Issue.record("退出开始后不应保存迟到 DID")
        } catch is CancellationError { }
        #expect(await store.credentials(for: "trae#2") == nil)
    }

    @Test func `未绑定时在本地拒绝且跨服务商账号不能写DID`() async throws {
        let withoutDID = Self.credentials("unbound")
        let result = await CheckInService.checkOne(.traeCN, credentials: withoutDID)
        #expect(result.outcome == .failed && result.reason == .rejected)
        #expect(result.message?.contains("未绑定") == true)

        let store = Store(["qoder#2": Self.credentials("other")])
        let desk = AccountDesk(store: store)
        do {
            try await desk.setTraeCNCheckInDeviceID("12345678901234567890", accountID: "qoder#2")
            Issue.record("跨服务商账号必须拒绝设置 Trae DID")
        } catch let error as ApelinError {
            #expect(error.code == .badRequest)
        }
        #expect(await store.credentials(for: "qoder#2")?.extras[TraeCNCheckInDeviceID.credentialKey] == nil)
    }
}
