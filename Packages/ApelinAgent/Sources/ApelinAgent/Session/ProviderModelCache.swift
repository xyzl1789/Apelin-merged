import Foundation
import KWWKAI
import ApelinCore
import ApelinProtocol

public struct ProviderCachedModel: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var contextWindow: Int
    public var maxTokens: Int
    public var acceptsImages: Bool
    public var reasoning: Bool
    public var efforts: [String]
    public var thinkingLevelMap: [String: String?]?
    public var serviceTiers: [String]?
    public var wireAPI: String?

    public init(
        id: String,
        name: String,
        contextWindow: Int,
        maxTokens: Int,
        acceptsImages: Bool,
        reasoning: Bool,
        efforts: [String],
        thinkingLevelMap: [String: String?]? = nil,
        serviceTiers: [String]? = nil,
        wireAPI: String? = nil,
    ) {
        self.id = id
        self.name = name
        self.contextWindow = contextWindow
        self.maxTokens = maxTokens
        self.acceptsImages = acceptsImages
        self.reasoning = reasoning
        self.efforts = efforts
        self.thinkingLevelMap = thinkingLevelMap
        self.serviceTiers = serviceTiers
        self.wireAPI = wireAPI
    }

    public init(from model: Model, includeWireAPI: Bool = true) {
        let levels = model.reasoning ? supportedThinkingLevels(model).map(\.rawValue) : []
        let tiers = model.compat?.serviceTiers?.map(\.rawValue)
        self.init(
            id: model.id,
            name: model.name.isEmpty ? model.id : model.name,
            contextWindow: model.contextWindow,
            maxTokens: model.maxTokens,
            acceptsImages: model.input.contains(.image),
            reasoning: model.reasoning,
            efforts: levels,
            thinkingLevelMap: model.thinkingLevelMap,
            serviceTiers: tiers,
            wireAPI: includeWireAPI && !model.api.isEmpty ? model.api : nil,
        )
    }

    public func applying(to original: Model, allowWireAPIOverride: Bool = false) -> Model {
        var model = original
        if !name.isEmpty {
            model.name = name
        }
        if contextWindow > 0 {
            model.contextWindow = contextWindow
        }
        if original.api != "chatgpt-codex", original.api != "openai-codex-responses", maxTokens > 0 {
            model.maxTokens = maxTokens
        }
        model.input = acceptsImages ? [.text, .image] : [.text]
        model.reasoning = reasoning
        if let thinkingLevelMap, !thinkingLevelMap.isEmpty {
            model.thinkingLevelMap = thinkingLevelMap
        }
        if allowWireAPIOverride, let wireAPI, ["openai-completions", "openai-responses", "anthropic-messages"].contains(wireAPI) {
            model.api = wireAPI
        }
        if let tiers = serviceTiers?.compactMap(ServiceTier.init(rawValue:)) {
            var compat = model.compat ?? ModelCompat()
            compat.serviceTiers = tiers
            model.compat = compat
        }
        return model
    }

    public func capabilities(catalogProvider: String? = nil) -> AgentModelCapabilities {
        AgentModelCapabilities(
            contextWindow: contextWindow > 0 ? contextWindow : nil,
            maxTokens: maxTokens > 0 ? maxTokens : nil,
            acceptsImages: acceptsImages,
            reasoning: reasoning,
            catalogName: id,
            catalogTitle: name,
            catalogProvider: catalogProvider,
            source: "live",
            wireAPI: wireAPI,
        )
    }

    public var reasoningEfforts: [AgentReasoningEffort] {
        guard reasoning else { return [] }
        var levels: [AgentReasoningEffort] = []
        for effort in efforts {
            switch effort.lowercased() {
            case "none":
                if !levels.contains(.off) { levels.append(.off) }
            default:
                guard let level = AgentReasoningEffort(rawValue: effort.lowercased()),
                      !levels.contains(level)
                else { continue }
                levels.append(level)
            }
        }
        if !levels.isEmpty, !levels.contains(.off), thinkingLevelMap?.keys.contains("off") != true {
            levels.insert(.off, at: 0)
        }
        return levels
    }

    public var resolvedServiceTiers: [AgentServiceTier] {
        (serviceTiers ?? []).compactMap(AgentServiceTier.init(rawValue:))
    }
}

public final class ProviderModelCache: @unchecked Sendable {
    public static let shared = ProviderModelCache()

    private struct StoredCatalog: Codable {
        var fetchedAt: Date
        var models: [ProviderCachedModel]
    }

    private let lock = NSLock()

    public init() {}

    // 每次读当前文件，其他进程刷新或登出后不再命中旧的内存副本。
    public func models(for storeID: String, dataRoot: ApelinDataRoot? = nil) -> [ProviderCachedModel]? {
        let url = (dataRoot ?? .modelRoot).providerModelsFile(for: storeID)
        return lock.withLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            do {
                let data = try Data(contentsOf: url)
                return try JSONCoding.decode(StoredCatalog.self, from: data).models
            } catch is DecodingError {
                UnreadableFile.setAside(url)
                return nil
            } catch { return nil }
        }
    }

    public func model(for storeID: String, id: String, dataRoot: ApelinDataRoot? = nil) -> ProviderCachedModel? {
        models(for: storeID, dataRoot: dataRoot)?.first { $0.id == id }
    }

    @discardableResult
    public func store(_ models: [ProviderCachedModel], for storeID: String, dataRoot: ApelinDataRoot? = nil) -> Bool {
        guard !models.isEmpty, !storeID.isEmpty else { return false }
        let url = (dataRoot ?? .modelRoot).providerModelsFile(for: storeID)
        return lock.withLock {
            do {
                let data = try JSONCoding.encode(StoredCatalog(fetchedAt: Date(), models: models))
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                return true
            } catch { return false }
        }
    }

    public func remove(storeID: String, dataRoot: ApelinDataRoot? = nil) {
        let url = (dataRoot ?? .modelRoot).providerModelsFile(for: storeID)
        lock.withLock { try? FileManager.default.removeItem(at: url) }
    }
}
