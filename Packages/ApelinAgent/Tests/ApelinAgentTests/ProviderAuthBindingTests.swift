@testable import ApelinAgent
import Foundation
import KWWKAI
import Testing

@Suite("多账号认证绑定", .serialized)
struct ProviderAuthBindingTests {
    @Test(arguments: ["openai-api-key", "google-api-key", "anthropic-api-key", "openrouter"])
    func `原生API密钥按账号绑定而不被后一次解析覆盖`(providerID: String) async throws {
        let source = DeliveredCredentialSource([
            providerID: OAuthCredentials(access: "synthetic-first", refresh: "", expires: .max),
            providerID + "#2": OAuthCredentials(access: "synthetic-second", refresh: "", expires: .max),
        ])
        let manager = OAuthManager(source: source, providers: [])
        let first = try #require(try await ProviderRegistration.resolve(storeID: providerID, manager: manager))
        let second = try #require(try await ProviderRegistration.resolve(storeID: providerID + "#2", manager: manager))
        let firstAuth = try #require(try await first.authResolver?(first.model, nil))
        let secondAuth = try #require(try await second.authResolver?(second.model, nil))
        #expect(firstAuth.token == "synthetic-first")
        #expect(secondAuth.token == "synthetic-second")
        switch (providerID, firstAuth.scheme) {
        case ("google-api-key", .queryKey(name: "key")),
             ("anthropic-api-key", .apiKeyHeader(name: "x-api-key")):
            break
        case ("openai-api-key", .bearer), ("openrouter", .bearer):
            break
        default:
            Issue.record("认证方式与提供商不符")
        }
    }

    @Test
    func `附加OAuth账号始终读取本账号的实时凭据`() async throws {
        let source = DeliveredCredentialSource([
            "openai-codex": OAuthCredentials(access: "synthetic-primary", refresh: "", expires: .max),
            "openai-codex#2": OAuthCredentials(access: "synthetic-old", refresh: "", expires: .max),
        ])
        let manager = OAuthManager(source: source, providers: [])
        let resolved = try #require(try await ProviderRegistration.resolve(storeID: "openai-codex#2", manager: manager))
        await source.store(OAuthCredentials(access: "synthetic-new", refresh: "", expires: .max), for: "openai-codex#2")
        #expect(try await resolved.authResolver?(resolved.model, nil)?.token == "synthetic-new")
        #expect(try await manager.credentials(for: "openai-codex")?.access == "synthetic-primary")
        await source.remove("openai-codex#2")
        #expect(try await resolved.authResolver?(resolved.model, nil) == nil)
    }

    @Test
    func `别名拒绝回调传回原账号而不误续期首账号`() async throws {
        let source = RenewingSource()
        let manager = OAuthManager(source: source, providers: [])
        let alias = AccountAliasedCredentialSource(manager: manager, alias: "openai-codex", target: "openai-codex#2")
        #expect(await alias.providerIds() == ["openai-codex"])
        #expect(try await alias.credentials(for: "another-provider") == nil)
        let renewed = try await alias.credentialsAfterRejection(of: "synthetic-old", for: "openai-codex")
        #expect(renewed?.access == "synthetic-renewed")
        #expect(await source.rejectedIDs == ["openai-codex#2"])
    }

    private actor RenewingSource: OAuthCredentialSource {
        private(set) var rejectedIDs: [String] = []
        private var token = "synthetic-old"

        func providerIds() async -> [String] { ["openai-codex#2"] }

        func credentials(for providerId: String) async throws -> OAuthCredentials? {
            guard providerId == "openai-codex#2" else { return nil }
            return OAuthCredentials(access: token, refresh: "", expires: .max)
        }

        func credentialsAfterRejection(of access: String, for providerId: String) async throws -> OAuthCredentials? {
            rejectedIDs.append(providerId)
            guard access == token, providerId == "openai-codex#2" else { return nil }
            token = "synthetic-renewed"
            return try await credentials(for: providerId)
        }
    }
}
