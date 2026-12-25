import ApelinCore
import ApelinProtocol
import Foundation

/// 在 TaskRegistry 接纳事件的同一次 actor 调用中归约；不加载历史、不缓存正文。
/// 终态只保留短期展示，不增加工作数量，也不能由迟到事件唤醒旧任务。
struct PetHUDTaskProjection: Sendable {
    private struct Entry: Sendable {
        var sessionID: String
        var title = "未命名会话"
        var hasTitleMetadata = false
        var project: String?
        var sequence: UInt64 = 0
        var working = false
        var taskEnded = false
        var phase = "thinking"
        var pending: [PetHUDMirrorSession.Approval] = []
        // 只有当前请求的完整批准证据；永不混入通用镜像或从历史恢复。
        var approvalBindings: [String: PetHUDApprovalBinding] = [:]
        var resolved: Set<String> = []
        var tools: [PetHUDRunningTool] = []
        var updated = Date.distantPast
        var changedAt: TimeInterval = 0
        var completedAt: TimeInterval?
        var endedAt: TimeInterval?

        mutating func finish(_ phase: String, at now: TimeInterval) {
            working = false; pending = []; tools = []; self.phase = phase
            approvalBindings.removeAll()
            completedAt = phase == "completed" ? now : nil
            endedAt = now; changedAt = now
        }
    }
    private var entries: [TaskID: Entry] = [:]

    mutating func created(_ task: TaskID, kind: TaskKind, session: String?) {
        guard kind == .agent, let session, UUID(uuidString: session) != nil else { return }
        // 新任务取代同会话旧实例；旧 taskID 的迟到事件没有条目可写。
        let now = ProcessInfo.processInfo.systemUptime
        entries = entries.filter {
            $0.value.sessionID != session && ($0.value.working || $0.value.endedAt.map { now - $0 < 30 } == true || !$0.value.taskEnded)
        }
        entries[task] = Entry(sessionID: session)
    }

    mutating func metadata(_ task: TaskID, title: String?, project: String?) {
        guard var entry = entries[task], !entry.taskEnded else { return }
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            entry.title = Self.clean(title, limit: 80)
            entry.hasTitleMetadata = true
        }
        entry.project = project.map { Self.clean($0, limit: 60) }
        entries[task] = entry
    }

    mutating func apply(_ event: TaskEvent, task: TaskID, terminal: Bool) {
        guard var entry = entries[task], !entry.taskEnded, event.seq.rawValue > entry.sequence else { return }
        entry.sequence = event.seq.rawValue
        // 历史标题可以恢复展示名称，但不能恢复工作、审批或终态新鲜度。
        if event.payload?["historical"]?.boolValue == true {
            if event.kind == "title", !entry.hasTitleMetadata,
               let text = event.payload?["text"]?.stringValue,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                entry.title = Self.clean(text, limit: 80)
            }
            if terminal { entry.taskEnded = true; entry.working = false; entry.pending = []; entry.tools = []; entry.approvalBindings.removeAll() }
            entries[task] = entry
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        entry.updated = max(entry.updated, event.time)
        if terminal {
            let state = event.payload?["state"]?.stringValue ?? "interrupted"
            if entry.working || (entry.endedAt != nil && ["failed", "interrupted", "cancelled"].contains(state)) {
                let phase = state == "failed" ? "failed" : (state == "interrupted" ? "interrupted" : (state == "cancelled" ? "cancelled" : "completed"))
                entry.finish(phase, at: now)
            }
            entry.taskEnded = true
            entries[task] = entry
            return
        }
        if !entry.working && !["title", "prompt", "compactionStarted", "historyRewound"].contains(event.kind) {
            entries[task] = entry
            return
        }
        let previousPhase = entry.phase, previousTools = entry.tools, previousPending = entry.pending
        switch event.kind {
        case "title":
            if let text = event.payload?["text"]?.stringValue { entry.title = Self.clean(text, limit: 80) }
        case "prompt":
            entry.working = true; entry.phase = "thinking"; entry.pending = []; entry.resolved = []; entry.tools = []
            entry.approvalBindings.removeAll()
            entry.completedAt = nil; entry.endedAt = nil; entry.changedAt = now
        case "compactionStarted":
            entry.working = true; entry.phase = "compacting"; entry.completedAt = nil; entry.endedAt = nil
        case "finished":
            let reason = event.payload?["reason"]?.stringValue
            entry.finish(reason == "failed" ? "failed" : (reason == "cancelled" || reason == "aborted" ? "cancelled" : "completed"), at: now)
        case "historyRewound":
            entry.working = false; entry.pending = []; entry.resolved = []; entry.tools = []
            entry.approvalBindings.removeAll()
            entry.phase = "idle"; entry.completedAt = nil; entry.endedAt = nil
        case "approvalRequested":
            if let id = event.payload?["approvalID"]?.stringValue, !id.isEmpty, id.utf8.count <= 128,
               !id.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
               !entry.resolved.contains(id), entry.resolved.count < 128,
               !entry.pending.contains(where: { $0.id == id }), entry.pending.count < 8 {
                entry.pending.append(.init(id: id,
                    root: event.payload?["detail"]?[RunCodeApproval.rootCommandDetail] != nil,
                    question: Self.isQuestion(event.payload)))
                if let binding = PetHUDApprovalBinding(taskID: task, sessionID: entry.sessionID, event: event) {
                    entry.approvalBindings[id] = binding
                }
            }
        case "approvalResolved", "approvalExpired":
            if let id = event.payload?["approvalID"]?.stringValue, !id.isEmpty, id.utf8.count <= 128,
               !id.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) {
                entry.pending.removeAll { $0.id == id }
                entry.approvalBindings.removeValue(forKey: id)
                if entry.resolved.count < 128 { entry.resolved.insert(id) }
            }
            entry.phase = entry.tools.isEmpty ? "thinking" : "tool"
        case "steer", "messageStarted", "thinking", "compactionFinished":
            entry.phase = entry.tools.isEmpty ? "thinking" : "tool"
        case "toolCallPreparing": entry.phase = "tool"
        case "text", "message": entry.phase = entry.tools.isEmpty ? "typing" : "tool"
        case "reconnecting": entry.phase = "retrying"
        case "waitingForNetwork": entry.phase = "network"
        case "toolCall":
            entry.phase = "tool"
            if let id = event.payload?["id"]?.stringValue, id.utf8.count <= 128, entry.tools.count < 32,
               !entry.tools.contains(where: { $0.id == id }) {
                entry.tools.append(.init(id: id, prop: .init(tool: event.payload?["tool"]?.stringValue)))
            }
        case "toolResult":
            if let id = event.payload?["id"]?.stringValue { entry.tools.removeAll { $0.id == id } }
            entry.phase = entry.tools.isEmpty ? "thinking" : "tool"
        case "error":
            // 供应商错误可以恢复；只有 finished/state 的真实终态才显示失败。
            entry.phase = "retrying"
        default: break
        }
        // 同阶段文本流不改变镜像；监督器只续租，避免逐块发送相同展示。
        if entry.phase != previousPhase || entry.tools != previousTools || entry.pending != previousPending { entry.changedAt = now }
        entries[task] = entry
    }

    /// 只取当前活动任务最后一张真实卡片；终止、历史或已解决状态均返回 nil。
    func approvalBinding(task: TaskID, sessionID: String, approvalID: String) -> PetHUDApprovalBinding? {
        guard let entry = entries[task], entry.working, !entry.taskEnded, entry.sessionID == sessionID,
              entry.pending.last?.id == approvalID, !entry.resolved.contains(approvalID) else { return nil }
        return entry.approvalBindings[approvalID]
    }

    func document(epoch: String, sequence: UInt64, observedAt: TimeInterval) -> PetHUDMirrorDocument {
        let working = entries.values.filter(\.working)
        let visible = entries.values.filter { entry in
            if entry.working { return true }
            guard let ended = entry.endedAt else { return false }
            let age = observedAt - ended
            return age >= 0 && age < (entry.phase == "failed" || entry.phase == "interrupted" ? 30 : 4)
        }.sorted {
            let left = !$0.pending.isEmpty ? 0 : (!$0.working && ($0.phase == "failed" || $0.phase == "interrupted") ? 1 : ($0.working ? 2 : 3))
            let right = !$1.pending.isEmpty ? 0 : (!$1.working && ($1.phase == "failed" || $1.phase == "interrupted") ? 1 : ($1.working ? 2 : 3))
            if left != right { return left < right }
            if $0.updated != $1.updated { return $0.updated > $1.updated }
            return $0.sessionID < $1.sessionID
        }.prefix(24).map { entry in
            let approval = entry.working ? entry.pending.last : nil
            let phase = approval.map { $0.question ? "question" : "approval" } ?? entry.phase
            // status旧字段不扩展；额外阶段细节仅经可选summary提供。
            let status = phase == "completed" || phase == "cancelled" ? "idle" : (phase == "interrupted" ? "failed" : (phase == "network" ? "retrying" : phase))
            return PetHUDMirrorSession(sessionID: entry.sessionID, title: entry.title, status: status,
                working: entry.working, project: entry.project, approval: approval,
                summary: PetHUDSafeSummary.text(phase: phase, tools: entry.tools.count), runningTools: entry.tools.count,
                updatedAt: entry.changedAt, completedAt: entry.completedAt,
                prop: phase == "tool" && entry.tools.count == 1 ? entry.tools.first?.prop : nil)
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
