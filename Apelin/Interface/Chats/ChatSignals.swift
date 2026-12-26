import ApelinCore
import ApelinProtocol
import Foundation

/// 只传递方向、会话标识与结果。工具输出只在对应回执到达时解码，不保存消息正文。
enum ChatSignal {
    case transfer(chat: UUID, other: String, returning: Bool)
    case factory(chat: UUID, success: Bool)
    case milestone(ChatMilestone)
}

enum ChatMilestone: String, CaseIterable {
    case fire, crown, diamond, octopus, moon, hourglass, rocket

    var title: String {
        switch self {
        case .fire: return String(localized: "Five Successful Builds in a Row")
        case .crown: return String(localized: "100 Calls in One Turn")
        case .diamond: return String(localized: "500 Calls in One Turn")
        case .octopus: return String(localized: "Five Chats at Once")
        case .moon: return String(localized: "Still Working at 3 AM")
        case .hourglass: return String(localized: "One Hour in One Turn")
        case .rocket: return String(localized: "First Package Published")
        }
    }
    var icon: String {
        switch self {
        case .fire: return "🔥"
        case .crown: return "👑"
        case .diamond: return "💎"
        case .octopus: return "🐙"
        case .moon: return "🌙"
        case .hourglass: return "⏳"
        case .rocket: return "🚀"
        }
    }
    private var key: String { "chat.medal." + rawValue }
    @MainActor var earned: Bool { UserDefaults.standard.bool(forKey: key) }
    @MainActor func unlock() -> Bool {
        guard ChatMotion.enabled(.achievements), !earned else { return false }
        UserDefaults.standard.set(true, forKey: key)
        return true
    }
}

/// 外层已按宿主游标去重，这里再按任务序号和调用 ID 限定单轮统计。
@MainActor struct ChatSignalStream {
    private struct Turn {
        let task: TaskID
        var cursor = EventSeq.start
        var began: Date?
        var calls: Set<String> = []
        var results: Set<String> = []
    }
    private var turns: [UUID: Turn] = [:]
    private static let streakKey = "chat.medal.consecutiveBuilds"

    mutating func consume(_ events: [TaskEvent], chat: UUID, task: TaskID) -> [ChatSignal] {
        guard !events.isEmpty else { return [] }
        var signals: [ChatSignal] = []
        var turn = turns.removeValue(forKey: chat) ?? Turn(task: task)
        if turn.task != task { turn = Turn(task: task) }
        let now = Date()
        let track = ChatMotion.enabled(.achievements)
        if !track { turn.calls.removeAll() }
        for event in events where event.seq > turn.cursor && !ChatFork.isHistorical(event) {
            turn.cursor = event.seq
            let payload = event.payload
            let recent = abs(event.time.timeIntervalSince(now)) <= 4
            func grant(_ badge: ChatMilestone) {
                if track, badge.unlock(), recent { signals.append(.milestone(badge)) }
            }
            if event.kind == "prompt" || event.kind == "historyRewound" {
                let report = ChatHistory.isAutomaticReport(event)
                if !report || turn.began == nil {
                    turn.began = event.kind == "prompt" ? event.time : nil
                    turn.calls.removeAll()
                    turn.results.removeAll()
                }
                if recent, report, case let .array(reports)? = payload?["reports"] {
                    let senders = Set(reports.compactMap { $0["childSessionID"]?.stringValue })
                    for session in senders where !session.isEmpty {
                        signals.append(.transfer(chat: chat, other: session, returning: true))
                    }
                }
            }
            if let began = turn.began, track {
                if event.time.timeIntervalSince(began) >= 3600 { grant(.hourglass) }
                if event.kind == "prompt" || event.kind == "toolCall" || event.kind == "messageStarted" || event.kind == "finished" {
                    if Calendar.current.component(.hour, from: event.time) == 3 { grant(.moon) }
                }
            }
            if event.kind == "finished" || event.kind == "turnStopAccepted" || event.kind == TaskEvent.stateKind &&
                ["failed", "cancelled", "interrupted", "succeeded"].contains(payload?["state"]?.stringValue ?? "") {
                turn.began = nil
                turn.calls.removeAll()
                turn.results.removeAll()
            }
            guard event.kind == "toolResult" || event.kind == "toolCall" else { continue }
            let id = payload?["id"]?.stringValue ?? ""
            let key = id.isEmpty ? "seq:\(event.seq)" : "id:" + id
            if event.kind == "toolCall" {
                guard track, turn.began != nil, turn.calls.count < 500, turn.calls.insert(key).inserted else { continue }
                if turn.calls.count == 100 { grant(.crown) }
                if turn.calls.count == 500 { grant(.diamond) }
                continue
            }
            guard let raw = payload?["tool"]?.stringValue, let tool = AgentToolName(rawValue: raw),
                  [.conversationCreate, .conversationSend, .projectBuild, .packagePublish, .packageRelease].contains(tool),
                  turn.results.insert(key).inserted else { continue }
            let error = payload?["isError"]?.boolValue == true
            var fields: [String: Any] = [:]
            if !error, let bytes = payload?["output"]?.stringValue?.data(using: .utf8) {
                fields = (try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]) ?? [:]
            }
            switch tool {
            case .conversationCreate, .conversationSend:
                if recent, !error, let session = fields["sessionID"] as? String, !session.isEmpty {
                    signals.append(.transfer(chat: chat, other: session, returning: false))
                }
            case .projectBuild:
                // 被拒绝的工具调用不是一次失败的构建；截断的回执也不猜测结果。
                guard !error, let success = fields["succeeded"] as? Bool else { continue }
                if recent { signals.append(.factory(chat: chat, success: success)) }
                if track && !ChatMilestone.fire.earned {
                    let defaults = UserDefaults.standard
                    let old = min(5, max(0, defaults.integer(forKey: Self.streakKey)))
                    let streak = success ? old + 1 : 0
                    defaults.set(streak, forKey: Self.streakKey)
                    if streak >= 5 { grant(.fire) }
                }
            case .packagePublish, .packageRelease:
                let key = tool == .packagePublish ? "published" : "uploaded"
                if !error, (fields[key] as? [String])?.isEmpty == false || fields["created"] as? Bool == true {
                    grant(.rocket)
                }
            default: break
            }
        }
        turns[chat] = turn
        return signals
    }

    mutating func checkClock(working: Set<UUID>, now: Date) -> [ChatMilestone] {
        turns = turns.filter { working.contains($0.key) }
        guard !working.isEmpty, ChatMotion.enabled(.achievements) else { return [] }
        var fresh: [ChatMilestone] = []
        if Calendar.current.component(.hour, from: now) == 3, ChatMilestone.moon.unlock() { fresh.append(.moon) }
        if turns.contains(where: { working.contains($0.key) && now.timeIntervalSince($0.value.began ?? now) >= 3600 }),
           ChatMilestone.hourglass.unlock() { fresh.append(.hourglass) }
        return fresh
    }
}
