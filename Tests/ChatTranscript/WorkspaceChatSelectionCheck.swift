import Foundation

/// 使用独立偏好域验证生产选择策略；不读取真实会话或用户偏好。
func checkWorkspaceChatSelection() {
    let suite = "test.workspace-selection." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let selection = WorkspaceChatSelection(defaults: defaults)
    let clockID = UUID().uuidString
    let notesID = UUID().uuidString
    let old = ChatSummary(title: "旧会话", lastInteraction: Date(timeIntervalSince1970: 1), projectName: "Clock")
    var recent = ChatSummary(title: "最近发送", lastInteraction: Date(timeIntervalSince1970: 2), projectName: "Clock")
    let other = ChatSummary(title: "其他项目", lastInteraction: Date(timeIntervalSince1970: 3), projectName: "Notes")
    let general = ChatSummary(title: "普通聊天", lastInteraction: Date(timeIntervalSince1970: 4))
    let all = [old, recent, other, general]
    func clock() -> ChatSummary? {
        selection.preferred(in: all, projectName: "Clock", projectID: clockID)
    }

    // 工作区预览先于完整会话列表到达，普通聊天的 nil 是一次实际点选。
    var pending = PendingWorkspacePick()
    precondition(pending.take(ready: true, name: nil, projectID: nil) == .none)
    pending.record(name: "Notes", projectID: notesID)
    precondition(pending.take(ready: false, name: nil, projectID: nil) == .none)
    precondition(pending.take(ready: true, name: "Notes", projectID: notesID) == .restore, "目录未就绪不能提前消费")
    precondition(pending.take(ready: true, name: "Notes", projectID: notesID) == .none, "同一次点选只能恢复一次")
    pending.record(name: "Clock", projectID: clockID)
    pending.record(name: "Notes", projectID: notesID)
    pending.record(name: "Clock", projectID: clockID)
    precondition(pending.take(ready: true, name: "Clock", projectID: clockID) == .restore, "连续切换以最后点回的项目为准")
    pending.record(name: "Clock", projectID: clockID)
    pending.record(name: nil, projectID: nil)
    precondition(pending.take(ready: true, name: nil, projectID: nil) == .restore, "普通聊天可覆盖上次点选")
    pending.record(name: "Clock", projectID: clockID)
    precondition(pending.take(ready: true, name: "Clock", projectID: UUID().uuidString) == .unavailable, "同名重建不能接收旧点选")
    pending.record(name: "Clock", projectID: clockID)
    precondition(pending.take(ready: true, name: nil, projectID: nil) == .unavailable, "删除不等于点选普通聊天")
    pending.record(name: "Empty", projectID: "empty")
    precondition(pending.take(ready: true, name: "Empty", projectID: "empty") == .restore)
    precondition(selection.preferred(in: all, projectName: "Empty", projectID: "empty") == nil, "空项目不回退到其它项目")

    precondition(clock()?.id == recent.id, "无记忆才按最近交互回退")
    selection.remember(old, projectID: clockID)
    selection.remember(other, projectID: notesID)
    selection.remember(general, projectID: nil)
    precondition(clock()?.id == old.id, "只打开没发消息，也覆盖最近发送的选择")
    precondition(selection.rememberedIDs == Set([old.id, other.id, general.id]), "启动清理保留所有工作区最后打开的空会话")
    precondition(selection.preferred(in: all, projectName: "Notes", projectID: notesID)?.id == other.id)
    precondition(selection.preferred(in: all, projectName: nil, projectID: nil)?.id == general.id)
    precondition(selection.preferred(in: [recent, other], projectName: "Clock", projectID: clockID, listComplete: false) == nil,
                 "只读到部分目录时，不把另一条会话误认成原来的选中项")
    precondition(selection.rememberedIDs.contains(old.id) && clock()?.id == old.id, "恢复读取后仍能打开旧记忆")
    precondition(selection.preferred(in: all, projectName: "Notes", projectID: notesID, listComplete: false)?.id == other.id,
                 "部分读取不影响其它项目已确认的会话")
    precondition(clock()?.lastInteraction == old.lastInteraction, "打开不修改列表时间")
    precondition(SidebarOrder.newest(all.filter { $0.projectName == "Clock" })?.id == recent.id)

    let reopened = WorkspaceChatSelection(defaults: UserDefaults(suiteName: suite)!)
    precondition(reopened.preferred(in: all, projectName: "Clock", projectID: clockID)?.id == old.id, "重新创建存储仍恢复各项目的记忆")
    recent.isWorking = true
    recent.lastInteraction = Date(timeIntervalSince1970: 100)
    precondition(selection.preferred(in: [old, recent, other], projectName: "Clock", projectID: clockID)?.id == old.id,
                 "其他会话状态或交互时间变化不抢选中目标")

    // 显示名不参与偏好键：项目仍用同一稳定 ID，摘要仍用固定文件夹身份。
    selection.remember(old, projectID: clockID)
    precondition(clock()?.id == old.id, "项目显示名变化不影响恢复")
    selection.forget(recent.id, projectName: "Clock", projectID: clockID)
    precondition(clock()?.id == old.id, "删除另一条会话不清除当前记忆")
    selection.forget(old.id, projectName: "Clock", projectID: clockID)
    precondition(selection.preferred(in: [recent], projectName: "Clock", projectID: clockID)?.id == recent.id)
    selection.remember(old, projectID: clockID)
    precondition(selection.preferred(in: [recent, other], projectName: "Clock", projectID: clockID)?.id == recent.id,
                 "已删除会话不再恢复")
    precondition(selection.preferred(in: [], projectName: "Empty", projectID: "empty") == nil,
                 "空项目不制造会话")

    // 损坏或错指其他项目的单个记录不影响其他项目。
    defaults.set("not-a-uuid", forKey: "chat.lastOpened.id." + clockID)
    precondition(clock()?.id == recent.id)
    precondition(selection.preferred(in: all, projectName: "Notes", projectID: notesID)?.id == other.id)
    defaults.set(other.id.uuidString, forKey: "chat.lastOpened.id." + clockID)
    precondition(clock()?.id == recent.id, "不能打开归属不符的会话")

    // 升级时仅将旧全局记录迁移给它所属的项目。
    defaults.set(old.id.uuidString, forKey: "chat.selectedID")
    precondition(clock()?.id == old.id)
    precondition(selection.preferred(in: all, projectName: "Notes", projectID: notesID)?.id == other.id)
    defaults.removeObject(forKey: "chat.selectedID")

    // 链接先于目录加载，文件夹键暂存的新选择应覆盖此前 ID 键。
    selection.remember(recent, projectID: clockID)
    selection.remember(old, projectID: nil)
    precondition(clock()?.id == old.id)
    precondition(defaults.object(forKey: "chat.lastOpened.folder.Clock") == nil, "目录可用后迁入稳定 ID")
    precondition(reopened.preferred(in: all, projectName: "Clock", projectID: clockID)?.id == old.id)

    selection.removeProject(named: "Clock", projectID: clockID)
    precondition(clock()?.id == recent.id, "明确删除项目后清理对应记忆")
    precondition(selection.preferred(in: all, projectName: "Notes", projectID: notesID)?.id == other.id)
    precondition(selection.preferred(in: all, projectName: nil, projectID: nil)?.id == general.id)
    print("ok: 各工作区恢复最后打开的会话，独立持久化且不改变排序")
}
