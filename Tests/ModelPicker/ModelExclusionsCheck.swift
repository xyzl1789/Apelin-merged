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
        precondition(ModelExclusions.save(.init(), to: defaults))
        precondition(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(key + ".unreadable-") }.count == 1,
                     "正常数据更新不能生成损坏备份")
        print("通过：模型排除偏好保留坏数据原字节，正常写入不重复备份")
    }
}
