import ApelinProtocol
import Foundation

/// 只传状态、短标题及原始 ID，不传正文、思考、参数、路径、凭据或审批决策。
struct PetHUDMirrorDocument: Encodable, Sendable {
    var version = 1
    var epoch: String
    var sequence: UInt64
    var observedAt: TimeInterval
    var connected: Bool
    var activeWorkCount: Int
    var sessions: [PetHUDMirrorSession]
}
struct PetHUDMirrorSession: Encodable, Equatable, Sendable {
    struct Approval: Encodable, Equatable, Sendable {
        var id: String
        var root: Bool
        var question: Bool
    }
    var sessionID: String
    var title: String
    var status: String
    var working: Bool
    var project: String?
    var approval: Approval?
}

/// 不构造 transcript、附件或消息行；只对生产记录中已接纳的增量事件作轻量归约。
struct PetHUDMirrorProjection {
    private struct Entry {
        var count = 0
        var last: TaskEvent?
        var phase = "thinking"
        var pending: [PetHUDMirrorSession.Approval] = []
        var tools: Set<String> = []
        var newestEventAt = Date.distantPast

        mutating func apply(_ event: TaskEvent) {
            newestEventAt = max(newestEventAt, event.time)
            switch event.kind {
            case "prompt": phase = "thinking"; pending = []; tools = []
            case "steer", "messageStarted", "thinking", "toolCallPreparing": phase = "thinking"
            case "text", "message": phase = "typing"
            case "reconnecting": phase = "retrying"
            case "toolCall":
                phase = "tool"
                if let id = event.payload?["id"]?.stringValue, id.utf8.count <= 128, tools.count < 32 { tools.insert(id) }
            case "toolResult":
                if let id = event.payload?["id"]?.stringValue { tools.remove(id) }
                phase = tools.isEmpty ? "thinking" : "tool"
            case "compactionStarted": phase = "compacting"
            case "compactionFinished": phase = "thinking"
            case "approvalRequested":
                guard let id = event.payload?["approvalID"]?.stringValue, !id.isEmpty, id.utf8.count <= 128,
                      !id.unicodeScalars.contains(where: { $0.value < 32 }), pending.count < 8,
                      !pending.contains(where: { $0.id == id }) else { return }
                pending.append(.init(id: id, root: ApprovalCardText.isRoot(event.payload),
                                     question: ApprovalCardText.question(event.payload) != nil))
            case "approvalResolved":
                if let id = event.payload?["approvalID"]?.stringValue { pending.removeAll { $0.id == id } }
                phase = "thinking"
            case "finished": phase = "idle"; pending = []; tools = []
            case "error": phase = "failed"
            case TaskEvent.stateKind where ChatTranscript.endsTask(event):
                phase = event.payload?["state"]?.stringValue == "failed" ? "failed" : "idle"
                pending = []; tools = []
            default: break
            }
        }
    }
    private var entries: [UUID: Entry] = [:]

    mutating func project(records: [ChatRecord], titles: [UUID: String], connected: Bool) -> (count: Int, sessions: [PetHUDMirrorSession]) {
        let present = Set(records.map { $0.summary.id })
        entries = entries.filter { present.contains($0.key) }
        guard connected else { return (0, []) }
        var output: [(priority: Int, updated: Date, value: PetHUDMirrorSession)] = []
        var workCount = 0
        for record in records {
            guard let sessionID = record.sessionID, UUID(uuidString: sessionID) != nil else { continue }
            let working = record.summary.isWorking && record.run != .ended
            let id = record.summary.id
            if !working {
                // 非活动会话不进入菜单，也不必重新归约其完整历史。把游标
                // 前移到已接纳记录末尾并清除瞬态审批/工具；任务恢复时从新事件
                // 继续，旧审批不会因投影重新出现而复活。
                var entry = Entry(count: record.events.count, last: record.events.last)
                entry.newestEventAt = record.events.last?.time ?? .distantPast
                entries[id] = entry
                continue
            }
            workCount += 1
            var entry = entries[id] ?? Entry()
            // 历史缩短或原来末项被替换时重归约；不按会重编号的 seq 推断所有旧事件都已读。
            if entry.count > record.events.count || (entry.count > 0 && record.events[entry.count - 1] != entry.last) { entry = Entry() }
            for event in record.events.dropFirst(entry.count) { entry.apply(event) }
            entry.count = record.events.count
            entry.last = record.events.last
            entries[id] = entry
            let approval = working ? entry.pending.first : nil
            let status = approval.map { $0.question ? "question" : "approval" }
                ?? (working ? (entry.phase == "idle" || entry.phase == "failed" ? "thinking" : entry.phase) : (entry.phase == "failed" ? "failed" : "idle"))
            // 完成会话不长期列在活动菜单中；已有错误只保留到主应用下一次事件更新。
            guard working || approval != nil else { continue }
            let item = PetHUDMirrorSession(sessionID: sessionID,
                title: Self.clean(titles[id] ?? record.summary.displayTitle, limit: 80), status: status, working: working,
                project: record.summary.projectName.map { Self.clean($0, limit: 60) }, approval: approval)
            let updated = max(record.summary.lastInteraction, entry.newestEventAt)
            output.append((approval != nil ? 0 : 1, updated, item))
        }
        output.sort {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            if $0.updated != $1.updated { return $0.updated > $1.updated }
            return $0.value.sessionID < $1.value.sessionID
        }
        return (workCount, Array(output.prefix(24)).map(\.value))
    }

    private static func clean(_ value: String, limit: Int) -> String {
        let allowed = value.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 }.prefix(limit)
        let result = String(String.UnicodeScalarView(allowed))
        return result.isEmpty ? "未命名会话" : String(result)
    }
}
