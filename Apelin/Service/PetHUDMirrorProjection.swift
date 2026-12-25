import ApelinProtocol
import Foundation

/// 只归约内存中已接纳的新增事件；不构造 transcript、不加载历史或附件。
struct PetHUDMirrorProjection {
    private struct Entry {
        var sessionID: String
        var count = 0
        var last: TaskEvent?
        var phase = "thinking"
        var pending: [PetHUDMirrorSession.Approval] = []
        var resolved: Set<String> = []
        var tools: [PetHUDRunningTool] = []
        var newestEventAt = Date.distantPast
        var changedAt: TimeInterval = 0
        var completedAt: TimeInterval?
        var endedAt: TimeInterval?
        var wasWorking = false
        var turnClosed = false

        mutating func apply(_ event: TaskEvent, now: TimeInterval) {
            newestEventAt = max(newestEventAt, event.time)
            guard event.payload?["historical"]?.boolValue != true else { return }
            if turnClosed && !["prompt", "compactionStarted", "historyRewound"].contains(event.kind) { return }
            let previousPhase = phase, previousTools = tools, previousPending = pending
            switch event.kind {
            case "prompt":
                phase = "thinking"; pending = []; resolved = []; tools = []
                completedAt = nil; endedAt = nil; turnClosed = false; changedAt = now
            case "steer", "messageStarted", "thinking", "compactionFinished": phase = tools.isEmpty ? "thinking" : "tool"
            case "toolCallPreparing": phase = "tool"
            case "text", "message": phase = tools.isEmpty ? "typing" : "tool"
            case "reconnecting", "error": phase = "retrying"
            case "waitingForNetwork": phase = "network"
            case "toolCall":
                phase = "tool"
                if let id = event.payload?["id"]?.stringValue, id.utf8.count <= 128, tools.count < 32,
                   !tools.contains(where: { $0.id == id }) {
                    tools.append(.init(id: id, prop: .init(tool: event.payload?["tool"]?.stringValue)))
                }
            case "toolResult":
                if let id = event.payload?["id"]?.stringValue { tools.removeAll { $0.id == id } }
                phase = tools.isEmpty ? "thinking" : "tool"
            case "compactionStarted":
                phase = "compacting"; completedAt = nil; endedAt = nil; turnClosed = false
            case "approvalRequested":
                guard let id = event.payload?["approvalID"]?.stringValue, !id.isEmpty, id.utf8.count <= 128,
                      !id.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }), pending.count < 8,
                      !resolved.contains(id), resolved.count < 128, !pending.contains(where: { $0.id == id }) else { return }
                pending.append(.init(id: id, root: ApprovalCardText.isRoot(event.payload),
                                     question: ApprovalCardText.question(event.payload) != nil))
            case "approvalResolved", "approvalExpired":
                if let id = event.payload?["approvalID"]?.stringValue, !id.isEmpty, id.utf8.count <= 128,
                   !id.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) {
                    pending.removeAll { $0.id == id }
                    if resolved.count < 128 { resolved.insert(id) }
                }
                phase = tools.isEmpty ? "thinking" : "tool"
            case "finished":
                let reason = event.payload?["reason"]?.stringValue
                finish(reason == "failed" ? "failed" : (reason == "cancelled" || reason == "aborted" ? "cancelled" : "completed"), now: now)
            case TaskEvent.stateKind where ChatTranscript.endsTask(event):
                let state = event.payload?["state"]?.stringValue
                finish(state == "failed" ? "failed" : (state == "interrupted" ? "interrupted" : (state == "cancelled" ? "cancelled" : "completed")), now: now)
            case "historyRewound":
                phase = "idle"; pending = []; resolved = []; tools = []; completedAt = nil; endedAt = nil; turnClosed = true
            default: break
            }
            if phase != previousPhase || tools != previousTools || pending != previousPending { changedAt = now }
        }

        mutating func finish(_ phase: String, now: TimeInterval) {
            self.phase = phase; pending = []; tools = []; turnClosed = true; endedAt = now
            completedAt = phase == "completed" ? now : nil; changedAt = now
        }
    }
    private var entries: [UUID: Entry] = [:]

    mutating func project(records: [ChatRecord], titles: [UUID: String], connected: Bool) -> (count: Int, sessions: [PetHUDMirrorSession]) {
        let present = Set(records.map { $0.summary.id })
        entries = entries.filter { present.contains($0.key) }
        guard connected else { return (0, []) }
        let now = ProcessInfo.processInfo.systemUptime
        var output: [(priority: Int, updated: Date, value: PetHUDMirrorSession)] = []
        var workCount = 0
        for record in records {
            guard let sessionID = record.sessionID, UUID(uuidString: sessionID) != nil else { continue }
            let active = record.summary.isWorking && record.run != .ended
            let id = record.summary.id
            var entry = entries[id] ?? Entry(sessionID: sessionID)
            if entry.sessionID != sessionID || entry.count > record.events.count ||
                (entry.count > 0 && record.events[entry.count - 1] != entry.last) {
                entry = Entry(sessionID: sessionID)
            }
            if !active && !entry.wasWorking {
                // 冷读的非活动历史不产生审批、失败或庆祝；仅前移游标。
                entry.count = record.events.count; entry.last = record.events.last
            } else {
                for event in record.events.dropFirst(entry.count) { entry.apply(event, now: now) }
                entry.count = record.events.count; entry.last = record.events.last
            }
            if !active { entry.pending = []; entry.tools = [] }
            let working = active && !entry.turnClosed
            entry.wasWorking = working
            entries[id] = entry
            if working { workCount += 1 }
            let age = entry.endedAt.map { now - $0 }
            let recentTerminal = age.map { $0 >= 0 && $0 < (entry.phase == "failed" || entry.phase == "interrupted" ? 30 : 4) } == true
            guard working || recentTerminal else { continue }
            let approval = working ? entry.pending.last : nil
            let phase = approval.map { $0.question ? "question" : "approval" } ?? entry.phase
            let status = phase == "completed" || phase == "cancelled" ? "idle" : (phase == "interrupted" ? "failed" : (phase == "network" ? "retrying" : phase))
            let item = PetHUDMirrorSession(sessionID: sessionID,
                title: Self.clean(titles[id] ?? record.summary.displayTitle, limit: 80), status: status, working: working,
                project: record.summary.projectName.map { Self.clean($0, limit: 60) }, approval: approval,
                summary: PetHUDSafeSummary.text(phase: phase, tools: entry.tools.count), runningTools: entry.tools.count,
                updatedAt: entry.changedAt, completedAt: entry.completedAt,
                prop: working && phase == "tool" && entry.tools.count == 1 ? entry.tools.first?.prop : nil)
            let updated = max(record.summary.lastInteraction, entry.newestEventAt)
            let priority = approval != nil ? 0 : (!working && (phase == "failed" || phase == "interrupted") ? 1 : (working ? 2 : 3))
            output.append((priority, updated, item))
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
