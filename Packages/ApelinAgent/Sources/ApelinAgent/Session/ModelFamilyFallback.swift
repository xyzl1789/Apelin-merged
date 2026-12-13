import Foundation
import KWWKAI
import ApelinProtocol

public enum ModelFamilyFallback {
    public struct InheritedEntry: Sendable, Equatable {
        public var siblingID: String
        public var siblingProvider: String
        public var wireAPI: String?
        public var contextWindow: Int
        public var maxTokens: Int
        public var acceptsImages: Bool
        public var reasoning: Bool
        public var efforts: [String]
        public var thinkingLevelMap: [String: String?]?
        public var serviceTiers: [String]?
        public var compat: ModelCompat?

        public func applying(to original: Model, allowWireAPIOverride: Bool = false) -> Model {
            var model = original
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
            if let inheritedCompat = compat {
                var merged = inheritedCompat
                merged.serviceTiers = serviceTiers?.compactMap(ServiceTier.init(rawValue:))
                    ?? inheritedCompat.serviceTiers ?? model.compat?.serviceTiers
                if merged.supportsDeveloperRole == nil {
                    merged.supportsDeveloperRole = model.compat?.supportsDeveloperRole
                }
                model.compat = merged
            } else if let tiers = serviceTiers?.compactMap(ServiceTier.init(rawValue:)) {
                var merged = model.compat ?? ModelCompat()
                merged.serviceTiers = tiers
                model.compat = merged
            }
            return model
        }

        public var capabilities: AgentModelCapabilities {
            AgentModelCapabilities(
                contextWindow: contextWindow > 0 ? contextWindow : nil,
                maxTokens: maxTokens > 0 ? maxTokens : nil,
                acceptsImages: acceptsImages,
                reasoning: reasoning,
                catalogName: siblingID,
                catalogProvider: siblingProvider,
                source: "family",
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

    private struct Candidate {
        let entry: InheritedEntry
        let tokens: [String]
        let skeleton: String
        let prefix: String
        let version: [Int]
        let priority: Int
    }

    public static func resolve(
        for modelID: String,
        storeID: String?,
        catalogKey: String?,
        dataRoot: ApelinDataRoot? = nil,
    ) -> InheritedEntry? {
        let query = parsed(id: modelID)
        guard !query.tokens.isEmpty, !query.prefix.isEmpty, !query.prefix.allSatisfy(\.isNumber) else { return nil }

        var candidates: [Candidate] = []
        var seen: Set<String> = []

        if let storeID, let liveModels = ProviderModelCache.shared.models(for: storeID, dataRoot: dataRoot) {
            let providerLabel = catalogKey ?? storeID
            for live in liveModels where live.id.caseInsensitiveCompare(modelID) != .orderedSame {
                guard seen.insert(live.id.lowercased()).inserted else { continue }
                let meta = parsed(id: live.id)
                let bundledMatch = catalogKey.flatMap { ModelsCatalog.model(provider: $0, id: live.id) }
                let inherited = InheritedEntry(
                    siblingID: live.id,
                    siblingProvider: providerLabel,
                    wireAPI: live.wireAPI ?? bundledMatch?.api,
                    contextWindow: live.contextWindow,
                    maxTokens: live.maxTokens,
                    acceptsImages: live.acceptsImages,
                    reasoning: live.reasoning,
                    efforts: live.efforts,
                    thinkingLevelMap: live.thinkingLevelMap ?? bundledMatch?.thinkingLevelMap,
                    serviceTiers: live.serviceTiers ?? bundledMatch?.compat?.serviceTiers?.map(\.rawValue),
                    compat: bundledMatch?.compat,
                )
                candidates.append(Candidate(
                    entry: inherited,
                    tokens: meta.tokens,
                    skeleton: meta.skeleton,
                    prefix: meta.prefix,
                    version: meta.version,
                    priority: 2,
                ))
            }
        }

        if let catalogKey, !catalogKey.isEmpty {
            for model in ModelsCatalog.models(for: catalogKey) where model.id.caseInsensitiveCompare(modelID) != .orderedSame {
                guard seen.insert(model.id.lowercased()).inserted else { continue }
                let meta = parsed(id: model.id)
                let inherited = InheritedEntry(
                    siblingID: model.id,
                    siblingProvider: catalogKey,
                    wireAPI: model.api,
                    contextWindow: model.contextWindow,
                    maxTokens: model.maxTokens,
                    acceptsImages: model.input.contains(.image),
                    reasoning: model.reasoning,
                    efforts: model.reasoning ? supportedThinkingLevels(model).map(\.rawValue) : [],
                    thinkingLevelMap: model.thinkingLevelMap,
                    serviceTiers: model.compat?.serviceTiers?.map(\.rawValue),
                    compat: model.compat,
                )
                candidates.append(Candidate(
                    entry: inherited,
                    tokens: meta.tokens,
                    skeleton: meta.skeleton,
                    prefix: meta.prefix,
                    version: meta.version,
                    priority: 1,
                ))
            }
        }

        guard !candidates.isEmpty else { return nil }

        let skeletonMatches = candidates.filter { !$0.skeleton.isEmpty && $0.skeleton == query.skeleton }
        if let best = bestMatch(in: skeletonMatches) {
            return best.entry
        }

        guard query.prefix.count >= 2 else { return nil }
        let queryWords = Set(query.tokens.filter { !isVersionToken($0) })
        let prefixMatches = candidates.filter { candidate in
            guard candidate.prefix == query.prefix else { return false }
            let words = Set(candidate.tokens.filter { !isVersionToken($0) })
            return words.isSubset(of: queryWords) || queryWords.isSubset(of: words)
        }
        let scored = prefixMatches.max { left, right in
            let leftOverlap = queryWords.intersection(left.tokens.filter { !isVersionToken($0) }).count
            let rightOverlap = queryWords.intersection(right.tokens.filter { !isVersionToken($0) }).count
            if leftOverlap != rightOverlap {
                return leftOverlap < rightOverlap
            }
            let versionOrder = compareVersions(left.version, right.version)
            if versionOrder != .orderedSame {
                return versionOrder == .orderedAscending
            }
            if left.priority != right.priority {
                return left.priority < right.priority
            }
            return left.entry.siblingID < right.entry.siblingID
        }
        return scored?.entry
    }

    private static func bestMatch(in candidates: [Candidate]) -> Candidate? {
        candidates.max { left, right in
            let versionOrder = compareVersions(left.version, right.version)
            if versionOrder != .orderedSame {
                return versionOrder == .orderedAscending
            }
            if left.priority != right.priority {
                return left.priority < right.priority
            }
            return left.entry.siblingID < right.entry.siblingID
        }
    }

    private static func parsed(id: String) -> (tokens: [String], skeleton: String, prefix: String, version: [Int]) {
        let lower = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawTokens = lower.split(whereSeparator: { ["-", "_", ".", "/", ":"].contains($0) }).map(String.init)
        guard !rawTokens.isEmpty else { return ([], "", "", []) }

        let effectiveTokens: [String]
        if let slash = lower.lastIndex(of: "/"), slash < lower.endIndex {
            let tail = String(lower[lower.index(after: slash)...])
            let tailTokens = tail.split(whereSeparator: { ["-", "_", ".", ":"].contains($0) }).map(String.init)
            effectiveTokens = tailTokens.isEmpty ? rawTokens : tailTokens
        } else {
            effectiveTokens = rawTokens
        }

        var skeletonParts: [String] = []
        var version: [Int] = []
        for token in effectiveTokens {
            if let numbers = parseVersionToken(token) {
                if skeletonParts.last != "*" {
                    skeletonParts.append("*")
                }
                if numbers.count == 1, numbers[0] >= 20_200_101 {
                    version.append(contentsOf: [0, 0, numbers[0]])
                } else {
                    version.append(contentsOf: numbers)
                }
            } else if let split = splitAlphanumericFamily(token) {
                skeletonParts.append(split.prefix)
                skeletonParts.append("*")
                version.append(split.number)
            } else {
                skeletonParts.append(token)
            }
        }
        let skeleton = skeletonParts.joined(separator: "-")
        let prefix = familyPrefix(from: effectiveTokens)
        return (effectiveTokens, skeleton, prefix, version)
    }

    private static func familyPrefix(from tokens: [String]) -> String {
        guard let first = tokens.first else { return "" }
        if let split = splitAlphanumericFamily(first) {
            return split.prefix == "o" ? "o" : split.prefix
        }
        return first
    }

    private static func isVersionToken(_ token: String) -> Bool {
        parseVersionToken(token) != nil
    }

    private static func parseVersionToken(_ token: String) -> [Int]? {
        if let direct = Int(token) {
            return [direct]
        }
        if token.hasPrefix("v"), token.count > 1, let direct = Int(token.dropFirst()) {
            return [direct]
        }
        let pParts = token.split(separator: "p")
        if pParts.count == 2, let major = Int(pParts[0]), let minor = Int(pParts[1]) {
            return [major, minor]
        }
        return nil
    }

    private static func splitAlphanumericFamily(_ token: String) -> (prefix: String, number: Int)? {
        guard let firstDigit = token.firstIndex(where: \.isNumber), firstDigit > token.startIndex else {
            return nil
        }
        let prefix = String(token[..<firstDigit])
        let rest = String(token[firstDigit...])
        guard let number = Int(rest) else { return nil }
        return (prefix, number)
    }

    private static func compareVersions(_ lhs: [Int], _ rhs: [Int]) -> ComparisonResult {
        let count = max(lhs.count, rhs.count)
        for index in 0 ..< count {
            let l = index < lhs.count ? lhs[index] : 0
            let r = index < rhs.count ? rhs[index] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }
}
