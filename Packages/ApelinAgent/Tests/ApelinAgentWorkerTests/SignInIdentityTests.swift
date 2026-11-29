import ApelinAgent
@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

@Suite("登录身份去重", .serialized)
struct SignInIdentityTests {
    private static func credentials(_ uid: String, token: String = "synthetic-new", tenant: String? = nil, domain: String? = nil) -> OAuthCredentials {
        var extras: [String: KWWKAI.JSONValue] = ["uid": .string(uid), "accountName": .string("相同昵称")]
        if let tenant { extras["enterpriseId"] = .string(tenant) }
        if let domain { extras["domain"] = .string(domain) }
        return OAuthCredentials(access: token, refresh: "", expires: .max, extras: extras)
    }

    @Test func `同一WorkBuddy身份轮换令牌后仍识别为重复`() {
        #expect(SignInIdentity.matches(Self.credentials("synthetic-user", token: "old"), Self.credentials("synthetic-user", token: "new"), provider: .workBuddy))
        #expect(SignInIdentity.matches(Self.credentials("synthetic-user", token: "old"), Self.credentials("synthetic-user", token: "new"), provider: .workBuddyAI))
    }

    @Test func `同昵称的不同用户及不同租户不误判`() {
        #expect(!SignInIdentity.matches(Self.credentials("one"), Self.credentials("two"), provider: .workBuddy))
        #expect(!SignInIdentity.matches(Self.credentials("one"), Self.credentials("one", tenant: "team"), provider: .workBuddy))
        #expect(!SignInIdentity.matches(Self.credentials("one", domain: "first.example"), Self.credentials("one", domain: "second.example"), provider: .workBuddy))
        #expect(SignInIdentity.matches(Self.credentials("one", domain: "FIRST.example"), Self.credentials("one", domain: "first.example"), provider: .workBuddy))
    }

    @Test func `Trae按稳定用户ID而不是新令牌判断`() {
        let first = OAuthCredentials(access: "old", refresh: "", expires: .max, extras: ["userId": .string("synthetic-user")])
        let again = OAuthCredentials(access: "new", refresh: "", expires: .max, extras: ["userId": .string("synthetic-user")])
        let other = OAuthCredentials(access: "newer", refresh: "", expires: .max, extras: ["userId": .string("another-user")])
        #expect(SignInIdentity.matches(first, again, provider: .trae))
        #expect(!SignInIdentity.matches(first, other, provider: .trae))
    }

    @Test func `没有稳定身份不凭昵称猜测但相同授权不能重复`() {
        let one = OAuthCredentials(access: "one", refresh: "", expires: .max)
        let two = OAuthCredentials(access: "two", refresh: "", expires: .max)
        let empty = OAuthCredentials(access: "", refresh: "", expires: .max)
        #expect(!SignInIdentity.matches(one, two, provider: .openRouter))
        #expect(SignInIdentity.matches(one, one, provider: .openRouter))
        #expect(!SignInIdentity.matches(empty, empty, provider: .openRouter))
    }

    @Test func `重复授权拒绝保存且原账号与目标槽位保持不变`() async throws {
        let provider = AgentProvider.workBuddy
        let second = AccountIDs.extra(provider, 2)
        let old = Self.credentials("synthetic-private-id", token: "old-SECRET")
        let candidate = Self.credentials("synthetic-private-id", token: "new-SECRET")
        let store = DeliveredCredentialSource([provider.storeID: old])
        let recorder = SignInRecorder()
        let desk = AccountDesk(store: store, login: { _, _, _ in candidate })
        try await desk.start(AgentSignInRequest(provider: provider, accountID: second), taskID: TaskID("duplicate-login"), reporter: recorder.reporter)
        try await recorder.waitFor { $0.state != nil }
        #expect(recorder.state == .failed)
        #expect(recorder.message?.contains("已添加的账号") == true)
        #expect(await store.credentials(for: provider.storeID)?.access == old.access)
        #expect(await store.credentials(for: second) == nil)
        #expect(!recorder.transcript.contains("SECRET"))
        #expect(!recorder.transcript.contains("synthetic-private-id"))
    }

    @Test func `不同身份可以保存且不改变首账号`() async throws {
        let provider = AgentProvider.workBuddyAI
        let second = AccountIDs.extra(provider, 2)
        let old = Self.credentials("one", token: "old")
        let candidate = Self.credentials("two", token: "new")
        let store = DeliveredCredentialSource([provider.storeID: old])
        let recorder = SignInRecorder()
        let desk = AccountDesk(store: store, login: { _, _, _ in candidate })
        try await desk.start(AgentSignInRequest(provider: provider, accountID: second), taskID: TaskID("different-login"), reporter: recorder.reporter)
        try await recorder.waitFor { $0.state != nil }
        #expect(recorder.state == .succeeded)
        #expect(await store.credentials(for: provider.storeID)?.access == old.access)
        #expect(await store.credentials(for: second)?.access == candidate.access)
    }

    @Test func `原槽位重新授权不被自身或其他服务商拦截`() async throws {
        let provider = AgentProvider.workBuddy
        let old = Self.credentials("one", token: "old")
        let candidate = Self.credentials("one", token: "new")
        let store = DeliveredCredentialSource([provider.storeID: old, AgentProvider.workBuddyAI.storeID: candidate])
        let recorder = SignInRecorder()
        let desk = AccountDesk(store: store, login: { _, _, _ in candidate })
        try await desk.start(AgentSignInRequest(provider: provider), taskID: TaskID("same-slot"), reporter: recorder.reporter)
        try await recorder.waitFor { $0.state != nil }
        #expect(recorder.state == .succeeded)
        #expect(await store.credentials(for: provider.storeID)?.access == candidate.access)
    }
}
