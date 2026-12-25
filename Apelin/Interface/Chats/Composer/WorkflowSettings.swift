import ApelinProtocol
import Foundation

struct WorkflowSettings: Codable {
    enum ModelMode: String, Codable { case single, multi }

    var enabled = false
    var modelMode: ModelMode = .single
    var stages: [WorkflowModel?] = [nil, nil, nil]

    private enum CodingKeys: String, CodingKey { case enabled, modelMode, stages }

    init(enabled: Bool = false, modelMode: ModelMode = .single, stages: [WorkflowModel?] = [nil, nil, nil]) {
        self.enabled = enabled
        self.modelMode = modelMode
        self.stages = stages
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        modelMode = try values.decodeIfPresent(ModelMode.self, forKey: .modelMode) ?? (enabled ? .multi : .single)
        stages = try values.decodeIfPresent([WorkflowModel?].self, forKey: .stages) ?? [nil, nil, nil]
    }

    static func load(_ key: String, defaults: UserDefaults = .standard) -> Self? {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(Self.self, from: data), value.stages.count == 3 else { return nil }
        return value
    }

    func save(_ key: String, defaults: UserDefaults = .standard) {
        var preset = self
        preset.enabled = false
        if let data = try? JSONEncoder().encode(preset) { defaults.set(data, forKey: key) }
    }

    // 旧项目和全局配置只提供模型预设，不能替任何会话开启工作流。
    private static func enabledKey(_ id: UUID) -> String { "workflow.enabled.chat." + id.uuidString }

    static func setEnabled(_ enabled: Bool, for id: UUID, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey(id))
    }

    static func forget(_ id: UUID, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: enabledKey(id))
    }

    static func effective(for id: UUID, project: String?, defaults: UserDefaults = .standard) -> Self {
        var settings = project.flatMap { load("workflow.project." + $0, defaults: defaults) }
            ?? load("workflow.global", defaults: defaults) ?? Self()
        settings.enabled = defaults.bool(forKey: enabledKey(id))
        return settings
    }

    enum Route { case blocked, ordinary, workflow }

    func route(active: Bool, working: Bool) -> Route {
        if active { return .blocked }
        if working || !enabled { return .ordinary }
        return .workflow
    }

    func resolvedStages(single: WorkflowModel?) -> [WorkflowModel]? {
        guard enabled else { return nil }
        if modelMode == .single {
            guard let single else { return nil }
            return Array(repeating: single, count: 3)
        }
        let configured = stages.compactMap { $0 }
        return configured.count == 3 ? configured : nil
    }

    func available(in choices: [WorkflowModel], single: WorkflowModel? = nil) -> Bool {
        resolvedStages(single: single)?.allSatisfy(choices.contains) == true
    }

    func matches(_ models: [WorkflowModel], single: WorkflowModel? = nil, editor: ComposerDraft, live: ComposerDraft, revision: UUID?, current: UUID?) -> Bool {
        enabled && resolvedStages(single: single) == models && revision == current
            && live.id == editor.id && live.text == editor.text && live.attachments.isEmpty
    }
}

extension WorkflowRequest {
    func openingModel(phase: String?) -> WorkflowModel? {
        switch action {
        case .start, .revise: design
        case .approve, .repair: implementation
        case .retry:
            switch phase {
            case "implementation": implementation
            case "review": review
            default: design
            }
        case .cancel, .status, .accept: nil
        }
    }
}
