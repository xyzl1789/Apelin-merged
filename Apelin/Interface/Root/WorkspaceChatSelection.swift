import Foundation

/// 只在一次冷启动内暂存点选。普通聊天的项目名是 nil，和没有点选不同。
struct PendingWorkspacePick {
    enum Resolution: Equatable { case none, restore, unavailable }

    private var target: (name: String?, projectID: String?)?

    mutating func record(name: String?, projectID: String?) {
        target = (name, projectID)
    }

    /// 项目已删除或同名重建时，不将原来的点选交给新项目。
    mutating func take(ready: Bool, name: String?, projectID: String?) -> Resolution {
        guard ready, let target else { return .none }
        self.target = nil
        return target.name == name && target.projectID == projectID ? .restore : .unavailable
    }
}

/// 每个工作区独立记住实际打开的会话，不修改发消息时间或列表顺序。
/// 每个项目单独一个偏好键，避免一次解码失败或整表写回影响其他项目。
struct WorkspaceChatSelection {
    private let defaults: UserDefaults
    private static let prefix = "chat.lastOpened."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func key(projectName: String?, projectID: String?) -> String {
        guard let projectName else { return Self.prefix + "general" }
        if let projectID, !projectID.isEmpty { return Self.prefix + "id." + projectID }
        // 冷启动链接可能早于项目目录加载；文件夹身份不随显示名改变。
        return Self.prefix + "folder." + projectName
    }

    func remember(_ chat: ChatSummary, projectID: String?) {
        let primary = key(projectName: chat.projectName, projectID: projectID)
        defaults.set(chat.id.uuidString, forKey: primary)
        if chat.projectName != nil, projectID?.isEmpty == false {
            defaults.removeObject(forKey: key(projectName: chat.projectName, projectID: nil))
        }
    }

    /// 仅在会话目录加载完成后调用。保存的 UUID 必须仍属于目标工作区。
    /// 失效或从未保存时，才使用原来的最近交互规则。
    func preferred(in chats: [ChatSummary], projectName: String?, projectID: String?, listComplete: Bool = true) -> ChatSummary? {
        let candidates = chats.filter { $0.projectName == projectName }
        let primary = key(projectName: projectName, projectID: projectID)
        var keys = [primary]
        if projectName != nil, projectID?.isEmpty == false {
            // 有文件夹键表示项目目录加载前又打开过会话，比旧的 ID 键更新。
            keys.insert(key(projectName: projectName, projectID: nil), at: 0)
        }
        for savedKey in keys {
            guard let raw = defaults.object(forKey: savedKey) else { continue }
            if let text = raw as? String, let id = UUID(uuidString: text),
               let chat = candidates.first(where: { $0.id == id }) {
                if savedKey != primary { remember(chat, projectID: projectID) }
                return chat
            }
            // 目录只读到一部分时不能判定记忆已失效，也不拿其它会话覆盖它。
            guard listComplete else { return nil }
            // 只移除当前工作区失效的选中项，不能清空其他项目的记录。
            defaults.removeObject(forKey: savedKey)
        }
        // 旧版本只有一个全局选中项；仅迁移到它真实所属的工作区。
        if let text = defaults.string(forKey: "chat.selectedID"), let id = UUID(uuidString: text),
           let chat = candidates.first(where: { $0.id == id }) {
            remember(chat, projectID: projectID)
            return chat
        }
        return SidebarOrder.newest(candidates)
    }

    /// 冷启动清理空会话时也保留各工作区的选中项；只读逐键值，不整表回写。
    var rememberedIDs: Set<UUID> {
        Set(defaults.dictionaryRepresentation().compactMap { entry in
            guard entry.key.hasPrefix(Self.prefix), let text = entry.value as? String else { return nil }
            return UUID(uuidString: text)
        })
    }

    func forget(_ id: UUID, projectName: String?, projectID: String?) {
        let keys = Set([
            key(projectName: projectName, projectID: projectID),
            key(projectName: projectName, projectID: nil),
        ])
        for savedKey in keys {
            if defaults.string(forKey: savedKey).flatMap(UUID.init(uuidString:)) == id {
                defaults.removeObject(forKey: savedKey)
            }
        }
    }

    /// 仅在项目明确删除后调用，不根据一次目录读取失败清理。
    func removeProject(named name: String, projectID: String?) {
        defaults.removeObject(forKey: key(projectName: name, projectID: projectID))
        defaults.removeObject(forKey: key(projectName: name, projectID: nil))
    }
}
