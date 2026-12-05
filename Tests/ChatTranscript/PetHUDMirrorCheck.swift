import ApelinCore
import ApelinProtocol
import Foundation

/// 直接调用生产投影器；不读取真实会话、偏好或网络，不构造 UI transcript 和附件。
func checkPetHUDMirror() throws {
    let backendID = "B1989EDD-237D-4CD8-B4A2-4F6FD804FF87"
    var record = ChatRecord(summary: ChatSummary(title: "镜像测试", lastInteraction: Date(), projectName: "项目"))
    record.sessionID = backendID
    record.summary.isWorking = true
    record.run = .running
    record.events = [event(1, "prompt", ["text": .string("不得发布的正文")]),
                     event(2, "thinking", ["text": .string("不得发布的思考")])]
    var projection = PetHUDMirrorProjection()
    var value = projection.project(records: [record], titles: [:], connected: true)
    precondition(value.count == 1 && value.sessions.first?.sessionID == backendID, "后端原始会话 ID 不能换成本地聊天 UUID")
    precondition(value.sessions.first?.status == "thinking")
    record.events.append(event(3, "toolCall", ["id": .string("call"), "arguments": .string("不得发布的参数")]))
    value = projection.project(records: [record], titles: [:], connected: true)
    precondition(value.sessions.first?.status == "tool")
    record.events.append(event(4, "approvalRequested", [
        "approvalID": .string("原始审批-1"), "detail": .object([RunCodeApproval.rootCommandDetail: .string("不得发布的 root 命令")])
    ]))
    value = projection.project(records: [record], titles: [:], connected: true)
    precondition(value.sessions.first?.status == "approval" && value.sessions.first?.approval?.id == "原始审批-1")
    precondition(value.sessions.first?.approval?.root == true, "根权限标记沿用既有审批展示规则")
    let document = PetHUDMirrorDocument(epoch: UUID().uuidString, sequence: 1, observedAt: 1, connected: true,
                                        activeWorkCount: value.count, sessions: value.sessions)
    let serialized = String(decoding: try JSONEncoder().encode(document), as: UTF8.self)
    precondition(!serialized.contains("不得发布") && !serialized.contains("arguments") && !serialized.contains("ownerVerified"),
                 "状态通道不泄露正文、思考、参数或批准凭证")
    let same = projection.project(records: [record], titles: [:], connected: true)
    precondition(same.sessions == value.sessions, "同一事件集重复投影不重复叠加审批")
    record.events.append(event(5, "approvalResolved", ["approvalID": .string("原始审批-1")]))
    value = projection.project(records: [record], titles: [:], connected: true)
    precondition(value.sessions.first?.approval == nil && value.count == 1, "只有原事件解决原审批")
    record.events.append(event(6, "text", ["text": .string("正文")]))
    precondition(projection.project(records: [record], titles: [:], connected: true).sessions.first?.status == "typing")
    let offline = projection.project(records: [record], titles: [:], connected: false)
    precondition(offline.sessions.isEmpty && offline.count == 0, "对账未连接不展示旧请求；生命周期另保留未知语义")
    record.events = [event(1, "prompt")]
    precondition(projection.project(records: [record], titles: [:], connected: true).sessions.first?.status == "thinking", "历史缩短后重建")
    record.events.append(event(2, "approvalRequested", ["approvalID": .string("问题-2"), "detail": .object([
        "question": .object(["question": .string("选择？"), "options": .array([
            .object(["label": .string("甲")]), .object(["label": .string("乙")])]), "multiple": .bool(false)])
    ])]))
    value = projection.project(records: [record], titles: [:], connected: true)
    precondition(value.sessions.first?.status == "question" && value.sessions.first?.approval?.question == true)
    record.run = .ended
    precondition(projection.project(records: [record], titles: [:], connected: true).sessions.isEmpty, "宿主确认结束时不留下死审批")
    record.run = .running
    record.events.append(event(3, "finished"))
    record.summary.isWorking = false
    precondition(projection.project(records: [record], titles: [:], connected: true).count == 0)
    let records = (0 ..< 30).map { index -> ChatRecord in
        var copy = record
        copy.summary.id = UUID(); copy.summary.isWorking = true
        copy.sessionID = UUID().uuidString
        copy.events = [event(1, "prompt")]
        copy.summary.title = String(repeating: "🙂", count: 300) + "\u{0}"
        return copy
    }
    value = projection.project(records: records, titles: [:], connected: true)
    precondition(value.count == 30 && value.sessions.count == 24, "真实数量不按菜单上限截断")
    precondition(value.sessions.allSatisfy { $0.title.utf16.count <= 160 && !$0.title.contains("\u{0}") }, "标题有界且去除控制字符")
    precondition(projection.project(records: [], titles: [:], connected: true).sessions.isEmpty, "删会话不残留镜像")

    var inactive = ChatRecord(summary: ChatSummary(title: "已结束会话", lastInteraction: Date()))
    inactive.sessionID = "0E9B3C69-4A9E-4E7A-BEF7-27A4AD31233A"
    inactive.summary.isWorking = false
    inactive.run = .ended
    inactive.events = [event(1, "prompt"), event(2, "approvalRequested", ["approvalID": .string("过期审批")])]
    var recoveryProjection = PetHUDMirrorProjection()
    precondition(recoveryProjection.project(records: [inactive], titles: [:], connected: true).sessions.isEmpty,
                 "非活动会话不扫描成待处理状态")
    inactive.summary.isWorking = true
    inactive.run = .running
    value = recoveryProjection.project(records: [inactive], titles: [:], connected: true)
    precondition(value.sessions.first?.status == "thinking" && value.sessions.first?.approval == nil,
                 "恢复任务不会从已跳过的旧历史复活审批")
    inactive.events.append(event(3, "prompt"))
    inactive.events.append(event(4, "approvalRequested", ["approvalID": .string("当前审批")]))
    value = recoveryProjection.project(records: [inactive], titles: [:], connected: true)
    precondition(value.sessions.first?.approval?.id == "当前审批", "恢复后的新事件仍正常投影")

    var longRun = ChatRecord(summary: ChatSummary(title: "持续运行", lastInteraction: Date(timeIntervalSince1970: 100)))
    longRun.sessionID = "A1893B71-FB20-459E-9F1B-6511BC31B9C1"
    longRun.summary.isWorking = true
    longRun.run = .running
    longRun.events = [event(300, "thinking")]
    var recentTap = ChatRecord(summary: ChatSummary(title: "最近交互", lastInteraction: Date(timeIntervalSince1970: 200)))
    recentTap.sessionID = "F25DA963-C5EE-4930-A3FE-0B297B7D31B4"
    recentTap.summary.isWorking = true
    recentTap.run = .running
    recentTap.events = [event(200, "prompt")]
    let ranked = PetHUDMirrorProjection().project(records: [recentTap, longRun], titles: [:], connected: true)
    precondition(ranked.sessions.first?.sessionID == longRun.sessionID,
                 "长时间运行的会话按新事件排序，不被过期的交互时间压后")
    print("桌宠生产状态投影回归通过：原 ID、审批解决、结束、断线、增量与隐私边界。")
}
