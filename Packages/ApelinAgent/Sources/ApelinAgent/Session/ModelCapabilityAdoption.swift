import ApelinProtocol
import Foundation
import KWWKAI

/// How a catalog entry becomes the model a conversation talks to.
///
/// 通用 OpenAI 兼容端点在未显式声明时默认接受文本和图片，并给每个模型
/// 相同的 131072 上下文与 32000 回复上限。目录能提供更准确的能力和限额；
/// 这是将目录数据写入会话模型的唯一入口。
extension ModelCatalogIndex.Entry {
    /// The model with this entry's figures written into it. Its own name, API,
    /// provider, address and headers are the endpoint's and stay: only what the
    /// entry knows better changes.
    public func adopting(into model: Model) -> Model {
        var adopted = model
        if contextWindow > 0 {
            adopted.contextWindow = contextWindow
        }
        if !["chatgpt-codex", "openai-codex-responses"].contains(model.api), maxTokens > 0 {
            adopted.maxTokens = maxTokens
        }
        var input: [InputModality] = [.text]
        if acceptsImages {
            input.append(.image)
        }
        adopted.input = input
        adopted.reasoning = reasoning
        if let thinkingLevelMap, !thinkingLevelMap.isEmpty {
            adopted.thinkingLevelMap = thinkingLevelMap
        } else if fromSnapshot, reasoning, !efforts.isEmpty {
            let levels = Set(efforts.map { $0.lowercased() })
            if !levels.contains("none"), !levels.contains("off") {
                var map: [String: String?] = ["off": nil]
                for level in levels { map[level] = level }
                if !levels.contains("minimal"), levels.contains("low") { map["minimal"] = "low" }
                adopted.thinkingLevelMap = map
            }
        }
        return adopted
    }

    /// What the entry says, for the settings page to show beside the app's own
    /// figures.
    public var capabilities: AgentModelCapabilities {
        AgentModelCapabilities(
            contextWindow: contextWindow > 0 ? contextWindow : nil,
            maxTokens: maxTokens > 0 ? maxTokens : nil,
            acceptsImages: acceptsImages,
            reasoning: reasoning,
            inputModalities: inputModalities.isEmpty ? nil : inputModalities,
            catalogName: id,
            catalogTitle: name,
            catalogProvider: provider,
            source: source,
        )
    }

    /// The levels Apelin offers for the model this entry describes: those the
    /// catalog lists, and `off` for a model that thinks before it answers. A
    /// model that does not reason is offered none.
    public var reasoningEfforts: [AgentReasoningEffort] {
        guard reasoning else { return [] }
        var levels: [AgentReasoningEffort] = []
        for effort in efforts {
            switch effort.lowercased() {
            case "none": if !levels.contains(.off) { levels.append(.off) }
            default:
                guard let level = AgentReasoningEffort(rawValue: effort.lowercased()),
                      !levels.contains(level)
                else { continue }
                levels.append(level)
            }
        }
        if !levels.isEmpty, !levels.contains(.off) {
            levels.insert(.off, at: 0)
        }
        return levels
    }
}

/// Reads a model against the catalogs, then what the app's settings say over
/// it.
public enum ModelResolver {
    /// The model a conversation talks to: the catalog entry its name finds,
    /// unless the settings refuse the catalog, and then every figure the
    /// settings give explicitly.
    public static func resolving(
        _ model: Model,
        catalogKey: String? = nil,
        parameters: AgentModelParameters? = nil,
        index: ModelCatalogIndex = ModelCatalogIndex(),
    ) -> Model {
        var resolved = model
        if parameters?.followsCatalog ?? true,
           let entry = index.entry(for: model.id, catalogKey: catalogKey) {
            resolved = entry.adopting(into: model)
            // An entry found only by the model's exact id still describes the
            // same model — an id is the strongest evidence there is, not the
            // weakest, so its images come with the rest. What does not adopt
            // is a weaker match: a name-only hit (`cn:deepseek-v4.1-flash` →
            // `deepseek-flash`) under a keyed provider, where the endpoint is
            // the provider itself and may file its own spelling differently.
            if catalogKey != nil, entry.id.lowercased() == model.id.lowercased(), entry.fromSnapshot {
                resolved.input = model.input
            }
        }
        if let parameters { resolved = ProviderResolver.applying(parameters, to: resolved) }
        return resolved
    }

    /// The entry a model was read as, for the settings page to name.
    public static func entry(
        for id: String,
        catalogKey: String? = nil,
        index: ModelCatalogIndex = ModelCatalogIndex(),
    ) -> ModelCatalogIndex.Entry? {
        index.entry(for: id, catalogKey: catalogKey)
    }
}
