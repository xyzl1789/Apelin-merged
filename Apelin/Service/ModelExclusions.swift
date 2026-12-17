import ApelinProtocol
import Foundation

extension Notification.Name {
    /// Posted whenever an exclusion rule or an automatic-assistant switch
    /// changes, so the settings rows and the composer can refresh together.
    static let modelExclusionsChanged = Notification.Name("wiki.qaq.apelin.modelExclusionsChanged")
}

/// 自动助手和测速使用同一套供应商/模型规则。两个集合可分别作为排除列表或允许列表；
/// 模型是否可用必须同时通过供应商规则和单模型规则。所有规则存于 UserDefaults。
enum ModelExclusions {
    /// A model is identified by its exact provider and model ID.
    struct ModelKey: Codable, Hashable, Sendable {
        var provider: String
        var model: String

        init(provider: AgentProvider, model: String) {
            self.provider = provider.rawValue
            self.model = model
        }
    }

    struct Stored: Codable, Sendable {
        var providers: [String] = []
        var models: [ModelKey] = []
        /// 开启后，只有选中的供应商可供自动助手使用。
        var providersAllowOnly = false
        /// 开启后，只有选中的模型可供自动助手使用。
        var modelsAllowOnly = false

        init(
            providers: [String] = [],
            models: [ModelKey] = [],
            providersAllowOnly: Bool = false,
            modelsAllowOnly: Bool = false,
        ) {
            self.providers = providers
            self.models = models
            self.providersAllowOnly = providersAllowOnly
            self.modelsAllowOnly = modelsAllowOnly
        }

        private enum CodingKeys: String, CodingKey {
            case providers, models, providersAllowOnly, modelsAllowOnly
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            providers = try values.decodeIfPresent([String].self, forKey: .providers) ?? []
            models = try values.decodeIfPresent([ModelKey].self, forKey: .models) ?? []
            providersAllowOnly = try values.decodeIfPresent(Bool.self, forKey: .providersAllowOnly) ?? false
            modelsAllowOnly = try values.decodeIfPresent(Bool.self, forKey: .modelsAllowOnly) ?? false
        }
    }

    private static let storageKey = "modelExclusions.rules"

    static var stored: Stored {
        get {
            // persisted-read: 读取失败不改原值；setter 覆盖前先保存并核对原始数据备份。
            guard let data = UserDefaults.standard.data(forKey: storageKey),
                  let decoded = try? JSONDecoder().decode(Stored.self, from: data)
            else { return Stored() }
            return decoded
        }
        set {
            guard save(newValue, to: .standard) else { return }
            NotificationCenter.default.post(name: .modelExclusionsChanged, object: nil)
        }
    }

    /// 保存前隔离坏偏好的原始字节；注入独立偏好域供回归验证，不触碰真实设置。
    @discardableResult
    static func save(_ value: Stored, to defaults: UserDefaults) -> Bool {
        if let original = defaults.data(forKey: storageKey),
           (try? JSONDecoder().decode(Stored.self, from: original)) == nil {
            let backupKey = storageKey + ".unreadable-" + UUID().uuidString
            defaults.set(original, forKey: backupKey)
            guard defaults.data(forKey: backupKey) == original else { return false }
        }
        guard let data = try? JSONEncoder().encode(value) else { return false }
        defaults.set(data, forKey: storageKey)
        return true
    }

    // MARK: - Rules

    static func isProviderSelected(_ provider: AgentProvider, rules: Stored = stored) -> Bool {
        rules.providers.contains(provider.rawValue)
    }

    static func isModelSelected(_ provider: AgentProvider, model: String, rules: Stored = stored) -> Bool {
        rules.models.contains(ModelKey(provider: provider, model: model))
    }

    static func isProviderExcluded(_ provider: AgentProvider, rules: Stored = stored) -> Bool {
        let selected = isProviderSelected(provider, rules: rules)
        return rules.providersAllowOnly ? !selected : selected
    }

    static func isModelExcluded(_ provider: AgentProvider, model: String, rules: Stored = stored) -> Bool {
        if isProviderExcluded(provider, rules: rules) { return true }
        let selected = isModelSelected(provider, model: model, rules: rules)
        return rules.modelsAllowOnly ? !selected : selected
    }

    static func setProvidersAllowOnly(_ enabled: Bool) {
        var rules = stored
        rules.providersAllowOnly = enabled
        stored = rules
    }

    static func setModelsAllowOnly(_ enabled: Bool) {
        var rules = stored
        rules.modelsAllowOnly = enabled
        stored = rules
    }

    static func setProvider(_ provider: AgentProvider, selected: Bool) {
        var rules = stored
        let raw = provider.rawValue
        if selected {
            if !rules.providers.contains(raw) { rules.providers.append(raw) }
        } else {
            rules.providers.removeAll { $0 == raw }
        }
        stored = rules
    }

    static func setModel(_ provider: AgentProvider, model: String, selected: Bool) {
        var rules = stored
        let key = ModelKey(provider: provider, model: model)
        if selected {
            if !rules.models.contains(key) { rules.models.append(key) }
        } else {
            rules.models.removeAll { $0 == key }
        }
        stored = rules
    }
}
