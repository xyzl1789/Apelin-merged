import LurosProtocol
import Foundation

extension Notification.Name {
    static let enabledModelsChanged = Notification.Name("com.xyzl.idetest.enabledModelsChanged")
}

/// A device preference, separate from the provider's credentials and catalog.
enum EnabledModels {
    private static func key(_ provider: AgentProvider) -> String {
        "enabledModels.\(provider.rawValue)"
    }

    static func ids(for provider: AgentProvider) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key(provider)) ?? [])
    }

    static func save(_ models: Set<String>, custom: Set<String>, hidden: Set<String>, for provider: AgentProvider) {
        UserDefaults.standard.set(models.sorted(), forKey: key(provider))
        UserDefaults.standard.set(custom.sorted(), forKey: "customModels.\(provider.rawValue)")
        UserDefaults.standard.set(hidden.sorted(), forKey: "hiddenModels.\(provider.rawValue)")
        NotificationCenter.default.post(name: .enabledModelsChanged, object: nil)
    }

    static func remove(for provider: AgentProvider) {
        UserDefaults.standard.removeObject(forKey: key(provider))
        UserDefaults.standard.removeObject(forKey: "customModels.\(provider.rawValue)")
        UserDefaults.standard.removeObject(forKey: "hiddenModels.\(provider.rawValue)")
        ModelLimitsStore.remove(for: provider)
        NotificationCenter.default.post(name: .enabledModelsChanged, object: nil)
    }

    static func customIDs(for provider: AgentProvider) -> [String] {
        UserDefaults.standard.stringArray(forKey: "customModels.\(provider.rawValue)") ?? []
    }

    static func hiddenIDs(for provider: AgentProvider) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: "hiddenModels.\(provider.rawValue)") ?? [])
    }

    /// Every provider this device keeps enabled models for: the ones there
    /// are to sign in to, and each further OpenAI-compatible endpoint.
    ///
    /// `AgentProvider.allCases` names only the providers a sign-in form
    /// offers: a further endpoint (`openAICompatible.<number>`) exists once
    /// the reader adds it, so it is read from the keys this device keeps for
    /// it. Leaving it out here left the account listing no model to read a
    /// catalog for, and a model only the catalogs know (`gpt-6.2-astra` on a
    /// relay) came back with no reasoning levels at all, so its effort pill
    /// never appeared.
    static var providers: [AgentProvider] {
        var providers = AgentProvider.allCases
        let prefix = "enabledModels."
        var endpoints: [AgentProvider] = []
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            let raw = String(key.dropFirst(prefix.count))
            guard let provider = AgentProvider(rawValue: raw),
                  !providers.contains(provider),
                  !endpoints.contains(provider)
            else { continue }
            endpoints.append(provider)
        }
        providers.append(contentsOf: endpoints.sorted { $0.rawValue < $1.rawValue })
        return providers
    }

    /// The model ids this device keeps for each provider, keyed by the
    /// provider's own id: handed to the account listing so the catalogs are
    /// read over the models the app shows — a custom endpoint's own — and not
    /// only the ones the agent can list for itself.
    static func knownModelIDs() -> [String: [String]] {
        var known: [String: [String]] = [:]
        for provider in providers {
            let models = ids(for: provider)
                .union(customIDs(for: provider))
                .subtracting(hiddenIDs(for: provider))
            if !models.isEmpty {
                known[provider.rawValue] = models.sorted()
            }
        }
        return known
    }

    /// Only the choices the composer can show, not disabled custom IDs. Kept
    /// separate from knownModelIDs(), which settings needs in full.
    static func selectedModelIDs() -> [String: [String]] {
        var selected: [String: [String]] = [:]
        for provider in providers {
            let models = ids(for: provider).subtracting(hiddenIDs(for: provider))
            if !models.isEmpty { selected[provider.rawValue] = models.sorted() }
        }
        return selected
    }

    static func accounts(from accounts: [AgentAccount]) -> [AgentAccount] {
        accounts.compactMap { account in
            guard account.signedIn else { return nil }
            var enabled = account
            let ids = ids(for: account.provider).subtracting(hiddenIDs(for: account.provider))
            enabled.models = account.isAPIKeyAccount ? ids.sorted() : (account.models ?? []).filter { ids.contains($0) }
            return enabled.models?.isEmpty == false ? enabled : nil
        }
    }
}
