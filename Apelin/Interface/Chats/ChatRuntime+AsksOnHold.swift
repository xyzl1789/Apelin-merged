import ApelinProtocol
import Foundation

/// 其它会话正在等待的一件事：一个审批，或一个问题。输入框上方的卡片区按等待
/// 时间把它列出来，最多 show5 条，其余排队，前面的被隐藏、跳过、回答或完成后补上。
struct AskOnHold: Identifiable, Hashable {
    let chatID: UUID
    let approvalID: String
    let title: String
    let isQuestion: Bool
    let waitingSince: Date

    var id: String { approvalID }

    /// 卡片上的文字：先「审批或者提问：」，再会话标题。
    var label: String { "审批或者提问：\(title)" }

    /// 读屏时说明是哪一种，标题相同也分得清。
    var accessibilityLabel: String { (isQuestion ? "提问：" : "审批：") + title }
}

extension ChatRuntime {
    /// 除 `excluded` 之外，所有正在等读者决定的会话，按等待时间从早到晚。
    func asksOnHold(except excluded: UUID? = nil) -> [AskOnHold] {
        var items: [AskOnHold] = []
        for record in records.values {
            guard record.summary.id != excluded, record.sessionID != nil, record.task != nil,
                  let ask = Self.askOnHold(in: record.events)
            else { continue }
            let transcript = transcript(record.summary.id)
            let isQuestion = transcript.messages.contains { message in
                message.role.needsApproval && transcript.approvalIDs[message.id] == ask.id && message.question != nil
            }
            items.append(AskOnHold(
                chatID: record.summary.id,
                approvalID: ask.id,
                title: record.summary.displayTitle,
                isQuestion: isQuestion,
                waitingSince: ask.date,
            ))
        }
        return items.sorted { $0.waitingSince < $1.waitingSince }
    }

    /// 一段事件里仍未被回答的那次审批，连同它被问的时间。回放与已结束的回合不算。
    static func askOnHold(in events: [TaskEvent]) -> (id: String, date: Date)? {
        var waiting = false
        var resolved: Set<String> = []
        var current: (id: String, date: Date)?
        for event in events {
            let payload = event.payload
            switch event.kind {
            case TaskEvent.stateKind:
                guard let raw = payload?["state"]?.stringValue, let state = TaskState(rawValue: raw) else { continue }
                waiting = state == .waitingForApproval
                if !waiting { current = nil }
            case "approvalResolved":
                guard let id = payload?["approvalID"]?.stringValue else { continue }
                resolved.insert(id)
                if current?.id == id { current = nil }
            case "approvalRequested":
                guard waiting, let id = payload?["approvalID"]?.stringValue, !resolved.contains(id) else { continue }
                current = (id, event.time)
            case "finished", "prompt", "steer", "messageStarted":
                waiting = false
                current = nil
            default:
                break
            }
        }
        return current
    }
}

/// 被隐藏的卡片，按审批编号记：同一条一直不显示，新的一条照常出现。
enum AskOnHoldHidden {
    private static let key = "asksOnHold.hidden"

    static func isHidden(_ approvalID: String, in defaults: UserDefaults = .standard) -> Bool {
        (defaults.stringArray(forKey: key) ?? []).contains(approvalID)
    }

    static func hide(_ approvalID: String, in defaults: UserDefaults = .standard) {
        var ids = defaults.stringArray(forKey: key) ?? []
        guard !ids.contains(approvalID) else { return }
        ids.append(approvalID)
        // 只保留最近 200 条，旧的审批编号不再有用。
        if ids.count > 200 { ids.removeFirst(ids.count - 200) }
        defaults.set(ids, forKey: key)
    }
}