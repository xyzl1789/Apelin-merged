import ApelinProtocol
import Foundation

@main
struct ModelExclusionsCheck {
    static func main() throws {
        let suite = "model-exclusions-check-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            preconditionFailure("无法创建隔离偏好域")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "modelExclusions.rules"
        let damaged = Data("{损坏的数据".utf8)
        defaults.set(damaged, forKey: key)
        let next = ModelExclusions.Stored(providers: ["测试服务商"], models: [])
        precondition(ModelExclusions.save(next, to: defaults))
        let backups = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(key + ".unreadable-") }
        precondition(backups.count == 1, "坏偏好必须保留一次原始备份")
        precondition(defaults.data(forKey: backups[0]) == damaged, "备份字节必须完全相同")
        let decoded = try JSONDecoder().decode(ModelExclusions.Stored.self, from: defaults.data(forKey: key)!)
        precondition(decoded.providers == next.providers)
        precondition(!decoded.providersAllowOnly && !decoded.modelsAllowOnly)

        let legacy = Data(#"{"providers":["openAI"],"models":[{"provider":"openAI","model":"gpt-4o"}]}"#.utf8)
        let oldRules = try JSONDecoder().decode(ModelExclusions.Stored.self, from: legacy)
        precondition(!oldRules.providersAllowOnly && !oldRules.modelsAllowOnly,
                     "旧版偏好缺少模式字段时保持原排除语义")
        precondition(ModelExclusions.isProviderExcluded(.openAI, rules: oldRules))
        precondition(ModelExclusions.isModelExcluded(.openAI, model: "gpt-4o", rules: oldRules))
        precondition(!ModelExclusions.isProviderExcluded(.anthropic, rules: oldRules))

        let allowed = ModelExclusions.Stored(
            providers: [AgentProvider.openAI.rawValue],
            models: [.init(provider: .openAI, model: "gpt-4o")],
            providersAllowOnly: true,
            modelsAllowOnly: true,
        )
        precondition(!ModelExclusions.isProviderExcluded(.openAI, rules: allowed))
        precondition(ModelExclusions.isProviderExcluded(.anthropic, rules: allowed))
        precondition(!ModelExclusions.isModelExcluded(.openAI, model: "gpt-4o", rules: allowed))
        precondition(ModelExclusions.isModelExcluded(.openAI, model: "other", rules: allowed))
        precondition(ModelExclusions.isModelExcluded(.anthropic, model: "claude", rules: allowed),
                     "供应商允许列表与模型允许列表同时开启时必须同时命中")

        let noProviders = ModelExclusions.Stored(providersAllowOnly: true)
        let noModels = ModelExclusions.Stored(modelsAllowOnly: true)
        precondition(ModelExclusions.isProviderExcluded(.openAI, rules: noProviders),
                     "空供应商允许列表不放行任何供应商")
        precondition(ModelExclusions.isModelExcluded(.openAI, model: "gpt-4o", rules: noModels),
                     "空模型允许列表不放行任何模型")

        let switched = ModelExclusions.Stored(
            providers: [AgentProvider.openAI.rawValue],
            providersAllowOnly: true,
        )
        precondition(ModelExclusions.save(switched, to: defaults))
        let roundTrip = try JSONDecoder().decode(ModelExclusions.Stored.self, from: defaults.data(forKey: key)!)
        precondition(roundTrip.providersAllowOnly && !roundTrip.modelsAllowOnly)
        precondition(roundTrip.providers == switched.providers)
        precondition(ModelExclusions.save(.init(), to: defaults))
        precondition(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(key + ".unreadable-") }.count == 1,
                     "正常数据更新不能生成损坏备份")
        print("通过：旧偏好兼容、供应商/模型独立允许列表、空列表语义及坏数据备份")
    }
}
