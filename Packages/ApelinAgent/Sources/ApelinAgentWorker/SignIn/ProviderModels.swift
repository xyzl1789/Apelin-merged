import ApelinAgent
import ApelinProtocol
import Dispatch
import Foundation
import KWWKAI
import os

/// The endpoint's model family is distinct from its wire format. DeepSeek's
/// Anthropic endpoint accepts Claude aliases but still runs DeepSeek models.
enum ProviderModels {
    /// The extra a sign-in records its method in, where the provider offers more than one.
    static let signInMethodExtra = "apelinSignInMethod"

    static func usesAPIKey(_ provider: AgentProvider, credentials: OAuthCredentials) -> Bool {
        if case let .string(method)? = credentials.extras[signInMethodExtra] {
            return method == AgentSignInMethod.apiKey.rawValue
        }
        return provider.signInMethod == .apiKey
    }

    static func isDeepSeek(_ credentials: OAuthCredentials) -> Bool {
        DeepSeekProvider.isOfficial(credentials)
    }

    /// The kwwk model catalog the account's models come from.
    private static func catalogKey(_ provider: AgentProvider, credentials: OAuthCredentials) -> String? {
        provider == .deepSeek || isDeepSeek(credentials)
            ? "deepseek"
            : providerDescriptor(forStoreId: provider.kind.storeID)?.catalogKey
    }

    static func list(_ provider: AgentProvider, credentials: OAuthCredentials, storeID: String? = nil) -> [String] {
        let catalog = catalogKey(provider, credentials: credentials)
        let cached = storeID.flatMap { ProviderModelCache.shared.models(for: $0) }
        var models = cached?.map(\.id) ?? catalog.map { ModelsCatalog.models(for: $0).map(\.id) } ?? []
        if case let .string(model)? = credentials.extras[AgentSignInField.defaultModel.rawValue], !model.isEmpty {
            models.removeAll { $0 == model }
            models.insert(model, at: 0)
        }
        return models
    }

    /// 同一批次汇总账号的模型能力、推理档位和服务档位。
    struct CatalogFacts: Sendable {
        var reasoningEfforts: [String: [AgentReasoningEffort]]
        var capabilities: [String: AgentModelCapabilities]
        var serviceTiers: [String: [AgentServiceTier]]
    }

    /// A model the live WorkBuddy config named keeps its own levels; one it did
    /// not is what the catalogs say — see `fetch`, which fills the cache.
    static func catalogFacts(
        _ provider: AgentProvider,
        credentials: OAuthCredentials,
        models: [String],
        storeID: String? = nil,
    ) -> CatalogFacts {
        let started = DispatchTime.now().uptimeNanoseconds
        let catalog = catalogKey(provider, credentials: credentials)
        var efforts: [String: [AgentReasoningEffort]] = [:]
        if let catalog {
            for model in ModelsCatalog.models(for: catalog) where model.reasoning {
                efforts[model.id] = supportedThinkingLevels(model).compactMap { AgentReasoningEffort(rawValue: $0.rawValue) }
            }
        }
        // Nothing to read for an account with no model, and an empty batch
        // would check models.dev's file for nothing.
        let found: [String: ModelCatalogIndex.Entry] = models.isEmpty
            ? [:]
            : ModelCatalogIndex().entries(for: models, catalogKey: catalog)
        for id in models where efforts[id] == nil {
            guard let levels = found[id]?.reasoningEfforts, !levels.isEmpty else { continue }
            efforts[id] = levels
        }
        var capabilities: [String: AgentModelCapabilities] = [:]
        for id in models {
            guard let entry = found[id] else { continue }
            capabilities[id] = entry.capabilities
        }
        // 在线配置同时供选择器与会话使用，空档位也是明确的“不支持”。
        var tiers = serviceTiers(provider, credentials: credentials)
        let liveModels = storeID.flatMap { ProviderModelCache.shared.models(for: $0) } ?? []
        let requested = Set(models)
        for live in liveModels where requested.contains(live.id) {
            capabilities[live.id] = live.capabilities(catalogProvider: catalog)
            if !live.reasoning || !live.reasoningEfforts.isEmpty { efforts[live.id] = live.reasoningEfforts }
            if live.serviceTiers != nil { tiers[live.id] = live.resolvedServiceTiers }
        }
        for id in requested where capabilities[id] == nil {
            guard let family = ModelFamilyFallback.resolve(for: id, storeID: storeID, catalogKey: catalog) else { continue }
            capabilities[id] = family.capabilities
            if !family.reasoningEfforts.isEmpty { efforts[id] = family.reasoningEfforts }
            if family.serviceTiers != nil { tiers[id] = family.resolvedServiceTiers }
        }
        if let site = WorkBuddySite.site(id: provider.storeID),
           let live = WorkBuddyModelCache.shared.lastKnownModels(site: site, credentials: credentials, storeID: storeID) {
            for model in live where requested.contains(model.id) {
                efforts[model.id] = model.reasoning
                    ? supportedThinkingLevels(model).compactMap { AgentReasoningEffort(rawValue: $0.rawValue) } : []
                var facts = capabilities[model.id] ?? AgentModelCapabilities()
                facts.reasoning = model.reasoning
                facts.acceptsImages = model.input.contains(.image)
                if model.contextWindow > 0 { facts.contextWindow = model.contextWindow }
                facts.maxTokens = OutputTokenPolicy.automaticLimit(for: model)
                capabilities[model.id] = facts
            }
        }
        let levels = efforts
        // Says in the device log how the catalogs read this account's models: a
        // model with no entry and a page that has not reloaded look the same on
        // screen, and this tells the two apart. The timing is the whole read:
        // the bundled rows and the batched lookup, never a credential.
        Logger(subsystem: "wiki.qaq.apelin", category: "ModelCatalog")
            .notice("named \(capabilities.count, privacy: .public) of \(models.count, privacy: .public) \(provider.storeID, privacy: .public) models, key \(catalog ?? "-", privacy: .public), \(Int((DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000), privacy: .public) ms")
        return CatalogFacts(reasoningEfforts: levels, capabilities: capabilities, serviceTiers: tiers)
    }

    /// The reasoning levels each model takes, keyed by its id.
    static func reasoningEfforts(
        _ provider: AgentProvider,
        credentials: OAuthCredentials,
        models: [String] = [],
    ) -> [String: [AgentReasoningEffort]] {
        catalogFacts(provider, credentials: credentials, models: models).reasoningEfforts
    }

    /// What the catalogs say about each of the account's models, for the
    /// settings page to name and to fill its overrides from.
    static func capabilities(
        _ provider: AgentProvider,
        credentials: OAuthCredentials,
        models: [String],
    ) -> [String: AgentModelCapabilities] {
        catalogFacts(provider, credentials: credentials, models: models).capabilities
    }

    /// The tiers Apelin offers that the catalog lists for each of the
    /// provider's models (only ChatGPT Codex's, today); a model with none is
    /// left out.
    static func serviceTiers(
        _ provider: AgentProvider,
        credentials: OAuthCredentials,
    ) -> [String: [AgentServiceTier]] {
        guard let catalog = catalogKey(provider, credentials: credentials) else { return [:] }
        return Dictionary(uniqueKeysWithValues: ModelsCatalog.models(for: catalog).compactMap { model in
            let tiers = (model.compat?.serviceTiers ?? []).compactMap { AgentServiceTier(rawValue: $0.rawValue) }
            return tiers.isEmpty ? nil : (model.id, tiers)
        })
    }

    /// 未显式设置时的默认限制沿用会话解析；凭据和刷新器绑定实际账号。
    /// 在线能力可命中共享缓存，无法解析的模型不填入返回值。
    static func automaticLimits(
        _ provider: AgentProvider,
        credentials: OAuthCredentials,
        models: [String],
        storeID: String? = nil,
    ) async -> [String: AgentModelLimits] {
        let result = await keyListing(provider, credentials: credentials, listed: models, models: models, storeID: storeID)
        return result.limits ?? [:]
    }

    /// 订阅账号只读列表及缓存，不能为了显示自动值而再次解析登录或刷新令牌。
    static func signInListing(
        _ provider: AgentProvider, credentials: OAuthCredentials, listed: [String], models: [String], storeID: String,
    ) -> AgentModelListResponse {
        let facts = catalogFacts(provider, credentials: credentials, models: models, storeID: storeID)
        let requested = Set(models)
        var limits = facts.capabilities.mapValues { AgentModelLimits(contextWindow: $0.contextWindow, maxOutputTokens: $0.maxTokens) }
        var images = facts.capabilities.compactMapValues(\.acceptsImages)
        if let catalog = catalogKey(provider, credentials: credentials) {
            for row in ModelsCatalog.models(for: catalog) where requested.contains(row.id) {
                // 在线模型的明确能力优先，内置记录补齐未列出的自动值。
                if facts.capabilities[row.id]?.source != "live" {
                    limits[row.id] = AgentModelLimits.automatic(of: row)
                    images[row.id] = row.input.contains(.image)
                }
            }
        }
        for row in ProviderModelCache.shared.models(for: storeID) ?? [] where requested.contains(row.id) {
            limits[row.id] = AgentModelLimits(contextWindow: row.contextWindow > 0 ? row.contextWindow : nil,
                                             maxOutputTokens: row.maxTokens > 0 ? row.maxTokens : nil)
            images[row.id] = row.acceptsImages
        }
        if let site = WorkBuddySite.site(id: provider.storeID),
           let live = WorkBuddyModelCache.shared.lastKnownModels(site: site, credentials: credentials, storeID: storeID) {
            for row in live where requested.contains(row.id) {
                limits[row.id] = AgentModelLimits.automatic(of: row)
                images[row.id] = row.input.contains(.image)
            }
        }
        return AgentModelListResponse(models: listed, limits: limits, imageInputs: images,
                                      reasoningEfforts: facts.reasoningEfforts.filter { requested.contains($0.key) })
    }

    static func keyListing(
        _ provider: AgentProvider, credentials: OAuthCredentials, listed: [String], models: [String], storeID: String?,
    ) async -> AgentModelListResponse {
        let accountID = AccountIDs.resolved(storeID, for: provider)
        guard AccountIDs.belongs(accountID, to: provider) else { return AgentModelListResponse(models: listed) }
        let refreshers = AccountDesk.scoped(KimiIdentity.refreshers(for: provider.storeID), accountID: accountID, provider: provider)
        let manager = OAuthManager(source: DeliveredCredentialSource([accountID: credentials]), providers: refreshers)
        var limits: [String: AgentModelLimits] = [:]
        var images: [String: Bool] = [:]
        var levels: [String: [AgentReasoningEffort]] = [:]
        for model in models where limits[model] == nil && !model.isEmpty && model.count <= 256 {
            guard let resolved = try? await ProviderRegistration.resolve(
                storeID: accountID,
                manager: manager,
                modelOverride: model,
            ) else { continue }
            limits[model] = AgentModelLimits.automatic(of: resolved.model)
            images[model] = resolved.model.input.contains(.image)
            levels[model] = resolved.model.reasoning
                ? supportedThinkingLevels(resolved.model).compactMap { AgentReasoningEffort(rawValue: $0.rawValue) } : []
        }
        return AgentModelListResponse(models: listed, limits: limits, imageInputs: images, reasoningEfforts: levels)
    }

    static func fetchOAuthModels(
        _ provider: AgentProvider, storeID: String, credentials: OAuthCredentials,
    ) async throws -> [ProviderCachedModel]? {
        let models: [Model]
        switch provider.kind {
        case .openAICodex:
            return try await ProviderLiveDiscovery.fetchCodexModels(credentials: credentials)
        case .githubCopilot:
            return try await ProviderLiveDiscovery.fetchCopilotModels(credentials: credentials)
        case .anthropicOAuth:
            return try await ProviderLiveDiscovery.fetchAnthropicOAuthModels(credentials: credentials)
        case .xai:
            return try await ProviderLiveDiscovery.fetchXAIModels(credentials: credentials)
        case .googleAIUltra:
            return nil
        case .kimiCoding, .kimiCodingGlobal:
            guard let site = KimiSite.site(id: provider.storeID) else { return nil }
            return await ProviderLiveDiscovery.fetchKimiModels(site: site, credentials: credentials)
        case .zai, .zaiCodingCN:
            return await ProviderLiveDiscovery.fetchZAIModels(storeID: provider.storeID, credentials: credentials)
        case .cursor:
            models = try await CursorModelCatalog.fetchUsableModels(apiKey: credentials.access)
        case .devin:
            models = try await DevinModels.fetch(apiKey: credentials.access)
        case .kiro:
            models = try await KiroModels.fetch(credentials: credentials)
        case .qoder, .qoderCN:
            models = try await QoderModels.fetch(site: QoderSite.of(provider.storeID), credentials: credentials)
        case .trae, .traeIntl:
            guard let site = TraeSite.site(id: provider.storeID) else { return nil }
            models = try await TraeModels.fetch(site: site, credentials: credentials)
        case .raccoon:
            models = try await RaccoonModels.fetch(credentials: credentials)
        case .workBuddy, .workBuddyAI:
            guard let site = WorkBuddySite.site(id: provider.storeID),
                  let live = await WorkBuddyModelCache.shared.load(site: site, credentials: credentials, storeID: storeID, force: true)
            else { return nil }
            models = live
        default:
            return nil
        }
        return models.map { ProviderCachedModel(from: $0, includeWireAPI: false) }
    }

    static func fetch(_ provider: AgentProvider, credentials: OAuthCredentials, storeID: String? = nil) async throws -> [String] {
        guard usesAPIKey(provider, credentials: credentials),
              let request = modelRequest(provider, credentials: credentials)
        else { return list(provider, credentials: credentials, storeID: storeID) }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                  data.count <= 4 * 1024 * 1024,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = (root["data"] ?? root["models"]) as? [[String: Any]]
            else { throw ApelinError(.unavailable, "供应商没有返回模型列表。") }
            let ids = models.compactMap { ($0["id"] ?? $0["name"]) as? String }
                .map { $0.hasPrefix("models/") ? String($0.dropFirst(7)) : $0 }
                .filter { !$0.isEmpty && $0.count <= 256 }
            return Array(Set(ids)).sorted()
        } catch is CancellationError { throw CancellationError() }
        catch { throw ApelinError(.unavailable, "无法获取模型。你可以重试或手动添加模型 ID。") }
    }

    static func modelRequest(_ provider: AgentProvider, credentials: OAuthCredentials) -> URLRequest? {
        // OpenCode lists a plan's models at `<root>/v1/models`. Its key goes
        // to opencode.ai alone, as kwwk's routes send it, whatever address an
        // imported credential names.
        if let plan = OpenCodePlan.plan(id: provider.storeID) {
            guard let url = URL(string: plan.rootURL + "/v1/models") else { return nil }
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("Bearer \(credentials.access)", forHTTPHeaderField: "Authorization")
            return request
        }
        let configured: String? = if case let .string(value)? = credentials.extras[AgentSignInField.baseURL.rawValue] {
            value
        } else {
            nil
        }
        let defaultURL = provider.keyFields.first { $0.field == .baseURL }?.defaultValue
            ?? (provider == .openRouter ? "https://openrouter.ai/api/v1" : nil)
        guard let base = configured ?? defaultURL, var url = URLComponents(string: base) else { return nil }
        let azure = provider.kind == .openAICompatible
            && ProviderRegistration.extra(AgentSignInField.azure.rawValue, in: credentials) == "true"
        if azure {
            guard let endpoint = ProviderRegistration.azureEndpoint(base, format: nil),
                  let components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
            else { return nil }
            url = components
        }
        // 自建/中转端点遵守 appendV1Suffix（默认开）：用户只填域名时也拼 /v1，
        // 关掉则按填写的地址原样访问。与会话请求共用同一套规范逻辑。
        if provider.kind == .openAICompatible, !azure,
           let normalized = ProviderRegistration.appendingV1(
               base,
               enabled: ProviderRegistration.extra(AgentSignInField.appendV1.rawValue, in: credentials) != "false",
           ),
           let components = URLComponents(string: normalized)
        {
            url = components
        }
        if azure {
            // Azure 的路径与查询串已由共用端点函数处理。
        } else if url.host?.lowercased() == "api.deepseek.com" {
            url.path = "/models"
        } else if provider == .anthropic {
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            url.path = "/" + path + (path.hasSuffix("v1") ? "/models" : "/v1/models")
            url.path = url.path.replacingOccurrences(of: "//", with: "/")
        } else if [.openAI, .openAICompatible, .openRouter, .deepSeek].contains(provider.kind) {
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if provider.kind == .openAICompatible {
                // appendV1 已把 /v1 规范进路径（或按用户关闭时的原样路径），
                // 这里只追加 /models，不能再补一次 /v1。
                url.path = path.isEmpty ? "/models" : "/" + path + "/models"
            } else {
                url.path = "/" + (path.isEmpty ? "v1" : path) + "/models"
            }
        } else if provider == .google {
            url.path = "/v1beta/models"
        } else {
            return nil
        }
        guard let endpoint = url.url else { return nil }
        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        // 模型发现不走 kwwk 的传输层，得单独带上客户端标识，否则中转站会在
        // /v1/models 这一步就以“仅支持编程客户端”拒绝。自定义 UA 优先。
        if provider.kind == .openAICompatible {
            let trimmed = ProviderRegistration.extra(AgentSignInField.customUserAgent.rawValue, in: credentials)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let ua = trimmed.isEmpty ? CompatibleEndpointUserAgent.default : trimmed
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
            if trimmed.isEmpty {
                request.setValue(CompatibleEndpointUserAgent.default, forHTTPHeaderField: "Originator")
            }
        }
        if azure {
            request.setValue(credentials.access, forHTTPHeaderField: "api-key")
        } else if provider == .anthropic, !isDeepSeek(credentials) {
            request.setValue(credentials.access, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else if provider == .google {
            request.setValue(credentials.access, forHTTPHeaderField: "x-goog-api-key")
        } else {
            request.setValue("Bearer \(credentials.access)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}
