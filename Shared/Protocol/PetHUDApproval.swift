import ApelinCore
import ApelinProtocol
import Foundation

/// 只在后台内存中保存真实审批事件；不编码到 HUD，也不代替账本或 worker 的最终校验。
/// 后续接入方须从当前 TaskRegistry／AgentSessionTable 重新取得 binding，不能用 HUD 回传值构造。
struct PetHUDApprovalBinding: Equatable, Sendable {
    let taskID: TaskID
    let sessionID: String
    let approvalID: String
    let requestSequence: UInt64
    let payload: JSONValue
    let requiresRoot: Bool
    let allowsSessionScope: Bool
    let question: AgentQuestion?

    init?(taskID: TaskID, sessionID: String, event: TaskEvent) {
        guard UUID(uuidString: taskID.rawValue) != nil, UUID(uuidString: sessionID) != nil,
              event.kind == "approvalRequested", event.seq.rawValue > 0,
              let payload = event.payload, payload["historical"] == nil || payload["historical"] == .bool(false),
              let approvalID = payload["approvalID"]?.stringValue,
              Self.validText(approvalID, maximum: 128), !approvalID.isEmpty,
              let toolCallID = payload["toolCallID"]?.stringValue,
              Self.validText(toolCallID, maximum: 128), !toolCallID.isEmpty,
              let tool = payload["tool"]?.stringValue, Self.validText(tool, maximum: 128), !tool.isEmpty,
              let fingerprint = payload["fingerprint"]?.stringValue,
              Self.validText(fingerprint, maximum: 256), !fingerprint.isEmpty,
              let allowsSessionScope = payload["allowsSessionScope"]?.boolValue,
              let encoded = try? JSONCoding.encode(payload), encoded.count <= 65_536
        else { return nil }
        let root = payload["detail"]?[RunCodeApproval.rootCommandDetail] != nil
        let question: AgentQuestion?
        if let value = payload["detail"]?[AgentQuestionRules.detailKey] {
            guard !root, !allowsSessionScope, let decoded = try? value.decode(AgentQuestion.self),
                  Self.validQuestion(decoded) else { return nil }
            question = decoded
        } else {
            question = nil
        }
        self.taskID = taskID
        self.sessionID = sessionID
        self.approvalID = approvalID
        requestSequence = event.seq.rawValue
        self.payload = payload
        requiresRoot = root
        self.allowsSessionScope = allowsSessionScope && !root
        self.question = question
    }

    private static func validText(_ text: String, maximum: Int) -> Bool {
        text.count <= maximum && !text.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    private static func validQuestion(_ question: AgentQuestion) -> Bool {
        !question.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            validText(question.question, maximum: AgentQuestionRules.maximumQuestionLength) &&
            (AgentQuestionRules.minimumOptions ... AgentQuestionRules.maximumOptions).contains(question.options.count) &&
            Set(question.options.map(\.label)).count == question.options.count &&
            question.options.allSatisfy {
                !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                    validText($0.label, maximum: AgentQuestionRules.maximumLabelLength) &&
                    ($0.detail.map { validText($0, maximum: AgentQuestionRules.maximumDetailLength) } ?? true)
            }
    }

    /// 一次性卡片仅复制上游面板需要的字段；完整原事件不会发送给 HUD。
    func card(actionID: UUID, expiresAt: TimeInterval) -> PetHUDMirrorApprovalCard {
        let rawTool = payload["tool"]?.stringValue ?? ""
        let tool = AgentToolName.canonical(rawTool)?.rawValue ?? rawTool
        let title: String
        if question != nil { title = "问题" }
        else if requiresRoot { title = "Root 审批" }
        else if payload["detail"]?["forcePush"] != nil { title = "强制推送到远程" }
        else if let value = payload["detail"]?[AgentRunModeRules.detailKey],
                let request = try? value.decode(AgentRunModeRequest.self) {
            title = request.mode == .build ? "切换到构建模式" : "切换到计划模式"
        } else { title = payload["title"]?.stringValue ?? (tool.isEmpty ? "需要审批" : tool) }
        let reason = payload["reason"]?.stringValue ?? ""
        let command = Self.command(payload["detail"]?[RunCodeApproval.rootCommandDetail]) ??
            Self.command(payload["detail"]?["command"])
        let raw = question?.question ?? command ?? (reason.isEmpty ? tool : reason)
        let compact = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let detail = compact.count > 220 ? String(compact.prefix(219)) + "…" : compact
        return PetHUDMirrorApprovalCard(actionID: actionID.uuidString, sessionID: sessionID,
            approvalID: approvalID, tool: String(tool.prefix(128)), title: String(title.prefix(160)),
            detail: detail, allowsSessionScope: allowsSessionScope, requiresRoot: requiresRoot,
            questionText: question?.question, options: question?.options.map { .init(label: $0.label, detail: $0.detail) } ?? [],
            multiple: question?.multiple ?? false, expiresAt: expiresAt)
    }

    private static func command(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        if let text = value.stringValue, !text.isEmpty { return text }
        if case let .array(items) = value {
            let text = items.compactMap(\.stringValue).joined(separator: " ")
            return text.isEmpty ? nil : text
        }
        if let text = value["command"]?.stringValue, !text.isEmpty { return text }
        if let argv = value["argv"] { return command(argv) }
        return nil
    }

    /// mask 只指向本次冻结问题的原始选项顺序，不接受标签、自由文本或 ownerVerified。
    func request(decision: PetHUDApprovalDecision, optionMask: UInt32) -> AgentApproveRequest? {
        switch decision {
        case .deny:
            guard optionMask == 0 else { return nil }
            return AgentApproveRequest(sessionID: sessionID, approvalID: approvalID, decision: .deny)
        case .allowOnce, .allowSession:
            guard optionMask == 0, question == nil, !requiresRoot,
                  decision != .allowSession || allowsSessionScope else { return nil }
            return AgentApproveRequest(sessionID: sessionID, approvalID: approvalID, decision: .approve,
                                       scope: decision == .allowSession ? .session : .once)
        case .answer:
            guard let question, optionMask > 0, optionMask < 16,
                  optionMask >> question.options.count == 0 else { return nil }
            let selected = question.options.enumerated().compactMap { index, option in
                optionMask & (1 << index) != 0 ? option.label : nil
            }
            let answer = AgentQuestionAnswer(selected: selected)
            guard AgentQuestionRules.accepts(answer, for: question) else { return nil }
            return AgentApproveRequest(sessionID: sessionID, approvalID: approvalID, decision: .approve,
                                       scope: .once, answer: answer)
        }
    }
}

/// 与 C 通道共用固定数值；零、未知值与额外位均非法。
enum PetHUDApprovalDecision: UInt32, Sendable {
    case deny = 1
    case allowOnce = 2
    case allowSession = 3
    case answer = 4
}

/// 真实动作目录中的一次性批准条目。模型不取证、不联网、不修改账本，也不自动执行。
/// 完整内核取证仍由调用方完成；这里额外锁住已核验的 HUD 角色、代次、配置和硬到期时刻。
struct PetHUDApprovalTicket: Sendable {
    let id: UUID
    let epoch: UUID
    let generation: UUID
    let hud: AppProcessIdentity
    let issuedAt: TimeInterval
    let expiresAt: TimeInterval
    let binding: PetHUDApprovalBinding
    private(set) var consumed = false

    init?(id: UUID, epoch: UUID, generation: UUID, hud: AppProcessIdentity,
          issuedAt: TimeInterval, expiresAt: TimeInterval, binding: PetHUDApprovalBinding) {
        guard case .petHUD(interactive: true, instance: _) = hud.role,
              issuedAt.isFinite, expiresAt.isFinite, issuedAt >= 0,
              expiresAt > issuedAt, expiresAt - issuedAt <= 4 else { return nil }
        self.id = id
        self.epoch = epoch
        self.generation = generation
        self.hud = hud
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.binding = binding
    }

    /// 一次到达即消费，再作当前状态与答案校验；任何失败、超时和丢失应答都不能重放。
    /// 当前 binding 为 nil 表示审批已解决、任务已结束或当前任务／事件不能重新核实。
    mutating func consume(id: UUID, epoch: UUID, generation: UUID, hud: AppProcessIdentity,
                          now: TimeInterval, current: PetHUDApprovalBinding?,
                          decision: PetHUDApprovalDecision, optionMask: UInt32) -> AgentApproveRequest? {
        guard !consumed else { return nil }
        consumed = true
        guard id == self.id, epoch == self.epoch, generation == self.generation, hud == self.hud,
              now.isFinite, now >= issuedAt, now < expiresAt, current == binding else { return nil }
        return binding.request(decision: decision, optionMask: optionMask)
    }
}
