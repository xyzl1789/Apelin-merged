@testable import ApelinAgent
import Foundation
import KWWKAI
import Testing

@Suite("自建/中转端点的客户端标识", .serialized)
struct CompatibleEndpointUserAgentTests {
    @Test
    func `缺少标识时补上 Codex CLI 身份，已有的 User-Agent 原样保留且不重复添加`() {
        let model = Model(id: "m", api: "openai-completions", provider: "openai-compatible")
        let injected = CompatibleEndpointUserAgent.applying(to: model)
        #expect(injected.headers?["User-Agent"] == "codex_cli_rs")
        #expect(injected.headers?["Originator"] == "codex_cli_rs")
        #expect(injected.id == model.id)
        #expect(injected.api == model.api)
        #expect(injected.baseURL == model.baseURL)

        var custom = model
        custom.headers = ["user-agent": "Custom/2.0"]
        let kept = CompatibleEndpointUserAgent.applying(to: custom)
        #expect(kept.headers?["user-agent"] == "Custom/2.0")
        #expect(kept.headers?["User-Agent"] == nil)
        #expect(kept.headers?["Originator"] == nil)
    }

    @Test
    func `自定义 User-Agent 非空时替代默认身份且不带 Originator，空白时沿用默认`() {
        let model = Model(id: "m", api: "openai-completions", provider: "openai-compatible")
        let custom = CompatibleEndpointUserAgent.applying(to: model, customUserAgent: "claude-cli/1.0 (iOS)")
        #expect(custom.headers?["User-Agent"] == "claude-cli/1.0 (iOS)")
        #expect(custom.headers?["Originator"] == nil)

        let blank = CompatibleEndpointUserAgent.applying(to: model, customUserAgent: "   ")
        #expect(blank.headers?["User-Agent"] == "codex_cli_rs")
        #expect(blank.headers?["Originator"] == "codex_cli_rs")
    }

    @Test
    func `Azure v1 端点保留已有路径，旧版 Chat Completions 可从模型 ID 补部署名`() {
        let v1 = "https://azure.example.invalid/openai/v1"
        #expect(ProviderRegistration.azureEndpoint(v1, format: .chatCompletions)?.path == "/openai/v1/chat/completions")
        #expect(ProviderRegistration.azureEndpoint(v1, format: .responses)?.path == "/openai/v1/responses")
        let legacy = "https://azure.example.invalid/openai?api-version=2025-04-01-preview"
        #expect(ProviderRegistration.azureEndpoint(legacy, format: .chatCompletions, deployment: "test-deploy")?.path
            == "/openai/deployments/test-deploy/chat/completions")
        #expect(ProviderRegistration.azureEndpoint("http://azure.example.invalid", format: .responses) == nil)
    }

    @Test
    func `appendV1 去尾部斜杠与重复 v1 并保留查询串`() {
        #expect(ProviderRegistration.appendingV1("https://x.com", enabled: true) == "https://x.com/v1")
        #expect(ProviderRegistration.appendingV1("https://x.com/", enabled: true) == "https://x.com/v1")
        #expect(ProviderRegistration.appendingV1("https://x.com/v1", enabled: true) == "https://x.com/v1")
        #expect(ProviderRegistration.appendingV1("https://x.com/v1/", enabled: true) == "https://x.com/v1")
        #expect(ProviderRegistration.appendingV1("https://x.com/v1", enabled: false) == "https://x.com/v1")
        #expect(
            ProviderRegistration.appendingV1("https://x.openai.azure.com/openai?api-version=2024-10-21", enabled: true)
                == "https://x.openai.azure.com/openai/v1?api-version=2024-10-21"
        )
        #expect(ProviderRegistration.appendingV1("not a url", enabled: true) == nil)
    }
}
