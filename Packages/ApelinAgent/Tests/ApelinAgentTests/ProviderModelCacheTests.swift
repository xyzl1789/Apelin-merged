@testable import ApelinAgent
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

struct ProviderModelCacheTests {
    @Test func `按运行目录和账号隔离实时模型，退出时只清理本账号`() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let root = ApelinDataRoot(home: home)
        let otherRoot = ApelinDataRoot(home: home.appendingPathComponent("other", isDirectory: true))
        let first = AgentProvider.githubCopilot.storeID
        let second = first + "#2"
        let cache = ProviderModelCache()
        let row = ProviderCachedModel(
            id: "example-v3-mini", name: "样例", contextWindow: 80_000, maxTokens: 2_000,
            acceptsImages: true, reasoning: true, efforts: ["low", "high"],
            thinkingLevelMap: ["off": nil, "low": "low", "high": "high"], wireAPI: "openai-responses",
        )
        try ApelinDataRoot.$assignedModelRoot.withValue(root) {
            #expect(cache.store([row], for: first))
            #expect(!cache.store([], for: first))
            #expect(ProviderModelCache().models(for: first) == [row])
            #expect(cache.models(for: first, dataRoot: otherRoot) == nil)
            #expect(cache.models(for: second) == nil)
            #expect(row.reasoningEfforts == [.low, .high])
            var other = row
            other.contextWindow = 40_000
            #expect(cache.store([other], for: second))
            let sibling = try #require(ModelFamilyFallback.resolve(for: "example-v4-mini", storeID: first, catalogKey: nil))
            #expect(sibling.siblingID == row.id && sibling.contextWindow == 80_000)
            #expect(ModelFamilyFallback.resolve(for: "different-v4-mini", storeID: first, catalogKey: nil) == nil)
            let relay = Model(id: "example-v4-mini", api: "openai-completions", provider: "openai-compatible")
            #expect(sibling.applying(to: relay).api == relay.api)
            #expect(row.applying(to: relay).api == relay.api)
            #expect(row.applying(to: relay, allowWireAPIOverride: true).api == "openai-responses")
            cache.remove(storeID: first)
            #expect(cache.models(for: first) == nil)
            #expect(cache.models(for: second) == [other])
        }
    }

    @Test func `兼容账号和 Copilot 可选协议，Azure 及其他账号拒绝不支持的协议`() {
        for wire in ["openai-completions", "openai-responses", "anthropic-messages"] {
            for provider in [AgentProvider.githubCopilot, .openAICompatible, .openAICompatibleEndpoint(2)] {
                #expect(ProviderRegistration.wireOverride(wire, baseStoreID: provider.storeID, azure: false) == wire)
            }
            for provider in [AgentProvider.openAICodex, .openAI, .anthropic, .deepSeek] {
                #expect(ProviderRegistration.wireOverride(wire, baseStoreID: provider.storeID, azure: false) == nil)
            }
            let azure = ProviderRegistration.wireOverride(wire, baseStoreID: AgentProvider.openAICompatible.storeID, azure: true)
            #expect(azure == AgentAPIFormat(rawValue: wire)?.rawValue)
        }
    }

    @Test func `Codex 仅在缺少档位列表时回退，显式空列表覆盖目录的加速档位`() {
        #expect(ProviderLiveDiscovery.parseCodexTiers([:]) == nil)
        #expect(ProviderLiveDiscovery.parseCodexTiers(["service_tiers": [String]()]) == [])
        #expect(ProviderLiveDiscovery.parseCodexTiers(["service_tiers": ["standard"]]) == [])
        #expect(ProviderLiveDiscovery.parseCodexTiers(["service_tiers": ["fast", "priority", "ultrafast"]]) == ["priority", "ultrafast"])
        #expect(ProviderLiveDiscovery.parseCodexTiers(["priority_processing": true]) == ["priority"])
        #expect(ProviderLiveDiscovery.parseCodexTiers(["service_tiers": [String](), "priority_processing": true]) == [])
        #expect(ProviderLiveDiscovery.parseCodexTiers(["service_tiers": ["standard"], "priority_processing": true]) == [])
        #expect(ProviderLiveDiscovery.parseCodexTiers(["service_tiers": ["ultrafast"], "priority_processing": true]) == ["ultrafast"])
        let original = Model(id: "test", api: "chatgpt-codex", provider: "openai-codex")
        let fast = ProviderResolver.applying(.init(serviceTiers: [.priority]), to: original)
        var live = ProviderCachedModel(from: fast)
        live.serviceTiers = nil
        #expect(live.applying(to: fast).compat?.serviceTiers?.map(\.rawValue) == ["priority"])
        live.serviceTiers = []
        let standard = live.applying(to: fast)
        #expect(standard.compat?.serviceTiers?.isEmpty == true)
        #expect(ProviderCachedModel(from: standard).serviceTiers == [])
    }

    @Test func `旧模型参数无需迁移，显式标准档位与自动选择分开编码`() throws {
        let legacy = Data(#"{"contextWindow":8000,"acceptsImages":false}"#.utf8)
        let old = try JSONDecoder().decode(AgentModelParameters.self, from: legacy)
        #expect(old.contextWindow == 8_000 && old.acceptsImages == false)
        #expect(old.wireAPI == nil && old.reasoningEfforts == nil && old.serviceTiers == nil)
        let standard = AgentModelParameters(serviceTiers: [])
        let data = try JSONEncoder().encode(standard)
        #expect(try JSONDecoder().decode(AgentModelParameters.self, from: data).serviceTiers == [])
    }
}
