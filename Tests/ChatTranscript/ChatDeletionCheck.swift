import ApelinProtocol
import Foundation

/// 会话列表的左滑、长按和更多菜单始终询问同一删除确认；
/// 工作中的会话在确认后先停止，再删除。
func checkChatDeletion() {
    let untitled = ChatSummary.untitled(lastInteraction: Date(), projectName: "Clock")
    var pinnedUntitled = untitled
    pinnedUntitled.isPinned = true
    let named = ChatRecord(
        summary: ChatSummary(title: "Hook the clock", lastInteraction: Date(), projectName: "Clock"),
        sessionID: UUID().uuidString.lowercased(),
    )
    // one an agent opened, taken in at launch before its session had a title
    let opened = AgentSessionSummary(
        sessionID: UUID().uuidString.lowercased(),
        task: TaskHandle(taskID: TaskID("opened-task"), kind: .agent),
        state: .running,
        updatedAt: Date(),
        parentSessionID: named.sessionID,
    )
    guard let adopted = ChatAdoption.record(session: opened, records: [named])?.summary else {
        preconditionFailure("the conversation an agent opened is taken in")
    }
    precondition(untitled.isUntitled && adopted.isUntitled, "both still untitled")

    for chat in [untitled, pinnedUntitled, named.summary, adopted] {
        precondition(ChatRowAction.trailingSwipe(for: chat) == [.delete], "a row at rest swipes to Delete: \(chat)")
        precondition(ChatRowAction.menu(for: chat).last == .delete, "and its long press ends on Delete: \(chat)")
        var working = chat
        working.isWorking = true
        precondition(ChatRowAction.trailingSwipe(for: working) == [.delete, .stop], "one that works keeps Delete beside Stop")
        precondition(ChatRowAction.menu(for: working).first == .stop, "and its long press starts with Stop")
        precondition(ChatRowAction.menu(for: working).last == .delete)
    }
    precondition(ChatRowAction.menu(for: untitled) == [.pin, .delete])
    precondition(ChatRowAction.menu(for: pinnedUntitled) == [.unpin, .delete], "a pinned one unpins")
    precondition(ChatRowAction.leadingSwipe(for: pinnedUntitled) == [.unpin])
    precondition(ChatRowAction.leadingSwipe(for: untitled) == [.pin])

    for chat in [untitled, pinnedUntitled, named.summary, adopted] {
        var working = chat
        working.isWorking = true
        for origin in [ChatDeletion.Origin.sidebarRow, .moreMenu] {
            precondition(ChatDeletion.confirmation(for: chat, from: origin) == .delete, "所有空闲会话的删除入口都先确认")
            precondition(ChatDeletion.confirmation(for: working, from: origin) == .stopAndDelete, "工作中的会话确认后先停止再删除")
        }
    }
    print("ok: 所有会话删除入口均先确认，工作中的会话确认后先停止")
}
