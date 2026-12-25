import ApelinCore
import ApelinProtocol
import Foundation

enum ModelGroupStore {
    private static let key = "chat.modelGroups"
    private static let selectedKey = "chat.selectedModelGroup"

    private static func read() throws -> PreservedList<AgentModelGroup> {
        guard let data = UserDefaults.standard.data(forKey: key) else { return PreservedList() }
        return try JSONDecoder().decode(PreservedList<AgentModelGroup>.self, from: data)
    }

    static var groups: [AgentModelGroup] { (try? read().items) ?? [] }

    static var selected: AgentModelGroup? {
        guard let id = UserDefaults.standard.string(forKey: selectedKey) else { return nil }
        return groups.first { $0.id == id && !$0.members.isEmpty }
    }

    static func select(_ group: AgentModelGroup?) {
        UserDefaults.standard.set(group?.id, forKey: selectedKey)
        NotificationCenter.default.post(name: .composerModelSelectionChanged, object: nil)
    }

    static func change(_ edit: (inout [AgentModelGroup]) -> Void) throws {
        var list = try read()
        edit(&list.items)
        UserDefaults.standard.set(try JSONEncoder().encode(list), forKey: key)
        if selected == nil { UserDefaults.standard.removeObject(forKey: selectedKey) }
        Task { await WeChatModelList.pushIfChanged() }
        NotificationCenter.default.post(name: .composerModelSelectionChanged, object: nil)
    }
}

/// 提交前固定本次选择，避免准备附件期间切换模型影响正在发送的请求。
struct ChatModelChoice {
    let group: AgentModelGroup?
    let single: ComposerModelSelection?
    var provider: AgentProvider? { group?.members.first?.provider ?? single?.provider }
    var model: String? { group?.members.first?.model ?? single?.model }

    var accountID: String? { group == nil ? single?.storeID : group?.members.first?.accountID }

    init() {
        group = ModelGroupStore.selected
        single = group == nil ? ComposerModelSelection.current : nil
    }

    init(for id: UUID) {
        group = ModelGroupStore.selected
        single = group == nil ? ComposerModelSelection.selection(for: id) : nil
    }
}
