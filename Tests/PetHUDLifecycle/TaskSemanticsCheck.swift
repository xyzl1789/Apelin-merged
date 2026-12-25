import ApelinCore
import ApelinProtocol
import Foundation

/// 直接调用生产后台投影；需具备项目 Swift 工具链的环境执行，不把解析当作行为通过。
@main
enum PetHUDTaskSemanticsCheck {
    static func main() throws {
        checkRestoredTitles()
        var projection = PetHUDTaskProjection()
        let session = UUID().uuidString, task = TaskID.make(), epoch = UUID().uuidString
        var seq: UInt64 = 0
        func event(_ kind: String, _ values: [String: JSONValue] = [:]) -> TaskEvent {
            seq += 1
            return TaskEvent(seq: EventSeq(seq), kind: kind, time: Date(), payload: .object(values))
        }
        func document(offset: Double = 0) -> PetHUDMirrorDocument {
            projection.document(epoch: epoch, sequence: seq + 1, observedAt: ProcessInfo.processInfo.systemUptime + offset)
        }
        projection.created(task, kind: .agent, session: session)
        projection.apply(event("prompt", ["historical": .bool(true)]), task: task, terminal: false)
        projection.apply(event("finished", ["reason": .string("failed"), "historical": .bool(true)]), task: task, terminal: false)
        precondition(document().sessions.isEmpty, "冷历史不能制造终态高亮")
        projection.apply(event("prompt", ["text": .string("不得外传正文")]), task: task, terminal: false)
        projection.apply(event("text", ["text": .string("不得外传回复")]), task: task, terminal: false)
        let streaming = document().sessions
        projection.apply(event("text", ["text": .string("后续流文本")]), task: task, terminal: false)
        precondition(document().sessions == streaming, "同阶段流更新不产生相同展示的重复镜像")
        projection.apply(event("toolCall", ["id": .string("一"), "tool": .string("file_read"), "arguments": .string("不得外传参数")]), task: task, terminal: false)
        let singleTool = document().sessions
        precondition(singleTool.first?.status == "tool" && singleTool.first?.runningTools == 1)
        projection.apply(event("toolCall", ["id": .string("一"), "tool": .string("file_write")]), task: task, terminal: false)
        precondition(document().sessions == singleTool, "重复编号不改变工具计数和显示状态")
        let reading = String(decoding: try JSONEncoder().encode(document()), as: UTF8.self)
        precondition(!reading.contains("file_read") && !reading.contains("file_write") && !reading.contains("不得外传"))
        precondition(!reading.contains("\"prop\":"), "新镜像不携带外挂道具")
        projection.apply(event("toolCall", ["id": .string("二")]), task: task, terminal: false)
        precondition(document().sessions.first?.status == "tool")
        precondition(document().sessions.first?.runningTools == 2 && document().sessions.first?.summary == "正在执行 2 个工具")
        projection.apply(event("toolResult", ["id": .string("未存在")]), task: task, terminal: false)
        precondition(document().sessions.first?.runningTools == 2, "未知工具结果不能移除别的工具")
        projection.apply(event("toolResult", ["id": .string("二")]), task: task, terminal: false)
        precondition(document().sessions.first?.runningTools == 1 && document().sessions.first?.summary == "正在执行工具", "并行收束后恢复单工具状态")
        projection.apply(event("approvalRequested", ["approvalID": .string("确认"), "detail": .object([RunCodeApproval.rootCommandDetail: .string("不得外传命令")])]), task: task, terminal: false)
        precondition(document().sessions.first?.status == "approval" && document().sessions.first?.approval?.id == "确认", "待审批优先于工作状态")
        projection.apply(event("approvalResolved", ["approvalID": .string("确认")]), task: task, terminal: false)
        precondition(document().sessions.first?.status == "tool" && document().sessions.first?.runningTools == 1, "审批结束后恢复工具状态")
        projection.apply(event("approvalRequested", ["approvalID": .string("确认")]), task: task, terminal: false)
        precondition(document().sessions.first?.approval == nil, "同一审批已解决后的新seq重放也不能复活")
        projection.apply(event("waitingForNetwork"), task: task, terminal: false)
        precondition(document().sessions.first?.summary == "正在等待网络")
        projection.apply(event("error", ["message": .string("不得外传供应商错误")]), task: task, terminal: false)
        precondition(document().sessions.first?.status == "retrying" && document().activeWorkCount == 1, "可恢复错误不是失败终态")
        projection.apply(event("finished", ["reason": .string("failed")]), task: task, terminal: false)
        var value = document()
        precondition(value.activeWorkCount == 0 && value.sessions.first?.status == "failed" && value.sessions.first?.approval == nil)
        precondition(value.sessions.first?.completedAt == nil, "失败不能播放成功庆祝")
        projection.apply(event("approvalRequested", ["approvalID": .string("迟到")]), task: task, terminal: false)
        precondition(document().sessions == value.sessions, "非活动轮次的残包不能改变失败快照或到期时间")
        precondition(document(offset: 31).sessions.isEmpty, "失败只保留30秒")
        projection.apply(event("prompt"), task: task, terminal: false)
        projection.apply(event("finished"), task: task, terminal: false)
        value = document()
        precondition(value.activeWorkCount == 0 && value.sessions.first?.completedAt != nil)
        precondition(document(offset: 5).sessions.isEmpty, "完成只保留4秒")
        projection.apply(event(TaskEvent.stateKind, ["state": .string("succeeded")]), task: task, terminal: true)
        let ended = document().sessions
        projection.apply(event("prompt"), task: task, terminal: false)
        precondition(document().sessions == ended && document().activeWorkCount == 0, "已结束taskID的prompt不能复活任务")
        let next = TaskID.make()
        projection.created(next, kind: .agent, session: session)
        projection.apply(event("prompt"), task: next, terminal: false)
        projection.apply(event(TaskEvent.stateKind, ["state": .string("interrupted")]), task: next, terminal: true)
        precondition(document().sessions.first?.summary == "任务已中断，请回会话检查")
        let encoded = String(decoding: try JSONEncoder().encode(document()), as: UTF8.self)
        precondition(!encoded.contains("不得外传") && !encoded.contains("arguments") && !encoded.contains("ownerVerified"))
        print("桌宠后台任务安全摘要、终态、重放与镜像去重回归通过。")
    }

    private static func checkRestoredTitles() {
        let suppliedTitles: [String?] = [nil, "当前会话名称", "  \n  "]
        for suppliedTitle in suppliedTitles {
            var projection = PetHUDTaskProjection()
            let task = TaskID.make(), session = UUID().uuidString
            let epoch = UUID().uuidString
            var sequence: UInt64 = 0
            func apply(_ kind: String, _ values: [String: JSONValue]) {
                sequence += 1
                projection.apply(TaskEvent(seq: EventSeq(sequence), kind: kind, time: Date(), payload: .object(values)),
                                 task: task, terminal: false)
            }
            func document() -> PetHUDMirrorDocument {
                projection.document(epoch: epoch, sequence: sequence + 1, observedAt: ProcessInfo.processInfo.systemUptime)
            }
            projection.created(task, kind: .agent, session: session)
            projection.metadata(task, title: suppliedTitle, project: "标题回归项目")
            apply("title", ["text": .string("历史旧名称"), "historical": .bool(true)])
            apply("title", ["text": .string("历史最终名称"), "historical": .bool(true)])
            apply("prompt", ["historical": .bool(true)])
            apply("approvalRequested", ["approvalID": .string("历史审批"), "historical": .bool(true)])
            precondition(document().activeWorkCount == 0 && document().sessions.isEmpty,
                         "恢复历史标题不能唤醒历史任务、审批或终态")
            apply("prompt", [:])
            var item = document().sessions.first
            let expected = suppliedTitle == "当前会话名称" ? "当前会话名称" : "历史最终名称"
            precondition(item?.title == expected && item?.project == "标题回归项目",
                         "有当前名称时不被历史覆盖；缺少名称时恢复最后历史标题")
            precondition(item?.approval == nil && item?.working == true)
            apply("title", ["text": .string("本轮新名称")])
            item = document().sessions.first
            precondition(item?.title == "本轮新名称", "本轮真实标题事件仍能更新名称")
        }
    }
}
