import ApelinProtocol
import Foundation

/// A conversation row or an ordered entry in its summary's trace.
struct ChatMessage: Identifiable, Hashable {
    enum Role: Hashable {
        case user
        case assistant
        case thinking(seconds: Int?, tools: Int)
        case tool
        case approval(ApprovalDecision?)
        /// Where the reader's Compact… compacted the conversation; the
        /// row's text is the summary it goes on from, empty for a session
        /// that did not keep it.
        case compaction
        /// The header of a turn (`ChatTurnHeaderRow`): the run's state, said
        /// once for the whole turn rather than by each stretch inside it.
        /// `seconds` is how long the turn took, once it has ended.
        case turn(running: Bool, seconds: Int?)
        /// 仅在列表投影时生成，不属于回复、搜索或可操作的过程步骤。
        case taskStatus

        var isActivity: Bool {
            switch self {
            case .thinking, .tool: true
            default: false
            }
        }

        var isApproval: Bool {
            if case .approval = self {
                return true
            }
            return false
        }

        var needsApproval: Bool {
            if case .approval(nil) = self {
                return true
            }
            return false
        }

        var isThinking: Bool {
            if case .thinking(nil, _) = self {
                return true
            }
            return false
        }
    }

    var id: UUID
    var role: Role
    var text: String
    var detail = ""
    /// A tool row's call, by the name the model used (`AgentToolName`): which
    /// tool it is, for the symbol its line is drawn with.
    var tool: String?
    var trace: [ChatMessage] = []
    var attachments: [ComposerAttachment]
    /// 首次展示只保存描述，文件读完才交给相册或卡片。
    var historyFiles: [AgentAttachment] = []
    /// 仅供本次预览解析同批交付的相对资源，不写入附件存储或交给网页。
    var previewPaths: [UUID: String] = [:]
    /// 末尾交付区接管了哪些正文行的链接；仅存在于显示投影。
    var deliveryReplyIDs: Set<UUID> = []
    /// 交付区与收尾提示共享的轻量定位信息，不保存文件内容或写回消息历史。
    struct DeliveryLocation: Hashable {
        let promptID: UUID
        let filesID: UUID

        var link: String { "apelin-delivery://files/\(promptID.uuidString)/\(filesID.uuidString)" }
    }
    var deliveryLocation: DeliveryLocation?
    /// 显示时移除了已转成附件的引用，历史操作仍须用原始回复校验。
    var originalReply: String?
    /// 只在列表的可见投影上赋值，原转录、复制、编辑与历史校验仍使用原文。
    var searchBody: ChatSearchResults.Highlight?
    /// 本轮交付文件的尾行，统一显示文件卡片、图片预览和构建产物入口。
    var isGeneratedFiles = false
    /// 构建产物的目标（如 rootless 或 roothide），用于同一回合只保留该目标最后生成的链接。
    var generatedFilesTarget: String?
    /// A user message sent during a run that the run has not taken yet.
    var isQueued = false
    /// The requested delivery of durable input: queue or steer.
    var queueDelivery: String?
    /// A user message another conversation's agent sent: the line shown
    /// over the bubble naming that conversation.
    var sender: String?
    /// The message came from another conversation's agent, or is the host's
    /// report about one. It is shown as one quiet row that opens its text,
    /// not as a bubble of the reader's own.
    var isCooperating = false
    /// Only the currently running summary names the message it is processing.
    /// A queued message must not replace this until the model takes it.
    var processingSource: String?
    /// A tool row's call, and on a running summary its newest call, for the
    /// line under the summary.
    var banner: ToolCallBanner?
    /// A tool row whose result has not come back yet.
    var awaitsResult = false
    /// On the running summary, a model request that failed is being made
    /// again (the session's `reconnecting`) and nothing has come of it yet.
    var isReconnecting = false
    /// An error row's failure, said once with a title and what to do about it.
    var failure: ChatFailure?
    /// 单独显示，历史回放不产生新的插件调用。
    var pluginCard: PluginChatCard?
    /// What a run is doing about a failed request: waiting for a route, or
    /// making the request again.
    enum Recovery: Hashable {
        case waitingForNetwork
        case reconnecting
    }
    var recovery: Recovery?

    /// On the turn's latest summary while the run goes, the output tokens
    /// the run has received so far (the session's `received`); nil before
    /// the first count, once the run has ended, and for a session older
    /// than the count.
    var receivedTokens: Int?
    /// The summary's count belongs to a reply the run is writing after it:
    /// the figure settles in half a second, not five (`TokenClimb`).
    var receivedSettles = false
    /// An approval of a command that runs as root (`ApprovalCardText`):
    /// the card says so, and Approve checks the device owner first.
    var runsAsRoot = false
    /// 仅用于等待图标，不影响卡片的提交、解决或重放。
    var requestedAt: Date?
    var approvalSections: [ApprovalCardText.Section] = []
    /// An approval whose card offers a note field: a run mode switch, where
    /// what the reader adds goes to the agent with their answer
    /// (`AgentApproveRequest.note`).
    var allowsNote = false
    /// An approval that is a question the agent asked
    /// (`apelin_question_ask`): the card offers its options instead of
    /// Approve and Deny, and the decision sends the answer.
    var question: AgentQuestion?
    /// When the reader sent it: a user message's, for the line under it.
    var sentAt: Date?
    /// Text the model wrote (`text`, `message`), not an error or a tool's
    /// images: the rows a reply's menu acts on.
    var isReply = false
    /// The message whose turn this row is in, by its own id: a user
    /// message's, and a reply's. Nil for a message without one (another
    /// conversation's), which the history's changes cannot name.
    var turnMessageID: UUID?
    /// A user message whose run saved the code first: Checkpoint & Rewind
    /// can put it back.
    var hasCheckpoint = false
    /// On a turn's last reply: what the turn cost and how long it took.
    var turnStats: ChatTurnStats?
    /// 真正的提问和回合外的压缩分开输出；引导补充、审批和其他会话的插话不是边界。
    var startsOutput = false
    /// 转录时只挂在本轮提问上；绘制时交给折叠范围以外的独立状态行。
    var taskSummary: ChatTaskDisplay.Snapshot?
    /// The conversation's newest reply, while no run goes: Copy and More
    /// under it.
    var offersActions = false
    /// A reply the reader deleted (`replyDeleted`): left out of the rows
    /// shown.
    var isRemoved = false
    /// A summary a folded turn draws for its whole process: the row shows its
    /// line and the call it is on, and none of the steps under them — they are
    /// what opening the turn's header is for.
    var foldsProcessSteps = false
    /// Adjacent process segments share one boundary inset, not two.
    var activityJoinsPrevious = false
    /// On a running turn's header, folded or expanded: the output tokens
    /// received so far, and whether the run is writing a reply so the count
    /// settles sooner (`receivedSettles`).
    var headerReceivedTokens: Int?
    var headerReceivedSettles = false

    /// What a summary's title line says: a stretch still going names the run
    /// and what it waits on, a finished one names what it did. aimini titles
    /// a group of calls the same way, and no stretch calls itself finished
    /// while the turn still works — one turn is not two processes, one
    /// finished and one running, with a reply between them.
    var activityTitle: String {
        guard case let .thinking(seconds, _) = role else { return text }
        // An unfinished summary counts only the calls still running; between
        // them the model is at work again, so it reads "Thinking…", or
        // "Waiting for Network…" while a failed request waits for a route,
        // or "Reconnecting…" while one is made again.
        guard let seconds else {
            switch recovery {
            case .waitingForNetwork: return String(localized: "Waiting for Network…")
            case .reconnecting: return String(localized: "Reconnecting…")
            case nil: break
            }
            let running = runningTools
            guard running > 0 else { return String(localized: "Thinking…") }
            return running == 1
                ? String(localized: "Executing tool…")
                : String(localized: "Executing \(running) tools…")
        }
        // A finished stretch says nothing of its own: what it thought and
        // called is in its steps, and a count of them reads better there than
        // over them.
        return ""
    }

    /// What a stretch of a run did, in aimini's words: "Thought for 3
    /// seconds and called 2 tools", and the shorter forms of it. A turn's
    /// header says the same of the whole turn while it runs.
    static func workTitle(seconds: Int, tools: Int) -> String {
        if seconds <= 0 {
            guard tools > 0 else { return "" }
            return tools == 1 ? String(localized: "Called 1 tool") : String(localized: "Called \(tools) tools")
        }
        if tools <= 0 {
            return seconds == 1
                ? String(localized: "Thought for 1 second")
                : String(localized: "Thought for \(seconds) seconds")
        }
        if seconds == 1 {
            return tools == 1
                ? String(localized: "Thought for 1 second and called 1 tool")
                : String(localized: "Thought for 1 second and called \(tools) tools")
        }
        return tools == 1
            ? String(localized: "Thought for \(seconds) seconds and called 1 tool")
            : String(localized: "Thought for \(seconds) seconds and called \(tools) tools")
    }

    /// The calls this summary's trace is still waiting on.
    private var runningTools: Int {
        trace.count(where: { $0.role == .tool && $0.awaitsResult })
    }

    var approvalTitle: String {
        text.components(separatedBy: "\n\n").first ?? ""
    }

    var approvalDetail: String {
        text.components(separatedBy: "\n\n").dropFirst().joined(separator: "\n\n")
    }

    init(id: UUID = UUID(), role: Role, text: String, attachments: [ComposerAttachment] = []) {
        self.id = id
        self.role = role
        self.text = text
        self.attachments = attachments
    }
}

/// The identity and content a step draws. Strings are copy-on-write; keeping
/// them here distinguishes equal-length edits and different line wrapping.
/// A byte count alone let unrelated steps reuse each other's measured height.
struct ChatMessageShape: Hashable {
    let id: UUID
    let role: ChatMessage.Role
    let text: String
    let detail: String
    let tool: String?
    let banner: ToolCallBanner?
    let awaitsResult: Bool

    init(_ message: ChatMessage) {
        id = message.id
        role = message.role
        text = message.text
        detail = message.detail
        tool = message.tool
        banner = message.banner
        awaitsResult = message.awaitsResult
    }
}

/// 每个步骤独立缓存测高结果；超过容量时只淘汰最近最少使用的条目。
struct ChatStepHeights<Stamp: Equatable> {
    private struct Entry {
        var stamp: Stamp
        var height: CGFloat
        var lastUsed: UInt64
    }

    private let capacity: Int
    private var clock: UInt64 = 0
    private var entries: [UUID: Entry] = [:]

    init(capacity: Int = 1024) {
        self.capacity = max(0, capacity)
    }

    var count: Int { entries.count }
    private(set) var evictionCount: UInt64 = 0

    func contains(_ id: UUID, stamp: Stamp) -> Bool {
        entries[id]?.stamp == stamp
    }

    mutating func height(for id: UUID, stamp: Stamp, measure: () -> CGFloat) -> CGFloat {
        clock &+= 1
        if var entry = entries[id], entry.stamp == stamp {
            entry.lastUsed = clock
            entries[id] = entry
            return entry.height
        }
        let height = measure()
        guard capacity > 0 else { return height }
        if entries[id] == nil, entries.count >= capacity,
           let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key
        {
            entries.removeValue(forKey: oldest)
            evictionCount &+= 1
        }
        entries[id] = Entry(stamp: stamp, height: height, lastUsed: clock)
        return height
    }

    mutating func forget() {
        entries.removeAll(keepingCapacity: true)
        clock = 0
    }
}

/// 只有连续少量行内容变化时才走单行更新；增删或移动仍走完整 diff。
enum ChatRowDelta {
    static func changed(_ shown: [ChatMessage], _ next: [ChatMessage], limit: Int = 4) -> [Int]? {
        guard shown.count == next.count else { return nil }
        guard !next.isEmpty else { return [] }
        for index in next.indices where shown[index].id != next[index].id {
            return nil
        }
        var head = 0
        while head < next.count, shown[head] == next[head] {
            head += 1
        }
        guard head < next.count else { return [] }
        var tail = next.count - 1
        while tail > head, shown[tail] == next[tail] {
            tail -= 1
        }
        guard tail - head + 1 <= limit else { return nil }
        return Array(head ... tail)
    }
}

/// What one turn of the conversation cost, as the provider counted it
/// (the `usage` of each reply in it, summed), and how long it ran.
struct ChatTurnStats: Hashable {
    /// Read fresh, not from the provider's prompt cache.
    var inputTokens = 0
    var outputTokens = 0
    var cacheReadTokens = 0
    var timeline: TurnTimeline?
    var toolCalls = 0
    var modelStarts = 0
    var usageReports = 0
    var cacheWriteTokens = 0
    /// From the message to the turn's end; nil while it has not ended.
    var seconds: Int?
    /// Provider/runtime measured model generation duration; absent when no high-precision metric was emitted.
    var generationSeconds: Double?

    var tokensPerSecond: Double? {
        guard let generationSeconds, generationSeconds > 0, outputTokens > 0 else { return nil }
        let rate = Double(outputTokens) / generationSeconds
        guard rate.isFinite, rate > 0 else { return nil }
        return rate
    }
    var promptTokens: Int {
        inputTokens + cacheReadTokens + cacheWriteTokens
    }

    /// The share of what it read that came from the cache, 0 ... 1; nil
    /// when nothing did.
    var cacheHitRate: Double? {
        guard promptTokens > 0, cacheReadTokens > 0 else { return nil }
        return min(1, Double(cacheReadTokens) / Double(promptTokens))
    }

    var hasTokens: Bool {
        promptTokens > 0 || outputTokens > 0
    }
}
