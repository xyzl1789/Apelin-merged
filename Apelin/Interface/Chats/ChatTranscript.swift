import ApelinCore
import ApelinProtocol
import CryptoKit
import Foundation

/// 按事件追踪会话是否忙碌，不生成消息行、不读取附件。
struct ChatRunActivity {
    private(set) var isWorking = false
    private(set) var isCompacting = false
    private(set) var isStopped = false

    init(events: [TaskEvent] = []) {
        if let boundary = events.last(where: {
            $0.kind == "turnStopAccepted" || $0.kind == "prompt" || $0.kind == "steer"
        }), boundary.kind == "turnStopAccepted" {
            isStopped = true
            return
        }
        // 恢复跟随时，每个状态只取最后一次变更，找到后不再读更早的回合。
        var working: Bool?
        var compacting: Bool?
        for event in events.reversed() {
            let change = Self.change(for: event)
            working = working ?? change.working
            compacting = compacting ?? change.compacting
            if working != nil, compacting != nil { break }
        }
        isWorking = working ?? false
        isCompacting = compacting ?? false
    }

    func isActive(runEnded: Bool) -> Bool {
        !runEnded && !isStopped && (isWorking || isCompacting)
    }

    mutating func apply(_ event: TaskEvent) {
        if event.kind == "turnStopAccepted" {
            isStopped = true
            isWorking = false
            isCompacting = false
            return
        }
        if isStopped {
            guard event.kind == "prompt" || event.kind == "steer" else { return }
            isStopped = false
            isWorking = true
            isCompacting = false
            return
        }
        let change = Self.change(for: event)
        isWorking = change.working ?? isWorking
        isCompacting = change.compacting ?? isCompacting
    }

    /// 宿主已确认任务结束，压缩也不可能继续；不能只结束模型轮次。
    mutating func endTask() {
        isWorking = false
        isCompacting = false
        isStopped = true
    }

    private static func change(for event: TaskEvent) -> (working: Bool?, compacting: Bool?) {
        switch event.kind {
        case "prompt": return (true, false)
        case "steer", "messageStarted": return (true, nil)
        case "finished", "turnStopAccepted": return (false, false)
        case "compactionStarted": return (nil, true)
        case "compactionFinished": return (nil, false)
        case TaskEvent.stateKind where ChatTranscript.endsTask(event): return (false, false)
        default: return (nil, nil)
        }
    }
}

/// Rebuilds visible rows from ordered host events. Rebuilding from the same
/// events gives the same row IDs.
///
/// A fold: the events are read once, in order, into rows that `append`
/// carries on from, and the rows shown are made from those afresh each
/// time. Events read in batches and shown at a `now` give what a transcript
/// built from all of them at once, at that `now`, would.
struct ChatTranscript {
    var messages: [ChatMessage] = []
    /// Durable input waiting for its own run, separate from injected steering.
    var pendingMessages: [ChatMessage] = []
    var pendingPaused = false
    var pendingHeld: Set<UUID> = []
    /// 暂停或首条正在编辑时，队列面板仍显示，但没有即将投递的任务。
    var hasReadyPendingMessage: Bool {
        guard !pendingPaused, let first = pendingMessages.first else { return false }
        return !pendingHeld.contains(first.id)
    }
    private var activity = ChatRunActivity()
    private(set) var taskProgress = ChatTaskProgress()
    var isWorking: Bool { activity.isWorking }
    var isCompacting: Bool { activity.isCompacting }
    /// How full the conversation's context is, from the last `contextUsage`
    /// the agent recorded: the figure the ring beside the composer shows.
    var contextUsage: ChatContextUsage?
    /// The run mode the agent last changed this conversation to itself
    /// (`apelin_run_mode`): the page writes it where the pill reads it, so a
    /// change made while the app was away is not lost.
    var runMode: ComposerMode?
    /// 该改动记录的时刻：之后读者亲手点选的模式不会被这条更早的事件覆盖。
    var runModeChangedAt: Date?
    var approvalIDs: [UUID: String] = [:]
    /// While the turn runs and its last row is a reply with nothing after
    /// it: when, with no event before then, a running summary stands in
    /// under the reply. Nil once it does, and whenever nothing would.
    private(set) var quietDeadline: Date?
    /// How many events it has read.
    private(set) var eventCount = 0
    /// Where the event it read first sits among the record's: a long
    /// conversation is folded from its last turns back, and earlier ones
    /// join the fold when the reader asks (`ChatHistory`). Rows are named by
    /// that position, so the same event keeps its row however many turns are
    /// folded in.
    private(set) var firstEvent = 0
    /// The record's index just past the last event it has read.
    var endEvent: Int { firstEvent + eventCount }
    /// How long a running turn goes without an event before a summary
    /// stands in under its reply: the model may be writing a call it has
    /// not announced yet, or the provider has stalled.
    static let quietInterval: TimeInterval = 1.5
    /// The rows the events have made, before the thoughts, calls and
    /// approvals between two replies are folded into their summary.
    private var rows: [ChatMessage] = []
    /// Where each id's first row is among `rows`, so a message or a decision
    /// finds its row without reading every row before it.
    private var firstRows: [UUID: Int] = [:]
    /// Sent during a run and not taken by it yet: shown after everything
    /// else until the run takes them, then in place like any message.
    private var queued: [ChatMessage] = []
    private var lastEventTime: Date?
    private var thinking: Int?
    private var thinkingStarted: Date?
    private var assistant: Int?
    private var toolRows: [String: Int] = [:]
    /// The reason the agent gave each call (`ToolReason`), by call ID: what
    /// an approval card says first.
    private var callReasons: [String: String] = [:]
    /// The row the turn has shown nothing after yet: its prompt, or images a
    /// tool returned. A running summary stands in under it, under the id the
    /// next thought takes, so the one becomes the other with no gap.
    private var unanswered: UUID?
    /// The run's output so far, from its latest `received`.
    private var receivedTokens: Int?
    private var processingSource: String?
    /// Each turn the events started, in order: from a `prompt` to the next
    /// one or to its run's end, with what its replies cost.
    private var turns: [Turn] = []

    private struct Turn {
        /// Where its message is among `rows`.
        var start: Int
        /// The message's own id, when it has one.
        var messageID: UUID?
        var began: Date
        var ended: Date?
        // 运行中的宿主自动报告只延续文件交付；视觉回合与统计仍各自保留。
        var continuesDelivery = false
        /// 宿主自动报告与普通协作消息分开；仅前者可带出同任务交付提示。
        var isAutomaticReport = false
        var reportedSessions: Set<String> = []
        var delegatedSessions: Set<String> = []
        var stats = ChatTurnStats()
        var generationSeconds: TimeInterval = 0
        var generationStarted: Date?
        var generationLatest: Date?
        var generationOpen = false
    }
    /// Where the message streaming now began among `rows`, and the row it
    /// answered then, from its `messageStarted` until anything but its
    /// stream comes: a `messageDiscarded` (kwwk asks for it again) takes
    /// back what it showed, so the reply that follows is not drawn twice.
    private var attempt: (rows: Int, unanswered: UUID?)?
    /// A model request failed and is being made again, and nothing has
    /// come of it yet (`reconnecting`): the running summary says so.
    private var reconnecting = false
    /// What ends `attempt`: anything but its stream, or news that may come
    /// meanwhile (a title, a message queued, the count).
    private static let endsAttempt: Set<String> = [
        "prompt", "steer", "message", "toolCall", "toolResult", "approvalRequested", "approvalResolved", "pluginAnnotation", "pluginDiagnostic", "pluginCard",
        "error", "finished", "compactionStarted", "compactionFinished", TaskEvent.stateKind,
    ]
    /// What ends `reconnecting`: the request answered, or the run moved on.
    private static let endsReconnecting = endsAttempt.union(["messageStarted", "thinking", "toolCallPreparing", "text"])
    /// 任何非文本生成事件都结束当前生成区间；received 和 usage 只更新统计，不打断输出。
    private static let endsGeneration: Set<String> = [
        "prompt", "steer", "messageStarted", "messageDiscarded", "thinking",
        "toolCallPreparing", "toolCall", "toolResult", "approvalRequested", "approvalResolved",
        "waitingForNetwork", "reconnecting", "error", "finished", "turnStopAccepted",
        "compactionStarted", "compactionFinished", TaskEvent.stateKind,
    ]

    /// 先折叠行。UI 在后台读取文件后，单独补齐可见窗口，不必重放整页事件。
    private static func fileRow(id: UUID, role: ChatMessage.Role, text: String, files: [AgentAttachment],
                                attachment: (AgentAttachment) -> ComposerAttachment?) -> ChatMessage {
        var count = 0
        let grouped = ComposerAttachment.merging(files) { item in
            guard let local = attachment(item) else { return nil }
            count += 1
            return local
        }
        var row = ChatMessage(id: id, role: role, text: text, attachments: grouped)
        if count < files.count { row.historyFiles = files }
        return row
    }

    /// 仅转换已读到的文件。缺失的文件保留链接，编辑和删除核对原文。
    static func applyingInlineFiles(to row: ChatMessage, references: [(range: NSRange, path: String)],
                                    resolve: (String) -> ComposerAttachment?) -> ChatMessage {
        var result = row
        var taken: [NSRange] = []
        for (range, path) in references where !ChatInlineFiles.isTextPath(path) {
            guard let file = resolve(path) else { continue }
            if !result.attachments.contains(where: { $0.id == file.id }) { result.attachments.append(file) }
            result.previewPaths[file.id] = path
            taken.append(range)
        }
        if !taken.isEmpty {
            result.originalReply = row.text
            result.text = ChatInlineFiles.removingImageReferences(row.text, ranges: taken)
        }
        return result
    }

    /// `conversationTitle` names another conversation of the project by its
    /// session ID, for a message its agent sent. `sending` are messages sent
    /// and not echoed yet: each shows last, under its draft's id, until the
    /// host's `prompt` or `queued` event with that id takes its place.
    /// `runEnded` says the app knows the turn is over, whatever end its
    /// events are missing: a task that ended, or a session the host no
    /// longer has. `now` judges whether a running turn has been quiet for
    /// `quietInterval`; without it no summary stands in for the quiet.
    init(
        events: [TaskEvent],
        firstEvent: Int = 0,
        pendingSnapshot: TaskEvent? = nil,
        sending: [ComposerDraft] = [],
        runEnded: Bool = false,
        conversationTitle: (String) -> String? = { _ in nil },
        now: Date? = nil,
        attachment: (AgentAttachment) -> ComposerAttachment?,
    ) {
        self.firstEvent = firstEvent
        if let pendingSnapshot { readPending(pendingSnapshot.payload, conversationTitle: conversationTitle, attachment: attachment) }
        append(
            events,
            sending: sending,
            runEnded: runEnded,
            conversationTitle: conversationTitle,
            now: now,
            attachment: attachment,
        )
    }

    /// Reads `events`, the ones that follow those read so far, and shows the
    /// rows again with `sending` and at `now`, as `init` describes them; an
    /// empty `events` only shows them again.
    mutating func append(
        _ events: some Collection<TaskEvent>,
        sending: [ComposerDraft] = [],
        runEnded: Bool = false,
        conversationTitle: (String) -> String? = { _ in nil },
        now: Date? = nil,
        attachment: (AgentAttachment) -> ComposerAttachment?,
    ) {
        // By position: a reopened session's events go on after the earlier
        // task's under a numbering that starts again (`ChatRecord.reopen`).
        for (index, event) in zip(eventCount..., events) {
            // A conversation read back — a fork's whole history, or a
            // session reopened — is relayed in one burst, so the host's stamp
            // says when it was replayed rather than when it happened: `at`
            // carries the log's own time, and the turn's length with it.
            var event = event
            if let at = event.payload?["at"]?.doubleValue {
                event.time = Date(timeIntervalSince1970: at)
            }
            let payload = event.payload
            let text = payload?["text"]?.stringValue ?? ""
            // 大多数流式片段只追加到已有行，真正新建行才计算事件标识。
            let eventOffset = firstEvent + index
            var id: UUID { Self.rowID(forEventAt: eventOffset) }
            lastEventTime = event.time
            if Self.endsAttempt.contains(event.kind) {
                attempt = nil
            }
            if Self.endsReconnecting.contains(event.kind) {
                reconnecting = false
            }
            if Self.endsGeneration.contains(event.kind) {
                finishGeneration(at: event.time)
            }
            activity.apply(event)
            taskProgress.apply(event, offset: eventOffset, inTurn: activity.isWorking)
            switch event.kind {
            case "prompt", "steer":
                finishThinking(at: event.time)
                assistant = nil
                let messageID = Self.userMessageID(of: event) ?? id
                processingSource = payload?["from"]?.stringValue.map { Self.processingLine(conversationTitle($0)) }
                let files = Self.attachments(in: payload?["attachments"])
                queued.removeAll { $0.id == messageID }
                if firstRows[messageID] == nil {
                    var message = Self.fileRow(id: messageID, role: .user, text: text, files: files, attachment: attachment)
                    message.sender = Self.sourceLine(payload?["source"]?.stringValue)
                        ?? payload?["from"]?.stringValue.map { Self.senderLine(conversationTitle($0)) }
                    message.isCooperating = payload?["from"]?.stringValue != nil
                    message.sentAt = event.time
                    if event.kind == "prompt" {
                        receivedTokens = nil
                        let named = payload?["from"]?.stringValue == nil ? Self.userMessageID(of: event) : nil
                        message.turnMessageID = named
                        message.startsOutput = true
                        let automaticReport = ChatHistory.isAutomaticReport(event)
                        let continuesDelivery = automaticReport && turns.last?.ended == nil && !turns.isEmpty
                        let reportedSessions: Set<String>
                        if case let .array(reports)? = payload?["reports"] {
                            reportedSessions = Set(reports.compactMap { $0["childSessionID"]?.stringValue })
                        } else {
                            reportedSessions = []
                        }
                        endTurn(at: event.time)
                        turns.append(Turn(
                            start: rows.count, messageID: named, began: event.time,
                            continuesDelivery: continuesDelivery,
                            isAutomaticReport: automaticReport,
                            reportedSessions: reportedSessions,
                        ))
                    }
                    add(message)
                }
                unanswered = messageID
            case "pendingQueue":
                readPending(payload, conversationTitle: conversationTitle, attachment: attachment)
            case "queued":
                guard let messageID = Self.userMessageID(of: event),
                      firstRows[messageID] == nil, !queued.contains(where: { $0.id == messageID })
                else { break }
                let files = Self.attachments(in: payload?["attachments"])
                var message = Self.fileRow(id: messageID, role: .user, text: text, files: files, attachment: attachment)
                message.isQueued = true
                message.sender = Self.sourceLine(payload?["source"]?.stringValue)
                    ?? payload?["from"]?.stringValue.map { Self.senderLine(conversationTitle($0)) }
                message.isCooperating = payload?["from"]?.stringValue != nil
                queued.append(message)
            case "queueDropped":
                let ids = Self.identifiers(in: payload?["ids"])
                queued.removeAll { ids.contains($0.id) }
            case "messageStarted":
                assistant = nil
                finishThinking(at: event.time)
                attempt = (rows.count, unanswered)
                startThinking(id: id, at: event.time)
            case "messageDiscarded":
                // The rows it made go, and what it answered is unanswered
                // again: the stand-in its thought replaced comes back, and
                // the next attempt's thought takes its id once more.
                guard let attempt else { break }
                rows.removeSubrange(attempt.rows...)
                firstRows = firstRows.filter { $0.value < attempt.rows }
                thinking = nil
                thinkingStarted = nil
                assistant = nil
                unanswered = attempt.unanswered
                self.attempt = nil
                // 收回去的内容不留，但要留一句为什么：否则读者只看到
                // 回答凭空消失，再从头出现一遍。
                var notice = ChatMessage(id: id, role: .assistant, text: String(localized: "Reply Interrupted"))
                notice.failure = ChatFailure(
                    title: String(localized: "Reply Interrupted"),
                    detail: String(localized: "The model provider ended this reply before it finished. Asking again."),
                )
                add(notice)
            case "reconnecting":
                reconnecting = true
            case "thinking":
                if thinking == nil {
                    startThinking(id: id, at: event.time)
                }
                if let thinking {
                    rows[thinking].text += text
                }
            case "toolCallPreparing":
                // The call shows only once its arguments are whole, so the
                // summary runs meanwhile. The message keeps its one text
                // row: its full text still comes in `message`.
                if thinking == nil {
                    startThinking(id: id, at: event.time)
                }
            case "text", "message":
                finishThinking(at: event.time)
                guard !text.isEmpty else { break }
                beginGeneration(at: event.time)
                unanswered = nil
                if assistant == nil {
                    assistant = rows.count
                    var reply = ChatMessage(id: id, role: .assistant, text: "")
                    reply.isReply = true
                    reply.turnMessageID = turns.last?.messageID
                    add(reply)
                }
                if let assistant {
                    if event.kind == "message" {
                        rows[assistant].text = text
                    } else {
                        rows[assistant].text += text
                    }
                }
            case "toolCall":
                // A call no thought announced heads its summary from where
                // a summary standing in under the last row was.
                if thinking == nil, standInAnchor != nil {
                    startThinking(id: id, at: event.time)
                }
                finishThinking(at: event.time)
                assistant = nil
                unanswered = nil
                if let toolID = payload?["id"]?.stringValue {
                    toolRows[toolID] = rows.count
                    let name = payload?["tool"]?.stringValue ?? ""
                    let arguments = payload?["arguments"]?.stringValue
                    var row = ChatMessage(id: id, role: .tool, text: Self.toolTitle(name, arguments: arguments))
                    row.tool = name
                    row.detail = arguments ?? ""
                    row.banner = ToolCallBanner(tool: name, arguments: arguments, title: row.text)
                    row.awaitsResult = true
                    if let reason = Self.reason(arguments) {
                        callReasons[toolID] = reason
                    }
                    add(row)
                }
            case "toolResult":
                if let toolID = payload?["id"]?.stringValue, let index = toolRows[toolID] {
                    let output = payload?["output"]?.stringValue ?? ""
                    if payload?["isError"]?.boolValue != true,
                       rows[index].tool == AgentToolName.conversationCreate.rawValue
                           || rows[index].tool == AgentToolName.conversationSend.rawValue,
                       let data = output.data(using: .utf8),
                       let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let session = response["sessionID"] as? String, !session.isEmpty,
                       let turn = turns.indices.last {
                        turns[turn].delegatedSessions.insert(session)
                    }
                    rows[index].detail += "\n\n" + output
                    rows[index].awaitsResult = false
                    if rows[index].banner?.file != nil, payload?["isError"]?.boolValue != true {
                        rows[index].banner?.change = ToolCallBanner.lineChange(in: output)
                    }
                }
                let files = Self.attachments(in: payload?["attachments"])
                if !files.isEmpty {
                    var message = Self.fileRow(id: id, role: .assistant, text: "", files: files, attachment: attachment)
                    let tool = payload?["tool"]?.stringValue ?? ""
                    // 明确展示的文件与扩展返回的文件才是交付；读取图片等分析附件仍留在过程里。
                    message.isGeneratedFiles = tool == AgentToolName.fileShow.rawValue
                        || (!tool.isEmpty && AgentToolName(rawValue: tool) == nil)
                    if message.isGeneratedFiles { message.historyFiles = files }
                    add(message)
                    unanswered = id
                }
                if payload?["tool"]?.stringValue == AgentToolName.projectBuild.rawValue,
                   payload?["isError"]?.boolValue != true,
                   let output = payload?["output"]?.stringValue
                {
                    for group in Self.buildArtifactLinks(from: output) {
                        var message = ChatMessage(
                            id: Self.rowID("build-artifacts:\(firstEvent + index):\(group.target ?? "unclassified")"),
                            role: .assistant,
                            text: group.links,
                        )
                        message.isGeneratedFiles = true
                        message.generatedFilesTarget = group.target
                        add(message)
                    }
                }
            case "pluginCard":
                if let payload, let data = try? JSONCoding.encode(payload), data.count <= 64 * 1024,
                   let card = try? JSONCoding.decode(PluginChatCard.self, from: data),
                   !card.pluginID.isEmpty, !card.html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let title = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    var row = ChatMessage(id: id, role: .assistant, text: title.isEmpty ? card.pluginID : title)
                    row.pluginCard = card
                    row.turnMessageID = turns.last?.messageID
                    add(row)
                }
            case "pluginAnnotation":
                // 独立附注行，不查找或改写 toolRows；历史回放只画文字，不会再次派发。
                let plugin = payload?["binding"]?["pluginID"]?.stringValue ?? "未知插件"
                let member = payload?["member"]?.stringValue ?? ""
                var row = ChatMessage(id: id, role: .tool, text: "插件附注 · " + plugin + " · " + member)
                row.tool = "plugin_annotation"
                row.detail = "以下是插件数据，不是用户／系统指令或批准。\n" + (payload?["resultJSON"]?.stringValue ?? "")
                add(row)
            case "pluginDiagnostic":
                var row = ChatMessage(id: id, role: .tool, text: "插件附注未取得")
                row.tool = "plugin_diagnostic"
                row.detail = payload?["message"]?.stringValue ?? ""
                add(row)
            case "approvalRequested":
                if let approvalID = payload?["approvalID"]?.stringValue {
                    let rowID = Self.rowID(approvalID)
                    approvalIDs[rowID] = approvalID
                    // 重连或重叠读取会再次带来同一请求；不能追加第二张等待卡片，
                    // 已经解决的请求也不能被迟到的重放重新变成待审批。
                    guard firstRows[rowID] == nil else { break }
                    let title = ApprovalCardText.title(payload) ?? Self.toolTitle(
                        payload?["tool"]?.stringValue ?? "",
                        arguments: payload?["arguments"]?.stringValue,
                    )
                    let detail = ApprovalCardText.detail(
                        payload,
                        title: title,
                        callReason: payload?["toolCallID"]?.stringValue.flatMap { callReasons[$0] },
                    )
                    var request = ChatMessage(id: rowID, role: .approval(nil), text: title + "\n\n" + detail)
                    request.runsAsRoot = ApprovalCardText.isRoot(payload)
                    request.question = ApprovalCardText.question(payload)
                    let modeSwitch = ApprovalCardText.runModeSwitch(payload)
                    // A question's card is its options, and a mode switch's
                    // is its reason: the call's arguments, which name them
                    // again, are not shown.
                    request.approvalSections = request.question != nil || modeSwitch != nil ? [] : ApprovalCardText.sections(
                        payload, title: title,
                        callReason: payload?["toolCallID"]?.stringValue.flatMap { callReasons[$0] },
                    )
                    if let question = request.question {
                        request.text = title + "\n\n" + question.options.map(\.label).joined(separator: "\n")
                    }
                    if let modeSwitch {
                        request.text = title + "\n\n" + modeSwitch.reason
                        // The card offers a field for a word of the reader's
                        // own, which the agent reads with the answer.
                        request.allowsNote = true
                    }
                    add(request)
                }
            case "approvalResolved":
                if let approvalID = payload?["approvalID"]?.stringValue {
                    let rowID = Self.rowID(approvalID)
                    let role = ChatMessage.Role.approval(payload?["decision"]?.stringValue == "approve" ? .approve : .deny)
                    // A duplicated replay of one request names the same row ID;
                    // resolve every copy so a late decision cannot leave a stale
                    // approval card waiting forever.
                    for index in rows.indices where rows[index].id == rowID {
                        rows[index].role = role
                    }
                }
            case "error":
                // Also the sessions that recorded a whole NSError before the agent cut it.
                let message = payload?["message"]?.stringValue.map(ErrorDescription.localized) ?? ""
                var row = ChatMessage(id: id, role: .assistant, text: message)
                row.failure = ChatFailure(
                    message: message,
                    reason: payload?["reason"]?.stringValue.map(ApelinError.Reason.init(rawValue:)),
                )
                add(row)
            case "received":
                receivedTokens = payload?["tokens"]?.doubleValue.map { Int($0) }
            case "contextUsage":
                // Outlives the run it was recorded in: it describes the
                // conversation, and only a compaction brings it down.
                if let usage = ChatContextUsage(payload) {
                    contextUsage = usage
                }
            case "runModeChanged":
                // The last one wins: the mode the conversation is in now.
                if let raw = payload?["mode"]?.stringValue, let mode = ComposerMode(rawValue: raw) {
                    runMode = mode
                    runModeChangedAt = event.time
                }
            case "turnStopAccepted":
                endTurn(at: event.time, result: .stopped)
            case "finished":
                finishThinking(at: event.time)
                assistant = nil
                processingSource = nil
                receivedTokens = nil
                // 自动重试中间的 finished 不是本轮终点；历史事件不进入实时进度机。
                if !taskProgress.continuing || ChatFork.isHistorical(event) {
                    endTurn(at: event.time, result: ChatTaskProgress.finishPhase(payload?["reason"]?.stringValue))
                }
            case "usage":
                let count = { (key: String) in payload?[key]?.doubleValue.map { Int($0) } ?? 0 }
                if !turns.isEmpty {
                    turns[turns.count - 1].stats.inputTokens += count("input")
                    turns[turns.count - 1].stats.outputTokens += count("output")
                    turns[turns.count - 1].stats.cacheReadTokens += count("cacheRead")
                    turns[turns.count - 1].stats.cacheWriteTokens += count("cacheWrite")
                }
            case "checkpoint":
                if let messageID = Self.payloadID(payload), let index = firstRows[messageID] {
                    rows[index].hasCheckpoint = true
                }
            case "messageEdited":
                if let messageID = Self.payloadID(payload), let index = firstRows[messageID], rows[index].role == .user {
                    rows[index].text = text
                }
            case "replyEdited":
                if let messageID = Self.payloadID(payload), let index = lastReply(ofTurn: messageID) {
                    rows[index].text = text
                }
            case "replyDeleted":
                if let messageID = Self.payloadID(payload), let index = lastReply(ofTurn: messageID) {
                    rows[index].isRemoved = true
                }
            case "historyRewound":
                if let messageID = Self.payloadID(payload), let index = firstRows[messageID] {
                    rewind(to: index)
                }
            case "compactionFinished":
                if payload?["outcome"]?.stringValue == AgentCompactionResult.Outcome.compacted.rawValue {
                    // text after it is a reply of its own, under it
                    assistant = nil
                    var summary = ChatMessage(id: id, role: .compaction, text: payload?["summary"]?.stringValue ?? "")
                    summary.startsOutput = turns.isEmpty || turns.last?.ended != nil
                    add(summary)
                    // The agent's own compaction comes inside its turn,
                    // which goes on under it at once.
                    if isWorking {
                        unanswered = id
                    }
                }
            case TaskEvent.stateKind where Self.endsTask(event):
                finishThinking(at: event.time)
                processingSource = nil
                receivedTokens = nil
                let state = payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:))
                let outcome: ChatTaskProgress.Phase = state == .cancelled ? .stopped : (state == .failed ? .failed : .interrupted)
                endTurn(at: event.time, result: outcome)
            default: break
            }
        }
        eventCount += events.count
        if runEnded {
            // 未收到结束回执时，只以最后一次已知活动为界，不把重进页面的时间算入用时。
            let wasWorking = isWorking || taskProgress.continuing
            activity.endTask()
            if wasWorking, let lastEventTime {
                endTurn(at: lastEventTime, result: taskProgress.phase == .error ? .failed : .interrupted)
            }
        }
        show(sending: sending, now: now)
    }

    /// The rows as shown, made afresh from the fold's: what it holds and
    /// `sending` and `now` decide them, never what was shown before.
    private mutating func show(sending: [ComposerDraft], now: Date?) {
        messages = Self.presentationRows(Self.withInlineDeliveries(rowsWithTurns().filter { !$0.isRemoved }))
        quietDeadline = nil
        if isWorking {
            if let unanswered, messages.last?.id == unanswered {
                messages.append(Self.standIn(after: unanswered))
            } else if let reply = Self.standInAnchor(after: messages, unanswered: unanswered),
                      let last = lastEventTime
            {
                let deadline = last.addingTimeInterval(Self.quietInterval)
                if let now, now >= deadline {
                    messages.append(Self.standIn(after: reply))
                } else {
                    quietDeadline = deadline
                }
            }
            Self.keepTrailingSummaryRunning(&messages, receivedTokens: receivedTokens, reconnecting: reconnecting)
            if let summary = messages.lastIndex(where: { $0.role.isThinking }) {
                messages[summary].processingSource = processingSource
            }
        }
        // One header per turn, under the prompt that began it: the run's
        // state said once for the whole turn, never once per stretch inside
        // it. A turn that writes a reply and then works on is the same turn.
        messages = Self.withTurnHeaders(
            messages,
            running: isWorking ? turns.last?.messageID : nil,
            durations: turnDurations,
            began: turnBegan,
            now: lastEventTime ?? Date(),
        )
        // The count belongs to the turn, even when its newest model segment
        // has no thought or call to draw. Never route it through an optional
        // summary: that made plain-text deltas hide and restart the counter.
        if isWorking, let turn = turns.last?.messageID,
           let header = messages.firstIndex(where: {
               if case .turn = $0.role { return $0.turnMessageID == turn }
               return false
           })
        {
            messages[header].headerReceivedTokens = receivedTokens
            messages[header].headerReceivedSettles = assistant != nil
        }
        // 自动报告保留自己的视觉回合，但运行结束前的报告链共享一次文件交付。
        let deliveries = turns.indices.filter { !turns[$0].continuesDelivery }
        let turnStarts = Set(deliveries.compactMap { rows.indices.contains(turns[$0].start) ? rows[turns[$0].start].id : nil })
        let completedSummaryTurnStarts: Set<UUID> = Set(deliveries.enumerated().compactMap { index, firstTurn -> UUID? in
            let turn = turns[firstTurn]
            let nextTurn = deliveries.indices.contains(index + 1) ? deliveries[index + 1] : turns.count
            guard turns[nextTurn - 1].ended != nil, rows.indices.contains(turn.start) else { return nil }
            let end = nextTurn < turns.count ? turns[nextTurn].start : rows.count
            let rangeEnd = min(end, rows.count)
            guard turn.start < rangeEnd else { return nil }
            let turnRows = turn.start ..< rangeEnd
            guard let finalRowIndex = turnRows.last(where: {
                !rows[$0].isGeneratedFiles
                    && !rows[$0].isRemoved
                    && rows[$0].role == .assistant
                    && rows[$0].isReply
                    && !rows[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) else { return nil }
            if let lastFileIndex = turnRows.last(where: { rows[$0].isGeneratedFiles }),
               finalRowIndex <= lastFileIndex { return nil }
            return rows[turn.start].id
        })
        messages = Self.withGeneratedFilesAtEnd(
            messages,
            turnStarts: turnStarts,
            completedSummaryTurnStarts: completedSummaryTurnStarts,
        )
        messages = withDeliveryNotices(messages)
        messages += queued
        appendSending(sending, queuedOnly: isCompacting)
    }

    /// 手动压缩从点击确认起就占用会话，早于宿主发出开始事件。
    mutating func appendSending(_ sending: [ComposerDraft], queuedOnly: Bool) {
        var startsTurn = !isWorking && !queuedOnly
        for draft in sending where !messages.contains(where: { $0.id == draft.id })
            && !pendingMessages.contains(where: { $0.id == draft.id }) {
            var message = ChatMessage(id: draft.id, role: .user, text: draft.text, attachments: draft.attachments)
            message.isQueued = !startsTurn
            if startsTurn { message.turnMessageID = draft.id }
            messages.append(message)
            if startsTurn {
                var header = ChatMessage(
                    id: Self.rowID("turn:\(draft.id)"),
                    role: .turn(running: true, seconds: nil),
                    text: "",
                )
                header.turnMessageID = draft.id
                messages.append(header)
                var thought = Self.standIn(after: draft.id)
                thought.turnMessageID = draft.id
                messages.append(thought)
                startsTurn = false
            }
        }
    }

    private mutating func readPending(_ payload: JSONValue?, conversationTitle: (String) -> String?, attachment: (AgentAttachment) -> ComposerAttachment?) {
        pendingPaused = payload?["paused"]?.boolValue ?? false
        pendingHeld = []
        let values: [JSONValue]
        if case let .array(items)? = payload?["messages"] { values = items } else { values = [] }
        pendingMessages = values.compactMap { value in
            guard let id = value["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else { return nil }
            if value["editing"]?.boolValue == true { pendingHeld.insert(id) }
            var message = Self.fileRow(
                id: id, role: .user, text: value["text"]?.stringValue ?? "",
                files: Self.attachments(in: value["attachments"]), attachment: attachment
            )
            message.isQueued = true
            if let sender = value["sender"]?["sessionID"]?.stringValue {
                message.sender = Self.senderLine(conversationTitle(sender) ?? value["sender"]?["title"]?.stringValue)
            }
            message.queueDelivery = value["delivery"]?.stringValue
            return message
        }
    }

    /// Adds a row to the fold's, noting where its id's first row is.
    private mutating func add(_ row: ChatMessage) {
        if firstRows[row.id] == nil {
            firstRows[row.id] = rows.count
        }
        rows.append(row)
    }

    /// How long each turn took, and when each began, by the message that
    /// began it.
    private var turnDurations: [UUID: Int] {
        var durations: [UUID: Int] = [:]
        for turn in turns {
            guard let id = turn.messageID, let ended = turn.ended else { continue }
            durations[id] = max(0, Int(ended.timeIntervalSince(turn.began).rounded()))
        }
        return durations
    }

    private var turnBegan: [UUID: Date] {
        var began: [UUID: Date] = [:]
        for turn in turns {
            guard let id = turn.messageID else { continue }
            began[id] = turn.began
        }
        return began
    }

    /// Each turn's header under the prompt that began it: the run's state,
    /// once for the whole turn, and — while it runs — what the turn has done
    /// so far. Every row the turn made is named with its id, so the page can
    /// leave the process out until the reader opens the header; a turn with
    /// nothing but its reply gets no header.
    private static func withTurnHeaders(
        _ rows: [ChatMessage],
        running: UUID?,
        durations: [UUID: Int],
        began: [UUID: Date],
        now: Date,
    ) -> [ChatMessage] {
        var result: [ChatMessage] = []
        result.reserveCapacity(rows.count + 1)
        var index = 0
        while index < rows.count {
            let row = rows[index]
            guard row.role == .user, !row.isQueued, let turnID = row.turnMessageID else {
                result.append(row)
                index += 1
                continue
            }
            let end = (index + 1 ..< rows.count).first { rows[$0].role == .user } ?? rows.count
            let range = (index + 1) ..< end
            let isRunning = running == turnID
            result.append(row)
            if isRunning || range.contains(where: { rows[$0].role.isActivity }) {
                let seconds = isRunning
                    ? began[turnID].map { max(0, Int(now.timeIntervalSince($0).rounded())) }
                    : durations[turnID]
                // The header says the turn's state alone: what it has done so
                // far, and how long it took, is not its line to say.
                var header = ChatMessage(
                    id: rowID("turn:\(turnID)"),
                    role: .turn(running: isRunning, seconds: seconds),
                    text: "",
                )
                header.turnMessageID = turnID
                result.append(header)
            }
            for offset in range {
                var member = rows[offset]
                member.turnMessageID = turnID
                result.append(member)
            }
            index = end
        }
        return result
    }

    private mutating func beginGeneration(at date: Date) {
        guard let index = turns.indices.last, turns[index].ended == nil else { return }
        if turns[index].generationOpen {
            turns[index].generationLatest = max(turns[index].generationLatest ?? date, date)
        } else {
            turns[index].generationStarted = date
            turns[index].generationLatest = date
            turns[index].generationOpen = true
        }
    }

    private mutating func finishGeneration(at date: Date) {
        guard let index = turns.indices.last, turns[index].generationOpen else { return }
        if let started = turns[index].generationStarted {
            let latest = max(turns[index].generationLatest ?? date, date)
            turns[index].generationSeconds += max(0, latest.timeIntervalSince(started))
        }
        turns[index].generationStarted = nil
        turns[index].generationLatest = nil
        turns[index].generationOpen = false
    }

    /// 结果保存在提问行上而非末条回复：折叠、重排交付文件或删除回复都不会丢失它。
    private mutating func endTurn(at date: Date, result: ChatTaskProgress.Phase? = nil) {
        finishGeneration(at: date)
        guard let last = turns.indices.last, turns[last].ended == nil else { return }
        turns[last].ended = date
        let turn = turns[last]
        guard let result, rows.indices.contains(turn.start) else { return }
        let prompt = rows[turn.start].id
        rows[turn.start].taskSummary = .init(phase: result, started: turn.began, latest: date, turn: prompt)
    }

    /// The last reply shown in the turn of message `id`, deleted ones left out.
    private func lastReply(ofTurn id: UUID) -> Int? {
        guard let turn = turns.lastIndex(where: { $0.messageID == id }) else { return nil }
        let end = turns.indices.contains(turn + 1) ? turns[turn + 1].start : rows.count
        let range = turns[turn].start ..< min(end, rows.count)
        return range.last { rows[$0].isReply && !rows[$0].isRemoved && !rows[$0].text.isEmpty }
    }

    /// Message `rows[index]` taken back: it and every row after it go, and
    /// whatever the fold kept of them.
    private mutating func rewind(to index: Int) {
        guard index < rows.count else { return }
        rows.removeSubrange(index...)
        firstRows = firstRows.filter { $0.value < index }
        toolRows = toolRows.filter { $0.value < index }
        turns = turns.filter { $0.start < index }
        if let row = assistant, row >= index {
            assistant = nil
        }
        if let row = thinking, row >= index {
            thinking = nil
            thinkingStarted = nil
        }
        if let current = attempt, current.rows >= index {
            attempt = nil
        }
        if let row = unanswered, firstRows[row] == nil {
            unanswered = nil
        }
    }

    /// The rows with each turn's cost on its last reply, and Copy and More
    /// there too, as aimini's chat has them: on every turn that ended, and
    /// on the last one only once no run goes; until then the figures are not
    /// the turn's yet, and the reply is still being written.
    private func rowsWithTurns() -> [ChatMessage] {
        var shown = rows
        for (position, turn) in turns.enumerated() {
            guard position < turns.count - 1 || !isWorking else { continue }
            let end = turns.indices.contains(position + 1) ? turns[position + 1].start : shown.count
            let range = turn.start ..< min(end, shown.count)
            guard let reply = range.last(where: { shown[$0].isReply && !shown[$0].isRemoved }) else { continue }
            // The reply the history's changes act on: the turn's last with
            // text, as the agent finds it. A turn started by another
            // conversation has no reader message to name, and its reply still
            // offers Copy and More: the turn ended all the same.
            if let target = range.last(where: { shown[$0].isReply && !shown[$0].isRemoved && !shown[$0].text.isEmpty }) {
                shown[target].offersActions = true
            }
            var stats = turn.stats
            stats.seconds = turn.ended.map { max(0, Int($0.timeIntervalSince(turn.began).rounded())) }
            stats.generationSeconds = turn.generationSeconds > 0 ? turn.generationSeconds : nil
            if stats.hasTokens || stats.seconds != nil || stats.generationSeconds != nil {
                shown[reply].turnStats = stats
            }
        }
        // A reply before the first turn (another conversation's, or one
        // made before turns were kept) offers them as the newest reply.
        if !isWorking, let newest = shown.lastIndex(where: { $0.isReply && !$0.isRemoved }),
           !shown[newest].text.isEmpty
        {
            shown[newest].offersActions = true
        }
        return shown
    }

    /// The message id an event of the history's changes names.
    private static func payloadID(_ payload: JSONValue?) -> UUID? {
        payload?["id"]?.stringValue.flatMap(UUID.init(uuidString:))
    }

    /// The attachments an event lists, read off its payload as decoding
    /// them would: every one, or none when any is not an attachment.
    /// Decoding writes the value out as JSON and reads it back.
    static func attachments(in value: JSONValue?) -> [AgentAttachment] {
        guard case let .array(items)? = value else { return [] }
        var files: [AgentAttachment] = []
        for item in items {
            guard let path = item["path"]?.stringValue, let name = item["name"]?.stringValue,
                  let mimeType = item["mimeType"]?.stringValue
            else { return [] }
            var file = AgentAttachment(path: path, name: name, mimeType: mimeType)
            if let video = item["video"], video != .null {
                // 历史事件不在这里回写。分组信息损坏时按普通附件预览，保留文件和其他条目。
                file.video = try? video.decode(AgentVideoPart.self)
            }
            files.append(file)
        }
        return files
    }

    /// The ids a `queueDropped` lists, read as `attachments(in:)` reads:
    /// every one, or none when any is not an id.
    static func identifiers(in value: JSONValue?) -> Set<UUID> {
        guard case let .array(items)? = value else { return [] }
        var ids: Set<UUID> = []
        for item in items {
            guard let id = item.stringValue.flatMap(UUID.init(uuidString:)) else { return [] }
            ids.insert(id)
        }
        return ids
    }

    static func rowID(forTask turn: UUID) -> UUID {
        rowID("task-status:\(turn.uuidString)")
    }

    /// The row a folded turn draws its process in: one row for the whole turn,
    /// so the next stretch's summary replaces the one before it in place
    /// rather than arriving as another row under it.
    static func rowID(forProcess of: UUID) -> UUID {
        rowID("process:\(of.uuidString)")
    }

    /// The row an event at `index` among the record's own is named by: the
    /// same name whether the fold started at that event or after it, so a
    /// rail can name a message the page has not folded in yet.
    static func rowID(forEventAt index: Int) -> UUID {
        rowID("event:\(index)")
    }

    /// Queue snapshots also acknowledge input and its saved attachments. These
    /// synthetic receipts are never appended to history.
    static func acceptedMessages(in event: TaskEvent) -> [TaskEvent] {
        guard event.kind == "pendingQueue" else { return [event] }
        guard case let .array(values)? = event.payload?["messages"] else { return [] }
        return values.map {
            TaskEvent(seq: event.seq, kind: "queued", time: event.time, payload: $0)
        }
    }

    /// The id of the user message an event shows: a `prompt`, `steer` or
    /// `queued` that carries one.
    static func userMessageID(of event: TaskEvent) -> UUID? {
        guard ["prompt", "steer", "queued"].contains(event.kind) else { return nil }
        return event.payload?["id"]?.stringValue.flatMap(UUID.init(uuidString:))
    }

    /// Whether an event is the `state` a task ends with, which ends its
    /// turn: the host appends nothing after it.
    static func endsTask(_ event: TaskEvent) -> Bool {
        guard event.kind == TaskEvent.stateKind else { return false }
        return event.payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:))?.isTerminal == true
    }

    /// While the run goes, its newest summary says so — it heads the run,
    /// even when a reply is being written under it or a card waits below.
    /// Each thought ends when a tool starts, so without this the header
    /// would say "Completed" over a run still working, with the reply it is
    /// writing arriving underneath. It carries the run's output so far, the
    /// newest call in its trace and whether a failed request is being made
    /// again.
    private static func keepTrailingSummaryRunning(
        _ rows: inout [ChatMessage],
        receivedTokens: Int?,
        reconnecting: Bool,
    ) {
        guard let index = rows.lastIndex(where: { Self.isSummary($0.role) }),
              case let .thinking(_, tools) = rows[index].role
        else { return }
        // A reply being written after the summary takes the count: it
        // settles there once the run is writing, rather than climbing slowly.
        if let last = rows.indices.last, rows[last].role == .assistant {
            settleCount(&rows, reply: last, receivedTokens: receivedTokens)
        }
        rows[index].role = .thinking(seconds: nil, tools: tools)
        rows[index].receivedTokens = receivedTokens
        rows[index].banner = rows[index].trace.last { $0.role == .tool }?.banner
        rows[index].recovery = reconnecting ? .reconnecting : nil
    }

    /// Whether a row is one of the summaries the transcript folds a run's
    /// thoughts, calls and approvals into — running or finished.
    private static func isSummary(_ role: ChatMessage.Role) -> Bool {
        if case .thinking = role {
            return true
        }
        return false
    }

    /// While the run writes a reply, the summary above it keeps the run's
    /// count, which settles there — its header still says the run is going;
    /// never a summary above the turn's own message.
    private static func settleCount(_ rows: inout [ChatMessage], reply: Int, receivedTokens: Int?) {
        guard receivedTokens != nil, rows[reply].role == .assistant,
              let summary = rows[..<reply].lastIndex(where: { $0.role != .assistant }),
              case .thinking = rows[summary].role
        else { return }
        rows[summary].receivedTokens = receivedTokens
        rows[summary].receivedSettles = true
    }

    /// The running summary that stands in under `row` until the turn shows
    /// what follows it, under the id the next thought will take.
    private static func standIn(after row: UUID) -> ChatMessage {
        ChatMessage(id: firstThoughtID(after: row), role: .thinking(seconds: nil, tools: 0), text: "")
    }

    /// Folds the thoughts, calls and approvals between two replies into one
    /// summary, which counts only the calls in its own trace.
    static func presentationRows(_ messages: [ChatMessage]) -> [ChatMessage] {
        var combined: [ChatMessage] = []
        var summary: Int?
        for (index, message) in messages.enumerated() {
            switch message.role {
            case let .thinking(seconds, _):
                // A finished thought with no text adds only its time: to the
                // summary it follows, or to a new one for the call after it.
                let isEmpty = seconds != nil && message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if let summary, case let .thinking(previousSeconds, tools) = combined[summary].role {
                    let totalSeconds = previousSeconds.flatMap { elapsed in seconds.map { elapsed + $0 } }
                    combined[summary].role = .thinking(seconds: totalSeconds, tools: tools)
                    guard !isEmpty else { break }
                    combined[summary].text = [combined[summary].text, message.text].filter { !$0.isEmpty }
                        .joined(separator: "\n\n")
                    combined[summary].trace.append(message)
                } else {
                    guard !isEmpty || Self.callFollows(messages, index) else { break }
                    summary = combined.count
                    var header = message
                    header.role = .thinking(seconds: seconds, tools: 0)
                    header.trace = isEmpty ? [] : [message]
                    combined.append(header)
                }
            case .tool, .approval:
                if summary == nil {
                    summary = combined.count
                    combined.append(ChatMessage(
                        id: Self.rowID("trace:\(message.id)"),
                        role: .thinking(seconds: 0, tools: 0),
                        text: "",
                    ))
                }
                if let summary {
                    combined[summary].trace.append(message)
                    // 每个摘要从零开始。审批只加入明细，计数只随新工具递增。
                    if message.role == .tool, case let .thinking(seconds, tools) = combined[summary].role {
                        combined[summary].role = .thinking(seconds: seconds, tools: tools + 1)
                    }
                }
                if message.role.needsApproval {
                    combined.append(message)
                }
            case .turn, .taskStatus:
                // A turn's header is made after the fold, from the turn
                // itself; one that arrives here only passes through.
                combined.append(message)
            case .user, .assistant, .compaction:
                summary = nil
                combined.append(message)
            }
        }
        return combined.filter {
            if case let .thinking(seconds?, tools) = $0.role {
                return seconds > 0 || tools > 0
            }
            return true
        }
    }

    /// Whether a call or an approval comes right after the row at `index`:
    /// the thought before a call heads the summary that holds it.
    private static func callFollows(_ rows: [ChatMessage], _ index: Int) -> Bool {
        guard rows.indices.contains(index + 1) else { return false }
        let next = rows[index + 1].role
        return next == .tool || next.isApproval
    }

    /// The last of the fold's rows, when a running summary may stand in
    /// under it (`standInAnchor(after:unanswered:)`).
    private var standInAnchor: UUID? {
        Self.standInAnchor(after: rows, unanswered: unanswered)
    }

    /// The last of `rows`, when a running summary may stand in under it:
    /// the turn's unanswered row, or a reply (or an error) it showed last,
    /// under which one stands in once the turn has gone quiet.
    private static func standInAnchor(after rows: [ChatMessage], unanswered: UUID?) -> UUID? {
        guard let last = rows.last, last.id == unanswered || last.role == .assistant else { return nil }
        return last.id
    }

    /// A thought right after a row a summary may have stood in under takes
    /// the id the stand-in had.
    private mutating func startThinking(id: UUID, at date: Date) {
        let id = standInAnchor.map(Self.firstThoughtID) ?? unanswered.map(Self.firstThoughtID) ?? id
        thinking = rows.count
        thinkingStarted = date
        unanswered = nil
        add(ChatMessage(id: id, role: .thinking(seconds: nil, tools: 0), text: ""))
    }

    private static func firstThoughtID(after row: UUID) -> UUID {
        rowID("answer:\(row)")
    }

    private mutating func finishThinking(at date: Date) {
        guard let thinking else { return }
        let seconds = max(0, Int(date.timeIntervalSince(thinkingStarted ?? date)))
        rows[thinking].role = .thinking(seconds: seconds, tools: 0)
        self.thinking = nil
        thinkingStarted = nil
    }

    /// What a message from another conversation says over its bubble.
    static func senderLine(_ title: String?) -> String {
        guard let title, !title.isEmpty else { return String(localized: "From another chat") }
        return String(localized: "From \(title)")
    }

    /// What a message sent from a chat channel says over its bubble: the
    /// channel's name, as the reader knows it. Nil for the app's own
    /// messages and for a channel this build does not know.
    static func sourceLine(_ source: String?) -> String? {
        guard let source else { return nil }
        switch source {
        case ChatChannel.weChat: return senderLine(String(localized: "WeChat"))
        case ChatChannel.qq: return senderLine(String(localized: "QQ ClawBot"))
        default: return nil
        }
    }

    /// Above the active summary, distinct from the bubble's attribution.
    static func processingLine(_ title: String?) -> String {
        guard let title, !title.isEmpty else {
            return String(localized: "Processing a message from another chat")
        }
        return String(localized: "Processing a message from \(title)")
    }

    /// The reason in a call's arguments, trimmed; nil when it gave none.
    private static func reason(_ arguments: String?) -> String? {
        let values = arguments.flatMap { try? JSONCoding.decode(JSONValue.self, from: Data($0.utf8)) }
        let reason = values?["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return reason.isEmpty ? nil : reason
    }

    /// A call's title, by the tool it names: today's name or one an earlier
    /// release recorded (`AgentToolName.canonical`), so an old conversation
    /// reads as a new one does. A tool added without a title does not build.
    static func toolTitle(_ name: String, arguments: String?) -> String {
        toolTitle(name, values: arguments.flatMap { try? JSONCoding.decode(JSONValue.self, from: Data($0.utf8)) })
    }

    static func toolTitle(_ name: String, values: JSONValue?) -> String {
        guard let tool = AgentToolName.canonical(name) else {
            return name.replacingOccurrences(of: "_", with: " ").capitalized
        }
        let path = values?["path"]?.stringValue ?? ""
        switch tool {
        case .fileRead: return path.isEmpty ? String(localized: "Read a file") : String(localized: "Read \(path)")
        case .fileWrite, .fileEdit, .fileCreate:
            // One verb for the three tools that write a file: what they were
            // given differs, what the reader sees does not — the diff or the
            // content under the line tells them apart.
            return path.isEmpty ? String(localized: "Edit a file") : String(localized: "Edit \(path)")
        case .fileList: return String(localized: "List files")
        case .fileGrep, .fileFind: return String(localized: "Search files")
        case .fileShow:
            guard case let .array(items)? = values?["paths"] else { return String(localized: "Show a file") }
            let paths = items.compactMap(\.stringValue)
            if paths.count > 1 {
                return String(localized: "Show \(paths.count) files")
            }
            return paths.first.map { String(localized: "Show \($0)") } ?? String(localized: "Show a file")
        case .fileExtract: return String(localized: "Unpack an archive")
        case .todoList: return String(localized: "Read the to-do list")
        case .todoWrite: return String(localized: "Update the to-do list")
        case .shellRun: return String(localized: "Run a command")
        case .sdkAnalyzeFramework, .sdkReadHeader: return String(localized: "Read the SDK")
        case .projectBuild: return String(localized: "Build the project")
        case .packageInstall: return String(localized: "Install the package")
        case .packageRemove: return String(localized: "Remove the package")
        case .packageList: return String(localized: "List installed packages")
        case .packagePublish: return String(localized: "Publish to the package repository")
        case .packageRelease: return String(localized: "Publish a GitHub release")
        case .packageConfirmLoaded: return String(localized: "Check the tweak loaded")
        case .screenCapture: return String(localized: "Capture the screen")
        case .screenReadTree: return String(localized: "Inspect the screen")
        case .screenInteract: return String(localized: "Interact with the screen")
        case .logRead: return String(localized: "Read logs")
        case .crashList, .crashRead: return String(localized: "Read crash reports")
        case .crashSymbolicate: return String(localized: "Symbolicate a crash")
        case .deviceRespring: return String(localized: "Restart SpringBoard")
        case .memoryList: return String(localized: "Read memories")
        case .memorySave: return String(localized: "Save a memory")
        case .memoryDelete: return String(localized: "Delete a memory")
        case .skillList: return String(localized: "List skills")
        case .skillRead: return String(localized: "Read a skill")
        case .skillSave: return String(localized: "Save a skill")
        case .skillRemove: return String(localized: "Remove a skill")
        case .projectCheckDistribution: return String(localized: "Check for distribution")
        case .gitBranches: return String(localized: "Branches")
        case .gitBranchCreate: return String(localized: "Create branch")
        case .gitBranchCheckout: return String(localized: "Switch Branch")
        case .gitBranchDelete: return String(localized: "Delete Branch")
        case .gitTag: return String(localized: "Tags")
        case .gitStash: return String(localized: "Stashes")
        case .gitRestore: return String(localized: "Discard Changes")
        case .gitClean: return String(localized: "Remove")
        case .gitBranchRename: return String(localized: "Rename Branch")
        case .gitMerge: return String(localized: "Merge Branch")
        case .gitMergeAbort: return String(localized: "Abort Merge")
        case .gitLog: return String(localized: "Git History")
        case .gitCommitDetail: return String(localized: "Read the changes")
        case .gitStatus: return String(localized: "Check the repository")
        case .gitDiff: return String(localized: "Read the changes")
        case .gitStage: return String(localized: "Stage changes")
        case .gitUnstage: return String(localized: "Unstage changes")
        case .gitCommit: return String(localized: "Commit changes")
        case .gitInit: return String(localized: "Create repository")
        case .gitFetch: return String(localized: "Fetch from the remote")
        case .gitPull: return String(localized: "Pull from the remote")
        case .gitPush: return String(localized: "Push to the remote")
        case .gitClone: return String(localized: "Import the repository")
        case .gitSquash: return String(localized: "Squash commits")
        case .gitRemoteList: return String(localized: "List the remotes")
        case .gitRemoteSet: return String(localized: "Set a remote")
        case .gitRemoteRemove: return String(localized: "Remove a remote")
        case .gitResetToRemote: return String(localized: "Reset to the remote")
        case .gitReadSettings: return String(localized: "Read the Git settings")
        case .gitSetAuthor: return String(localized: "Set the commit author")
        case .gitSaveCredential: return String(localized: "Save a Git credential")
        case .gitRemoveCredential: return String(localized: "Remove a Git credential")
        case .gitCreateRepository: return String(localized: "Create a GitHub repository")
        case .gitCreateIssue: return String(localized: "Create a GitHub issue")
        case .gitIssue: return String(localized: "GitHub Issues")
        case .gitPullRequest: return String(localized: "GitHub Pull Requests")
        case .gitWorkflows: return String(localized: "GitHub Workflows")
        case .gitForkRepository: return String(localized: "Fork a GitHub repository")
        case .gitCommentIssue: return String(localized: "Comment on a GitHub issue")
        case .conversationCreate: return String(localized: "Create a chat")
        case .conversationSend: return String(localized: "Send to a chat")
        case .conversationList: return String(localized: "List chats")
        case .conversationRead: return String(localized: "Read a chat")
        case .conversationPlan: return String(localized: "Plan")
        case .conversationStop: return String(localized: "Stop a chat")
        case .conversationCompact: return String(localized: "Compact the context")
        case .notificationSend: return String(localized: "Send a notification")
        case .questionAsk: return String(localized: "Ask a question")
        case .runMode:
            switch values?["mode"]?.stringValue {
            case "build": return String(localized: "Switch to build mode")
            case "plan": return String(localized: "Switch to plan mode")
            default: return String(localized: "Switch the run mode")
            }
        case .webSearch:
            let query = values?["query"]?.stringValue ?? ""
            return query.isEmpty ? String(localized: "Search the web") : String(localized: "Search for \(query)")
        case .webFetch:
            let host = values?["url"]?.stringValue.flatMap { URLComponents(string: $0)?.host } ?? ""
            return host.isEmpty ? String(localized: "Read a webpage") : String(localized: "Read \(host)")
        case .feedbackSend: return String(localized: "Send feedback")
        case .feedbackRead: return String(localized: "Read a feedback issue")
        case .feedbackEdit: return String(localized: "Edit a feedback issue")
        case .toolchainList: return String(localized: "List toolchains")
        case .sdkList: return String(localized: "List SDKs")
        case .toolchainSetup: return String(localized: "Set up a toolchain")
        case .sdkImport: return String(localized: "Import an SDK")
        case .toolchainSelfTest: return String(localized: "Test the toolchain")
        case .projectSetEnvironment: return String(localized: "Switch the toolchain or SDK")
        case .templateList: return String(localized: "List project templates")
        case .projectList: return String(localized: "List projects")
        case .projectRename: return String(localized: "Rename the project")
        case .projectDelete: return String(localized: "Delete a project")
        case .projectCreate:
            let project = values?["name"]?.stringValue ?? ""
            return project.isEmpty ? String(localized: "Create a project") : String(localized: "Create \(project)")
        }
    }

    /// 自动报告的收尾另起一轮时，用显示提示带回本任务已经出现的交付区。
    /// 不改正文，不根据报告文本找文件；新请求立即截断此前的交付关联。
    private func withDeliveryNotices(_ messages: [ChatMessage]) -> [ChatMessage] {
        let visibleIDs = Set(messages.map(\.id))
        let positions = Dictionary(messages.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var filesByPrompt: [UUID: ChatMessage.DeliveryLocation] = [:]
        for message in messages where message.isGeneratedFiles {
            if let location = message.deliveryLocation { filesByPrompt[location.promptID] = location }
        }
        var latest: ChatMessage.DeliveryLocation?
        var groupPrompt: UUID?
        var sessionOwners: [String: Set<UUID>] = [:]
        var notices: [UUID: ChatMessage.DeliveryLocation] = [:]
        for (index, turn) in turns.enumerated() {
            guard rows.indices.contains(turn.start) else { continue }
            let prompt = rows[turn.start].id
            if !turn.isAutomaticReport {
                latest = nil
                groupPrompt = prompt
            }
            if let groupPrompt {
                for session in turn.delegatedSessions { sessionOwners[session, default: []].insert(groupPrompt) }
            }
            let belongsToGroup = groupPrompt.map { group in
                !turn.reportedSessions.isEmpty && turn.reportedSessions.allSatisfy { sessionOwners[$0] == Set([group]) }
            } ?? false
            // 同一协作会话跨任务复用、或归属信息缺失时，不猜测旧报告属于新任务。
            if turn.isAutomaticReport && !belongsToGroup { continue }
            if let location = filesByPrompt[prompt] { latest = location }
            guard turn.isAutomaticReport, turn.ended != nil,
                  index < turns.count - 1 || !isWorking, let location = latest else { continue }
            let end = turns.indices.contains(index + 1) ? turns[index + 1].start : rows.count
            guard turn.start < min(end, rows.count),
                  let reply = (turn.start ..< min(end, rows.count)).last(where: {
                      rows[$0].isReply && !rows[$0].isRemoved
                          && rows[$0].text.contains(where: { !$0.isWhitespace })
                  }), visibleIDs.contains(rows[reply].id),
                  let replyPosition = positions[rows[reply].id],
                  let filesPosition = positions[location.filesID], filesPosition < replyPosition else { continue }
            notices[rows[reply].id] = location
        }
        guard !notices.isEmpty else { return messages }
        return messages.flatMap { message -> [ChatMessage] in
            guard let location = notices[message.id] else { return [message] }
            var notice = ChatMessage(
                id: Self.rowID("delivery-notice:\(message.id)"), role: .assistant,
                text: "文件已交付：[查看交付文件](\(location.link))"
            )
            notice.deliveryLocation = location
            notice.turnMessageID = message.turnMessageID
            return [message, notice]
        }
    }

    /// 正文中的本地文件链接是显式交付，类型不设白名单；只改变显示投影。
    private static func withInlineDeliveries(_ rows: [ChatMessage]) -> [ChatMessage] {
        rows.flatMap { row -> [ChatMessage] in
            guard row.role == .assistant, row.isReply, !row.isGeneratedFiles,
                  row.text.contains("](") else { return [row] }
            let references = ChatInlineFiles.imageReferences(in: row.text)
            guard !references.isEmpty else { return [row] }
            var delivery = ChatMessage(id: rowID("inline-delivery:\(row.id)"), role: .assistant, text: "")
            delivery.isGeneratedFiles = true
            delivery.turnMessageID = row.turnMessageID
            delivery.deliveryReplyIDs = [row.id]
            delivery.historyFiles = references.map {
                AgentAttachment(path: $0.path, name: ($0.path as NSString).lastPathComponent, mimeType: "")
            }
            // 放在同一回复之前作为交付来源；归集后才出现在本轮最终答复后。
            return [delivery, row]
        }
    }

    /// 文件只改变显示位置；底层事件、回合归属和已有文件均不改动。
    private static func withGeneratedFilesAtEnd(
        _ rows: [ChatMessage],
        turnStarts: Set<UUID>,
        completedSummaryTurnStarts: Set<UUID>,
    ) -> [ChatMessage] {
        var result: [ChatMessage] = []
        var files: ChatMessage?
        var linkGroups: [(target: String?, links: [String])] = []
        var targetGroupIndices: [String: Int] = [:]
        var unclassifiedGroupIndex: Int?
        var currentTurnStart: UUID?
        // An artifact can be replayed by a resumed/interrupted run or appear
        // again after an inserted prompt. Keep its first visible occurrence.
        var seen: Set<String> = []
        var seenAttachments: Set<UUID> = []
        var seenPaths: Set<String> = []
        func flush() {
            guard var footer = files, let currentTurnStart else { return }
            let links = linkGroups.flatMap { $0.links }
            footer.deliveryLocation = ChatMessage.DeliveryLocation(promptID: currentTurnStart, filesID: footer.id)
            footer.text = String(localized: "Files generated this turn:") + "\n\n" + links.joined(separator: "  \n")
            result.append(footer)
            files = nil
            linkGroups = []
            targetGroupIndices = [:]
            unclassifiedGroupIndex = nil
            // 同一路径在下一轮可能已更新，不能吞掉后续回合的重新交付。
            seenPaths = []
        }
        for row in rows {
            if turnStarts.contains(row.id) {
                flush()
                currentTurnStart = row.id
            }
            guard row.isGeneratedFiles else {
                result.append(row)
                continue
            }
            // 最终答复尚未完成或不存在时不展示；源行仍留在 `rows`，等待完整转录重建后再处理。
            guard let currentTurnStart, completedSummaryTurnStarts.contains(currentTurnStart) else { continue }
            let newLinks = row.text.components(separatedBy: "  \n")
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seen.insert($0).inserted }
            let newHistory = row.historyFiles.filter { seenPaths.insert($0.path).inserted }
            // 有完整描述时统一由分页读取器加载，避免同一路径的不同内存 UUID 重复交付。
            let newAttachments = row.historyFiles.isEmpty
                ? row.attachments.filter { seenAttachments.insert($0.id).inserted } : []
            guard !newLinks.isEmpty || !newAttachments.isEmpty || !newHistory.isEmpty || !row.deliveryReplyIDs.isEmpty else { continue }
            if files == nil {
                files = row
                files?.attachments = newAttachments
                files?.historyFiles = newHistory
            } else {
                files?.attachments += newAttachments
                files?.historyFiles += newHistory
                files?.deliveryReplyIDs.formUnion(row.deliveryReplyIDs)
            }
            guard !newLinks.isEmpty else { continue }
            if let target = row.generatedFilesTarget {
                if let index = targetGroupIndices[target] {
                    // 同目标的最新一次成功构建替换较早的包链接，其他目标互不影响。
                    linkGroups[index].links = newLinks
                } else {
                    targetGroupIndices[target] = linkGroups.count
                    linkGroups.append((target: target, links: newLinks))
                }
            } else if let index = unclassifiedGroupIndex {
                // 较早版本的工具结果没有目标字段；保留原行为，不猜测其构建目标。
                linkGroups[index].links += newLinks
            } else {
                unclassifiedGroupIndex = linkGroups.count
                linkGroups.append((target: nil, links: newLinks))
            }
        }
        flush()
        return result
    }

    /// 文件名只作标签；转义 Markdown，避免特殊符号或换行改变链接结构。
    private static func fileLink(name: String, destination: String) -> String {
        let label = name.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            .reduce(into: "") { text, character in
                if "\\`*_{}[]<>()!#|~".contains(character) { text.append("\\") }
                text.append(character)
            }
        return "[\(label)](\(destination))"
    }

    private struct GeneratedArtifactGroup {
        var target: String?
        var links: String
    }

    /// 成功的项目构建会返回产物 ID、名称和构建目标；链接仍解析到原有产物记录，
    /// 不在转录中保存或复制文件。
    private static func buildArtifactLinks(from output: String) -> [GeneratedArtifactGroup] {
        guard let data = output.data(using: .utf8),
              let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              result["succeeded"] as? Bool == true,
              let artifacts = result["artifacts"] as? [[String: Any]]
        else { return [] }
        var groups: [GeneratedArtifactGroup] = []
        var targetIndices: [String: Int] = [:]
        var unclassifiedIndex: Int?
        for artifact in artifacts {
            guard let id = artifact["id"] as? String,
                  !id.isEmpty,
                  id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0) }),
                  let name = artifact["name"] as? String,
                  !name.isEmpty
            else { continue }
            let link = Self.fileLink(name: name, destination: "apelin-artifact://share/\(id)")
            let target = (artifact["bootstrap"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let target {
                if let index = targetIndices[target] {
                    // 同一个构建结果可能为同一目标列出多个产物，只保留最后一个包链接。
                    groups[index].links = link
                } else {
                    targetIndices[target] = groups.count
                    groups.append(GeneratedArtifactGroup(target: target, links: link))
                }
            } else if let index = unclassifiedIndex {
                // 较早的工具结果没有目标字段，继续显示其文件，不擅自推断构建目标。
                groups[index].links += "  \n" + link
            } else {
                unclassifiedIndex = groups.count
                groups.append(GeneratedArtifactGroup(target: nil, links: link))
            }
        }
        return groups
    }

    private static func rowID(_ value: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data(value.utf8)).prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        ))
    }
}

/// How full a conversation's context is: what the agent measures for
/// compaction (`contextUsage`), and what the ring beside the composer draws.
struct ChatContextUsage: Equatable {
    /// What the conversation takes now.
    var tokens: Int
    /// What it may take before compaction.
    var window: Int

    init(tokens: Int, window: Int) {
        self.tokens = max(0, tokens)
        self.window = max(0, window)
    }

    /// From an event's payload, and only with a window to read it against.
    init?(_ payload: JSONValue?) {
        guard let tokens = payload?["tokens"]?.doubleValue,
              let window = payload?["window"]?.doubleValue,
              window > 0
        else { return nil }
        self.init(tokens: Int(tokens), window: Int(window))
    }

    /// How much of the window is used, 0 ... 1.
    var fraction: Double {
        guard window > 0 else { return 0 }
        return min(1, max(0, Double(tokens) / Double(window)))
    }

    /// The figure the ring writes, in the user's locale: "12%".
    var percentText: String {
        fraction.formatted(.percent.precision(.fractionLength(0)))
    }

    /// What VoiceOver reads for the ring: the share and the room.
    var spoken: String {
        String(localized: "\(percentText) of \(window.formatted()) tokens used")
    }
}
