import ApelinProtocol
import Foundation
import KWWKAI

/// 仅为显式开启兼容的 Anthropic API 账号建立独立传输，不改写共享传输或会话原文。
enum AnthropicClaudeCodeCompatibility {
    // 这是网关识别的协议身份片段，不替换原有系统指令、工具或权限说明。
    static let systemPromptPrefix = "You are Claude Code, Anthropic's CLI for Claude."
    static let beta = "claude-code-20250219"
    private static let controlledHeaders: Set<String> = ["user-agent", "x-app", "anthropic-beta"]

    static func isEnabled(storeID: String, credentials: OAuthCredentials, model: Model) -> Bool {
        guard AccountIDs.base(of: storeID) == CredentialProviderID.anthropicAPIKey,
              credentials.extras[AgentSignInField.claudeCodeCompatibility.rawValue] == .string("true"),
              model.api == "anthropic-messages"
        else { return false }
        // Anthropic 协议也能承载其他模型，不能因账号开启兼容就给它们添加 Claude 身份。
        return model.id.range(of: #"(^|[:/])claude(?:[-._]|$)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func applying(to original: Model, storeID: String, credentials: OAuthCredentials) async throws -> Model {
        guard isEnabled(storeID: storeID, credentials: credentials, model: original) else { return original }
        guard let existing = await APIRegistry.shared.provider(scope: original.provider, api: original.api) as? AnthropicProvider else {
            throw ApelinError(.unavailable, "无法准备此账号的 Claude Code 兼容传输，请重试。")
        }
        var headers = existing.extraHeaders.filter { !controlledHeaders.contains($0.key.lowercased()) }
        var betas = [beta]
        // 保留模型与原传输已有的 beta，按 HTTP 头的大小写无关语义去重。
        for source in [original.headers ?? [:], existing.extraHeaders] {
            for key in source.keys.sorted() where key.lowercased() == "anthropic-beta" {
                for item in (source[key] ?? "").split(separator: ",") {
                    let value = item.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty, !betas.contains(value) { betas.append(value) }
                }
            }
        }
        headers["anthropic-beta"] = betas.joined(separator: ",")
        headers["user-agent"] = "claude-cli/\(ProviderVariants.claudeCodeVersion)"
        headers["x-app"] = "cli"
        let previousPrefix = existing.systemPromptPrefix ?? ""
        let prefix = previousPrefix.hasPrefix(systemPromptPrefix) ? previousPrefix
            : systemPromptPrefix + (previousPrefix.isEmpty ? "" : "\n\n" + previousPrefix)
        let transport = AnthropicProvider(
            api: existing.api,
            client: existing.client,
            defaultBaseURL: existing.defaultBaseURL,
            defaultAPIKey: credentials.access,
            apiVersion: existing.apiVersion,
            extraHeaders: headers,
            authHeaderBuilder: existing.authHeaderBuilder,
            systemPromptPrefix: prefix,
            maximumOutputTokens: existing.maximumOutputTokens,
            modelIDTransform: existing.modelIDTransform,
            compatTransform: existing.compatTransform,
        )
        var model = original
        // 账号与模型共同隔离；其他账号、非 Claude 模型及关闭后的解析都不会覆盖此传输。
        let scope = "\(original.provider)-claude-code-\(storeID)-\(original.id)"
        var compatibility = model.compat ?? ModelCompat()
        compatibility.behavesLikeProvider = original.behaviorProvider
        model.compat = compatibility
        model.headers = original.headers?.filter { !controlledHeaders.contains($0.key.lowercased()) }
        model.provider = scope
        await APIRegistry.shared.register(transport, scope: scope)
        return model
    }
}
