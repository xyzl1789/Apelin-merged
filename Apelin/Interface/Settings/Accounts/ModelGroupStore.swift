import ApelinCore
import ApelinProtocol
import Foundation

enum ModelGroupStore {
    private static let key = "chat.modelGroups"
    private static let selectedKey = "chat.selectedModelGroup"
    private static let scopedPrefix = selectedKey + ".conversation."

    private static func selectionKey(_ id: UUID) -> String { scopedPrefix + id.uuidString }

    private static func read(defaults: UserDefaults = .standard) throws -> PreservedList<AgentModelGroup> {
        guard let data = defaults.data(forKey: key) else { return PreservedList() }
        return try JSONDecoder().decode(PreservedList<AgentModelGroup>.self, from: data)
    }

    static var groups: [AgentModelGroup] { (try? read().items) ?? [] }

    static func selected(for conversationID: UUID, defaults: UserDefaults = .standard) -> AgentModelGroup? {
        // 旧键没有会话归属，不把旧的全局选择套用到任何会话。
        guard let id = defaults.string(forKey: selectionKey(conversationID)), !id.isEmpty else { return nil }
        return try? read(defaults: defaults).items.first { $0.id == id && !$0.members.isEmpty }
    }

    static func select(_ group: AgentModelGroup?, for conversationID: UUID, defaults: UserDefaults = .standard) {
        // 空字符串是显式选了单模型，避免迟到的继承覆盖用户选择。
        defaults.set(group?.id ?? "", forKey: selectionKey(conversationID))
        NotificationCenter.default.post(name: .composerModelSelectionChanged, object: conversationID)
    }

    /// 只接收创建时捕获的组 ID，不在接管时重读父会话当前选择。
    static func seed(_ groupID: String?, for childID: UUID, defaults: UserDefaults = .standard) {
        let key = selectionKey(childID)
        guard defaults.object(forKey: key) == nil else { return }
        defaults.set(groupID ?? "", forKey: key)
    }

    static func forget(_ id: UUID, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: selectionKey(id))
    }

    /// 固定消息或打开请求使用的成员和各账号接口参数。
    static func snapshot(_ group: AgentModelGroup?) -> AgentModelGroup? {
        group.map { value in
            var frozen = value
            frozen.members = value.members.map { model in
                var member = model
                member.parameters = ModelParameters.values(for: model.provider, storeID: model.accountID, model: model.model).wire
                return member
            }
            return frozen
        }
    }

    static func change(_ edit: (inout [AgentModelGroup]) -> Void) throws {
        var list = try read()
        edit(&list.items)
        UserDefaults.standard.set(try JSONEncoder().encode(list), forKey: key)
        Task { await WeChatModelList.pushIfChanged() }
        NotificationCenter.default.post(name: .composerModelSelectionChanged, object: nil)
    }
}

/// 发送前固定选择，不受随后切换影响。
struct ChatModelChoice {
    let group: AgentModelGroup?
    let single: ComposerModelSelection?
    var provider: AgentProvider? { group?.members.first?.provider ?? single?.provider }
    var model: String? { group?.members.first?.model ?? single?.model }
    var accountID: String? { group == nil ? single?.storeID : group?.members.first?.accountID }

    init() {
        group = nil
        single = ComposerModelSelection.current
    }

    init(for id: UUID) {
        group = ModelGroupStore.selected(for: id)
        single = group == nil ? ComposerModelSelection.selection(for: id) : nil
    }
}
