import ApelinCore
import ApelinProtocol
import Foundation

func checkWidgetIncremental() {
    let prompt = event(1, "prompt")
    let started = event(2, "messageStarted")
    var events = [prompt, started]
    var cached = WidgetChatTurnState()
    cached.update(events: events)
    precondition(cached.turnOpen && cached.turnStart == prompt.time && !cached.failed)

    events.append(event(3, "finished", ["reason": .string("failed")]))
    cached.update(events: events)
    precondition(!cached.turnOpen && cached.failed)
    precondition(cached == WidgetChatTurnState(events: events), "增量追加结果须与完整归约一致")

    events.append(event(4, "prompt"))
    events.append(event(5, "thinking", ["text": .string("新回合")]))
    cached.update(events: events)
    precondition(cached.turnOpen && cached.turnStart == events[3].time && !cached.failed)
    precondition(cached == WidgetChatTurnState(events: events), "新回合只消费新增事件")

    events[4] = event(6, "finished", ["reason": .string("completed")])
    cached.update(events: events)
    precondition(!cached.turnOpen && !cached.failed)
    precondition(cached == WidgetChatTurnState(events: events), "相同长度但尾事件被替换时须重建")

    events.removeLast()
    cached.update(events: events)
    precondition(cached.turnOpen && !cached.failed)
    precondition(cached == WidgetChatTurnState(events: events), "历史回退后须重建状态")

    var record = ChatRecord(summary: ChatSummary(title: "流式缓存", lastInteraction: Date()))
    record.summary.isWorking = true
    record.events = events
    let full = record.widgetChat(projectName: nil)
    let incremental = record.widgetChat(projectName: nil, turnState: cached)
    precondition(full.status == incremental.status && full.startedAt == incremental.startedAt,
                 "缓存行状态须与原有 widget 派生一致")
    print("通过：widget 会话行状态增量归约、尾替换与历史回退")
}
