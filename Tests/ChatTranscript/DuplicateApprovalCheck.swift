import ApelinCore
import ApelinProtocol
import Foundation

/// 重叠读取、分批接收和冷启动重建都只显示同一审批一次；
/// 决策后的迟到请求不能恢复旧卡片，不同审批 ID 仍各自等待。
func checkDuplicateApprovals() {
    checkPrePromptApprovalSelection()
    let promptID = UUID()
    let requested = event(4, "approvalRequested", [
        "approvalID": .string("重复审批-a"), "toolCallID": .string("调用-a"),
        "tool": .string("shell_run"), "arguments": .string("{}"),
    ])
    let second = event(9, "approvalRequested", [
        "approvalID": .string("重复审批-b"), "toolCallID": .string("调用-a"),
        "tool": .string("shell_run"), "arguments": .string("{}"),
    ])
    let log = [
        event(1, "prompt", ["id": .string(promptID.uuidString), "text": .string("检查审批重放")]),
        event(2, "messageStarted"),
        event(3, "toolCall", ["id": .string("调用-a"), "tool": .string("shell_run"), "arguments": .string("{}")]),
        requested,
        requested,
        event(6, TaskEvent.stateKind, ["state": .string(TaskState.waitingForApproval.rawValue)]),
        event(7, "approvalResolved", ["approvalID": .string("重复审批-a"), "decision": .string("deny")]),
        requested,
        second,
        second,
        event(11, "approvalResolved", ["approvalID": .string("重复审批-b"), "decision": .string("approve")]),
        second,
        event(13, "finished"),
        requested,
        second,
    ]

    func verify(_ transcript: ChatTranscript, count: Int) {
        let pending = transcript.messages.filter(\.role.needsApproval)
            .compactMap { transcript.approvalIDs[$0.id] }
        let expectedPending: [String]
        if (4 ... 6).contains(count) {
            expectedPending = ["重复审批-a"]
        } else if (9 ... 10).contains(count) {
            expectedPending = ["重复审批-b"]
        } else {
            expectedPending = []
        }
        precondition(pending == expectedPending, "重复或迟到请求不能多出待审批卡片，前缀 \(count)")
        precondition(Set(transcript.messages.map(\.id)).count == transcript.messages.count,
                     "可见消息 ID 必须唯一，不能重复追加审批")
        let approvals = transcript.messages.flatMap(\.trace).filter(\.role.isApproval)
        let expectedCount = count < 4 ? 0 : (count < 9 ? 1 : 2)
        precondition(approvals.count == expectedCount, "追踪中每个审批只保留一行，前缀 \(count)")
        precondition(Set(approvals.map(\.id)).count == approvals.count)
        if count >= 7 {
            precondition(approvals.first?.role == .approval(.deny), "重放不能把拒绝恢复成等待")
        }
        if count >= 11 {
            precondition(approvals.last?.role == .approval(.approve), "重放不能把同意恢复成等待")
        }
    }

    for end in 0 ... log.count {
        let prefix = Array(log.prefix(end))
        let cold = ChatTranscript(events: prefix) { _ in nil }
        verify(cold, count: end)
        // 在每个可能的批次边界重建，覆盖跨 append 的重复请求与决策。
        for split in 0 ... prefix.count {
            var folded = ChatTranscript(events: Array(prefix.prefix(split))) { _ in nil }
            folded.append(prefix.dropFirst(split)) { _ in nil }
            precondition(folded.messages == cold.messages && folded.approvalIDs == cold.approvalIDs,
                         "分批接收必须等同于冷读，前缀 \(end)、边界 \(split)")
            verify(folded, count: end)
        }
    }
    print("ok: 重复审批按原 ID 去重，决策后重放不复活，冷读与全部分批边界一致")
}

private func checkPrePromptApprovalSelection() {
    func asked(_ seq: UInt64, _ id: String, tool: String = "plugin_hook_BeforePrompt") -> TaskEvent {
        event(seq, "approvalRequested", ["approvalID": .string(id), "tool": .string(tool)])
    }
    func state(_ seq: UInt64, _ value: TaskState) -> TaskEvent {
        event(seq, TaskEvent.stateKind, ["state": .string(value.rawValue)])
    }
    func settled(_ seq: UInt64, _ id: String, _ decision: String) -> TaskEvent {
        event(seq, "approvalResolved", ["approvalID": .string(id), "decision": .string(decision)])
    }
    let prefix = [event(1, "prompt"), event(2, "finished")]
    let request = asked(3, "提示前请求")
    let waiting = state(4, .waitingForApproval)
    var record = ChatRecord(summary: ChatSummary(title: "提示前批准", lastInteraction: Date()))
    record.sessionID = "测试会话"
    record.task = TaskHandle(taskID: .make(), kind: .agent)
    record.run = .running
    record.events = prefix + [request, waiting]
    precondition(record.pendingApprovalID(isFollowed: true) == "提示前请求")
    precondition(record.pendingApprovalID(isFollowed: false) == nil)
    let transcript = ChatTranscript(events: record.events) { _ in nil }
    precondition(!transcript.isWorking && !transcript.isCompacting, "等待批准不能伪装成模型回合已运行")
    precondition(transcript.messages.contains {
        $0.role.needsApproval && transcript.approvalIDs[$0.id] == "提示前请求"
    }, "原卡片与原批准 ID 必须仍能对应")
    record.events = [request, waiting]
    precondition(record.pendingApprovalID(isFollowed: true) == "提示前请求", "没有历史 prompt 的新子会话也能显示")
    record.events = [request]
    precondition(record.pendingApprovalID(isFollowed: true) == nil, "等到宿主等待状态到达才展示")
    record.events.append(waiting)
    precondition(record.pendingApprovalID(isFollowed: true) == "提示前请求", "分批到达后能够展示")
    for decision in ["approve", "deny"] {
        record.events = prefix + [request, waiting, settled(5, "提示前请求", decision)]
        precondition(record.pendingApprovalID(isFollowed: true) == nil)
    }
    for boundary in [event(5, "finished"), event(5, "prompt"), event(5, "steer"),
                     event(5, "messageStarted"), state(5, .running), state(5, .interrupted)] {
        record.events = prefix + [request, waiting, boundary]
        precondition(record.pendingApprovalID(isFollowed: true) == nil, "旧请求不得跨越等待区间")
    }
    record.events = prefix + [request, waiting]
    for run in [ChatRunState.stopping, .ended] {
        record.run = run
        precondition(record.pendingApprovalID(isFollowed: true) == nil)
    }
    record.run = .running
    record.replay = SessionReplay(of: record.events)
    precondition(record.pendingApprovalID(isFollowed: true) == nil)
    record.replay = nil
    record.sessionID = nil
    precondition(record.pendingApprovalID(isFollowed: true) == nil)
    record.sessionID = "测试会话"
    let task = record.task
    record.task = nil
    precondition(record.pendingApprovalID(isFollowed: true) == nil)
    record.task = task
    record.events = prefix + [
        event(3, "approvalRequested", ["approvalID": .string("旧历史"), "historical": .bool(true)]),
        event(4, TaskEvent.stateKind, ["state": .string("waitingForApproval"), "historical": .bool(true)]),
    ]
    precondition(record.pendingApprovalID(isFollowed: true) == nil)
    record.events = [event(1, "prompt"), asked(2, "普通工具", tool: "shell_run"), state(3, .waitingForApproval)]
    precondition(record.pendingApprovalID(isFollowed: true) == "普通工具")
    // 并行请求解决较新一张后，仍显示尚未解决的原请求。
    record.events += [asked(4, "另一请求"), state(5, .waitingForApproval), settled(6, "另一请求", "deny")]
    precondition(record.pendingApprovalID(isFollowed: true) == "普通工具")
    record.events += [settled(7, "普通工具", "approve"), state(8, .running)]
    precondition(record.pendingApprovalID(isFollowed: true) == nil)
    let expired = event(5, "approvalExpired", ["approvalID": .string("提示前请求")])
    let historical = event(1, "approvalRequested", ["approvalID": .string("旧历史"), "historical": .bool(true)])
    let live = [request, waiting]
    record.events = live
    var other = record
    other.sessionID = "另一会话"
    other.task = TaskHandle(taskID: .make(), kind: .agent)
    precondition(record.pendingApprovalID(isFollowed: true, excluding: ["提示前请求"]) == nil)
    precondition(other.pendingApprovalID(isFollowed: true) == "提示前请求", "同名请求不能跨会话回收")
    record.events += [event(5, "reconnecting"), event(6, "waitingForNetwork")]
    precondition(record.pendingApprovalID(isFollowed: true) == "提示前请求", "断线不等于失效")
    record.events = live + [asked(5, "并行"), state(6, .waitingForApproval)]
    precondition(record.pendingApprovalID(isFollowed: true, excluding: ["并行"]) == "提示前请求")
    record.events = live + [expired, asked(6, "提示前请求"), state(7, .waitingForApproval)]
    precondition(record.pendingApprovalID(isFollowed: true) == nil, "迟到重复请求不能复活")
    let stale = [historical] + record.events
    for split in 0 ... stale.count {
        var folded = ChatTranscript(events: Array(stale.prefix(split))) { _ in nil }
        folded.append(stale.dropFirst(split)) { _ in nil }
        precondition(!folded.messages.contains { $0.role.needsApproval || $0.role.isApproval })
        precondition(!folded.messages.flatMap(\.trace).contains { $0.role.isApproval }, "失效不等于用户做过决定")
    }
    record.events = prefix
    record.replay = SessionReplay(of: prefix)
    precondition(record.take([historical]).isEmpty)
    let fresh = record.take(live)
    precondition(fresh.count == 2 && record.replay == nil, "新任务的首个审批不能被当作历史吞掉")
    precondition(record.pendingApprovalID(isFollowed: true) == "提示前请求")
    print("通过：提示前与普通批准独立选择，分批、多请求、解决、停止、结束及回放边界正确")
}
