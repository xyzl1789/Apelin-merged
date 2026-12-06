import ApelinCore
import ApelinProtocol
import Foundation

/// 重叠读取、分批接收和冷启动重建都只显示同一审批一次；
/// 决策后的迟到请求不能恢复旧卡片，不同审批 ID 仍各自等待。
func checkDuplicateApprovals() {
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
