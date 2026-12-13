import ApelinCore
import ApelinProtocol
import Foundation

/// 调用真实生产模型；不接宿主、不读取会话文件、不修改授权。须在可运行 Swift 的环境执行。
@main
enum PetHUDApprovalCheck {
    static func main() throws {
        let task = TaskID.make(), session = UUID().uuidString
        func event(root: Bool = false, question: AgentQuestion? = nil, scope: Bool = false,
                   sequence: UInt64 = 10, change: [String: JSONValue] = [:]) throws -> TaskEvent {
            var values: [String: JSONValue] = [
                "approvalID": .string("本轮确认"), "toolCallID": .string("工具调用一"),
                "tool": .string("shell_run"), "fingerprint": .string("冻结摘要"),
                "allowsSessionScope": .bool(scope), "arguments": .string("绑定原参数"),
                "workingDirectory": .string("."), "projectID": .string("本项目"),
            ]
            if root { values["detail"] = .object([RunCodeApproval.rootCommandDetail: .object([:])]) }
            if let question { values["detail"] = .object([AgentQuestionRules.detailKey: try JSONValue(encoding: question)]) }
            values.merge(change) { _, changed in changed }
            return TaskEvent(seq: EventSeq(sequence), kind: "approvalRequested", time: Date(), payload: .object(values))
        }
        func binding(root: Bool = false, question: AgentQuestion? = nil, scope: Bool = false,
                     sequence: UInt64 = 10, change: [String: JSONValue] = [:]) throws -> PetHUDApprovalBinding {
            guard let value = PetHUDApprovalBinding(taskID: task, sessionID: session,
                event: try event(root: root, question: question, scope: scope, sequence: sequence, change: change))
            else { preconditionFailure("合法原事件应建立绑定") }
            return value
        }
        let once = try binding(), scoped = try binding(scope: true), root = try binding(root: true)
        precondition(once.request(decision: .allowOnce, optionMask: 0)?.scope == .once)
        precondition(once.request(decision: .allowSession, optionMask: 0) == nil)
        precondition(scoped.request(decision: .allowSession, optionMask: 0)?.scope == .session)
        precondition(root.request(decision: .allowOnce, optionMask: 0) == nil)
        precondition(root.request(decision: .allowSession, optionMask: 0) == nil)
        precondition(root.request(decision: .deny, optionMask: 0)?.decision == .deny)
        for item in [once, scoped, root] {
            precondition(item.request(decision: .deny, optionMask: 1) == nil)
            precondition(item.request(decision: .allowOnce, optionMask: 1) == nil)
            precondition(item.request(decision: .answer, optionMask: 1) == nil)
        }
        let options = [AgentQuestion.Option(label: "甲"), .init(label: "乙", detail: "第二项"),
                       .init(label: "丙"), .init(label: "丁")]
        let single = try binding(question: AgentQuestion(question: "选择一项？", options: options))
        let multi = try binding(question: AgentQuestion(question: "选择多项？", options: options, multiple: true))
        precondition(single.request(decision: .allowOnce, optionMask: 0) == nil)
        precondition(single.request(decision: .allowSession, optionMask: 0) == nil)
        for mask in UInt32(0) ... 31 {
            let answer = multi.request(decision: .answer, optionMask: mask)
            precondition((answer != nil) == (mask > 0 && mask < 16), "只允许原问题四位掩码")
            let one = single.request(decision: .answer, optionMask: mask)
            precondition((one != nil) == (mask > 0 && mask < 16 && mask.nonzeroBitCount == 1))
            if let answer {
                precondition(answer.answer?.selected == options.enumerated().compactMap {
                    mask & (1 << $0.offset) != 0 ? $0.element.label : nil
                }, "答案按原选项顺序还原，不能按点击顺序或传入文本")
                precondition(answer.ownerVerified == nil && answer.answer?.other == nil && answer.scope == .once)
            }
        }
        let two = try binding(question: AgentQuestion(question: "仅两项？", options: Array(options.prefix(2))))
        precondition(two.request(decision: .answer, optionMask: 4) == nil, "掩码不能超出原问题项数")
        for change: [String: JSONValue] in [
            ["historical": .bool(true)], ["historical": .string("false")], ["allowsSessionScope": .number(1)],
            ["toolCallID": .string("")], ["fingerprint": .string("")], ["approvalID": .string("x\u{0}")],
            ["arguments": .string(String(repeating: "a", count: 65_537))],
        ] {
            let invalid = try event(change: change)
            precondition(PetHUDApprovalBinding(taskID: task, sessionID: session, event: invalid) == nil)
        }
        let zeroSequence = try event(sequence: 0)
        precondition(PetHUDApprovalBinding(taskID: task, sessionID: session, event: zeroSequence) == nil)
        for question in [
            AgentQuestion(question: "", options: options),
            AgentQuestion(question: "重复？", options: [.init(label: "甲"), .init(label: "甲")]),
            AgentQuestion(question: "超量？", options: options + [.init(label: "戊")]),
            AgentQuestion(question: "缺项？", options: [.init(label: "甲")]),
        ] {
            let invalid = try event(question: question)
            precondition(PetHUDApprovalBinding(taskID: task, sessionID: session, event: invalid) == nil)
        }
        let hud = AppProcessIdentity(pid: 5010, startedAtSeconds: 20, startedAtMicroseconds: 1,
                                    role: .petHUD(interactive: true, instance: UUID()))!
        let epoch = UUID(), generation = UUID(), id = UUID()
        func ticket() -> PetHUDApprovalTicket {
            PetHUDApprovalTicket(id: id, epoch: epoch, generation: generation, hud: hud,
                                 issuedAt: 100, expiresAt: 103.5, binding: once)!
        }
        var valid = ticket()
        let approved = valid.consume(id: id, epoch: epoch, generation: generation, hud: hud,
                                     now: 101, current: once, decision: .allowOnce, optionMask: 0)
        precondition(approved?.sessionID == session && approved?.approvalID == once.approvalID)
        precondition(approved?.ownerVerified == nil && valid.consumed)
        precondition(valid.consume(id: id, epoch: epoch, generation: generation, hud: hud,
                                  now: 101, current: once, decision: .deny, optionMask: 0) == nil)
        let reusedPID = AppProcessIdentity(pid: hud.pid, startedAtSeconds: 21, startedAtMicroseconds: 1, role: hud.role)!
        let newInstance = AppProcessIdentity(pid: hud.pid, startedAtSeconds: 20, startedAtMicroseconds: 1,
                                            role: .petHUD(interactive: true, instance: UUID()))!
        let altered = try binding(change: ["arguments": .string("后改参数")])
        let changedSequence = try binding(sequence: 11)
        let foreignTask = PetHUDApprovalBinding(taskID: TaskID.make(), sessionID: session, event: try event())!
        let foreignSession = PetHUDApprovalBinding(taskID: task, sessionID: UUID().uuidString, event: try event())!
        for (clickID, clickEpoch, clickGeneration, peer, now, current) in [
            (UUID(), epoch, generation, hud, 101.0, Optional(once)),
            (id, UUID(), generation, hud, 101.0, Optional(once)),
            (id, epoch, UUID(), hud, 101.0, Optional(once)),
            (id, epoch, generation, reusedPID, 101.0, Optional(once)),
            (id, epoch, generation, newInstance, 101.0, Optional(once)),
            (id, epoch, generation, hud, 99.0, Optional(once)),
            (id, epoch, generation, hud, 103.5, Optional(once)),
            (id, epoch, generation, hud, Double.nan, Optional(once)),
            (id, epoch, generation, hud, 101.0, Optional(altered)),
            (id, epoch, generation, hud, 101.0, Optional(changedSequence)),
            (id, epoch, generation, hud, 101.0, Optional(foreignTask)),
            (id, epoch, generation, hud, 101.0, Optional(foreignSession)),
            (id, epoch, generation, hud, 101.0, nil),
        ] {
            var value = ticket()
            precondition(value.consume(id: clickID, epoch: clickEpoch, generation: clickGeneration, hud: peer,
                                       now: now, current: current, decision: .allowOnce, optionMask: 0) == nil)
            precondition(value.consumed, "拒绝也先消费，不能修正后重放")
            precondition(value.consume(id: id, epoch: epoch, generation: generation, hud: hud,
                                       now: 101, current: once, decision: .allowOnce, optionMask: 0) == nil)
        }
        print("桌宠审批纯模型通过：原请求绑定、root 禁止放行、作用域、单选多选、越界答案及一次性消费。")
    }
}
