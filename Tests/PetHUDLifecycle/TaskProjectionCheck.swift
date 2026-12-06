import ApelinCore
import ApelinProtocol
import Foundation

/// 直接归约后台的生产 TaskEvent；不加载历史、不连接真实宿主或执行会话操作。
@main
enum PetHUDTaskProjectionCheck {
    static func main() throws {
        var projection = PetHUDTaskProjection()
        let session = UUID().uuidString, task = TaskID.make(), epoch = UUID().uuidString
        var seq: UInt64 = 0
        func event(_ kind: String, _ values: [String: JSONValue] = [:]) -> TaskEvent {
            seq += 1
            return TaskEvent(seq: EventSeq(seq), kind: kind,
                             time: Date(timeIntervalSince1970: Double(seq)), payload: .object(values))
        }
        func document(after delay: TimeInterval = 0) -> PetHUDMirrorDocument {
            projection.document(epoch: epoch, sequence: seq + 1,
                                observedAt: ProcessInfo.processInfo.systemUptime + delay)
        }
        projection.created(task, kind: .agent, session: session)
        projection.metadata(task, title: "后台测试", project: "测试项目")
        projection.apply(event("prompt", ["historical": .bool(true)]), task: task, terminal: false)
        projection.apply(event("approvalRequested", ["approvalID": .string("历史审批"), "historical": .bool(true)]), task: task, terminal: false)
        precondition(document().activeWorkCount == 0, "历史回放不能制造工作或旧审批")
        projection.apply(event("prompt", ["text": .string("不得发布的正文")]), task: task, terminal: false)
        precondition(document().activeWorkCount == 1 && document().sessions.first?.sessionID == session)
        projection.apply(event("thinking", ["text": .string("不得发布的思考")]), task: task, terminal: false)
        projection.apply(event("toolCall", ["id": .string("工具-1"), "arguments": .string("不得发布的参数")]), task: task, terminal: false)
        precondition(document().sessions.first?.status == "tool")
        let approval = event("approvalRequested", ["approvalID": .string("真实审批"), "detail": .object([
            RunCodeApproval.rootCommandDetail: .string("不得发布的命令")])])
        projection.apply(approval, task: task, terminal: false)
        projection.apply(approval, task: task, terminal: false)
        precondition(document().sessions.first?.approval?.id == "真实审批" && document().sessions.first?.approval?.root == true)
        projection.apply(event("approvalResolved", ["approvalID": .string("其他审批")]), task: task, terminal: false)
        precondition(document().sessions.first?.approval?.id == "真实审批", "不得跨 ID 撤销")
        projection.apply(event("approvalResolved", ["approvalID": .string("真实审批")]), task: task, terminal: false)
        precondition(document().sessions.first?.approval == nil)
        projection.apply(approval, task: task, terminal: false)
        precondition(document().sessions.first?.approval == nil, "迟到旧事件不能复活审批")
        projection.apply(event("approvalRequested", ["approvalID": .string("问题"), "detail": .object([
            "question": .object(["question": .string("不得发布的问题正文"), "options": .array([
                .object(["label": .string("甲")]), .object(["label": .string("乙")])]), "multiple": .bool(false)])])]), task: task, terminal: false)
        precondition(document().sessions.first?.status == "question")
        let encoded = String(decoding: try JSONEncoder().encode(document()), as: UTF8.self)
        precondition(!encoded.contains("不得发布") && !encoded.contains("arguments") && !encoded.contains("ownerVerified"), "只保留短状态与原 ID")
        projection.apply(event("finished"), task: task, terminal: false)
        precondition(document().activeWorkCount == 0 && document().sessions.first?.working == false &&
                     document().sessions.first?.approval == nil && document().sessions.first?.completedAt != nil,
                     "轮次结束立即清除工作和审批，只保留短期完成展示")
        precondition(document(after: 5).sessions.isEmpty, "完成展示不续租，四秒后必须消失")
        projection.apply(event("approvalRequested", ["approvalID": .string("轮次后的旧请求")]), task: task, terminal: false)
        precondition(document().activeWorkCount == 0 && document().sessions.first?.approval == nil &&
                     document().sessions.first?.status == "idle", "迟到审批不能唤醒已完成轮次或替换完成展示")
        projection.apply(event("compactionStarted"), task: task, terminal: false)
        precondition(document().sessions.first?.status == "compacting", "独立压缩也按真实工作计数")
        projection.apply(event(TaskEvent.stateKind, ["state": .string("failed")]), task: task, terminal: true)
        precondition(document().activeWorkCount == 0 && document().sessions.first?.status == "failed" &&
                     document().sessions.first?.approval == nil, "任务失败保留短状态，但不保留工作或审批")
        precondition(document(after: 31).sessions.isEmpty, "失败状态不续租，三十秒后必须消失")
        projection.apply(event("prompt"), task: task, terminal: false)
        precondition(document().activeWorkCount == 0 && document().sessions.first?.status == "failed" &&
                     document().sessions.first?.approval == nil, "终止任务不能被迟到事件重新激活")
        let replacement = TaskID.make()
        projection.created(replacement, kind: .agent, session: session)
        projection.apply(event("prompt"), task: replacement, terminal: false)
        projection.created(TaskID.make(), kind: .build, session: UUID().uuidString)
        precondition(document().activeWorkCount == 1, "非会话任务不伪装成可回跳会话")
        var restarted = PetHUDTaskProjection()
        restarted.created(replacement, kind: .agent, session: session)
        restarted.apply(event("approvalRequested", ["approvalID": .string("重启旧请求"), "historical": .bool(true)]), task: replacement, terminal: false)
        precondition(restarted.document(epoch: UUID().uuidString, sequence: 1, observedAt: 1).sessions.isEmpty)
        for _ in 0 ..< 30 {
            let next = TaskID.make()
            projection.created(next, kind: .agent, session: UUID().uuidString)
            projection.metadata(next, title: String(repeating: "🙂", count: 300) + "\u{0}", project: "项目\n名称")
            projection.apply(event("prompt"), task: next, terminal: false)
        }
        let bounded = document()
        precondition(bounded.activeWorkCount == 31 && bounded.sessions.count == 24, "任务数不被菜单上限截断")
        precondition(bounded.sessions.allSatisfy { $0.title.utf16.count <= 160 && !$0.title.contains("\u{0}") })
        print("后台桌宠投影回归通过：新事件、原 ID、乱序、历史隔离、审批解决、问题、终止与有界菜单。")
    }
}
