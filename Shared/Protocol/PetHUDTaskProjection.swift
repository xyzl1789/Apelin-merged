import ApelinCore
import ApelinProtocol
import Foundation

/// 由 TaskRegistry 在同一次 actor 调用中归约已接纳事件；没有独立订阅、历史加载或正文缓存。
/// 宿主重启从空投影开始，historical 回放不产生工作、审批或问题。
struct PetHUDTaskProjection: Sendable {
    private struct Entry: Sendable {
        var sessionID: String
        var title = "未命名会话"
        var project: String?
        var sequence: UInt64 = 0
        var working = false
        var phase = "thinking"
        var pending: [PetHUDMirrorSession.Approval] = []
        var tools: Set<String> = []
        var updated = Date.distantPast
    }
    private var entries: [TaskID: Entry] = [:]

    mutating func created(_ task: TaskID, kind: TaskKind, session: String?) {
        guard kind == .agent, let session, UUID(uuidString: session) != nil else { return }
        // 新任务取代同一会话的旧实例；旧任务迟到事件因 taskID 不同不能更新新条目。
        entries = entries.filter { $0.value.sessionID != session }
        entries[task] = Entry(sessionID: session)
    }

    mutating func metadata(_ task: TaskID, title: String?, project: String?) {
        guard var entry = entries[task] else { return }
        if let title { entry.title = Self.clean(title, limit: 80) }
        entry.project = project.map { Self.clean($0, limit: 60) }
        entries[task] = entry
    }

    mutating func apply(_ event: TaskEvent, task: TaskID, terminal: Bool) {
        guard var entry = entries[task], event.seq.rawValue > entry.sequence else { return }
        if terminal { entries.removeValue(forKey: task); return }
        entry.sequence = event.seq.rawValue
        // 回放时间不能冒充新鲜度；已中断轮次的旧审批绝不能在重开时短暂复活。
        if event.payload?["historical"]?.boolValue == true {
            entries[task] = entry
            return
        }
        entry.updated = event.time
        if !entry.working && !["title", "prompt", "compactionStarted", "finished", "historyRewound"].contains(event.kind) {
            entries[task] = entry
            return
        }
        switch event.kind {
        case "title":
            if let text = event.payload?["text"]?.stringValue { entry.title = Self.clean(text, limit: 80) }
        case "prompt":
            entry.working = true; entry.phase = "thinking"; entry.pending = []; entry.tools = []
        case "compactionStarted":
            entry.working = true; entry.phase = "compacting"
        case "finished", "historyRewound":
            entry.working = false; entry.pending = []; entry.tools = []; entry.phase = "idle"
        case "approvalRequested":
            if let id = event.payload?["approvalID"]?.stringValue, !id.isEmpty, id.utf8.count <= 128,
               !id.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
               !entry.pending.contains(where: { $0.id == id }), entry.pending.count < 8 {
                entry.pending.append(.init(id: id,
                    root: event.payload?["detail"]?[RunCodeApproval.rootCommandDetail] != nil,
                    question: Self.isQuestion(event.payload)))
            }
        case "approvalResolved":
            if let id = event.payload?["approvalID"]?.stringValue { entry.pending.removeAll { $0.id == id } }
            entry.phase = "thinking"
        case "steer", "messageStarted", "thinking", "toolCallPreparing", "compactionFinished":
            entry.phase = "thinking"
        case "text", "message": entry.phase = "typing"
        case "reconnecting", "waitingForNetwork": entry.phase = "retrying"
        case "toolCall":
            entry.phase = "tool"
            if let id = event.payload?["id"]?.stringValue, id.utf8.count <= 128, entry.tools.count < 32 { entry.tools.insert(id) }
        case "toolResult":
            if let id = event.payload?["id"]?.stringValue { entry.tools.remove(id) }
            entry.phase = entry.tools.isEmpty ? "thinking" : "tool"
        case "error": entry.phase = "retrying"
        default: break
        }
        entries[task] = entry
    }

    func document(epoch: String, sequence: UInt64, observedAt: TimeInterval) -> PetHUDMirrorDocument {
        let working = entries.values.filter(\.working)
        let visible = working.sorted {
            if $0.pending.isEmpty != $1.pending.isEmpty { return !$0.pending.isEmpty }
            if $0.updated != $1.updated { return $0.updated > $1.updated }
            return $0.sessionID < $1.sessionID
        }.prefix(24).map { entry in
            let approval = entry.pending.first
            return PetHUDMirrorSession(sessionID: entry.sessionID, title: entry.title,
                status: approval.map { $0.question ? "question" : "approval" } ?? entry.phase,
                working: true, project: entry.project, approval: approval)
        }
        return PetHUDMirrorDocument(epoch: epoch, sequence: sequence, observedAt: observedAt,
                                    connected: true, activeWorkCount: working.count, sessions: Array(visible))
    }

    private static func isQuestion(_ payload: JSONValue?) -> Bool {
        guard let detail = payload?["detail"]?[AgentQuestionRules.detailKey],
              let question = try? detail.decode(AgentQuestion.self), !question.options.isEmpty else { return false }
        return true
    }

    private static func clean(_ value: String, limit: Int) -> String {
        let scalars = value.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 }.prefix(limit)
        let result = String(String.UnicodeScalarView(scalars))
        return result.isEmpty ? "未命名会话" : result
    }
}
