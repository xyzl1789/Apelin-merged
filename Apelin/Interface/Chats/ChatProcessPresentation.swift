import Foundation

/// Semantic visibility shared by the projection, the row and its measurement.
/// A turn header owns status and counts; empty thought placeholders are not steps.
enum ChatActivityContent {
    static func title(_ message: ChatMessage) -> String {
        message.foldsProcessSteps ? "" : message.activityTitle
    }

    static func source(_ message: ChatMessage) -> String? {
        guard message.role.isThinking, let source = message.processingSource,
              source.contains(where: { !$0.isWhitespace }) else { return nil }
        return source
    }

    static func banner(_ message: ChatMessage) -> ToolCallBanner? {
        message.foldsProcessSteps || message.role.isThinking ? message.banner : nil
    }

    private static func isVisibleStep(_ step: ChatMessage) -> Bool {
        if case .thinking = step.role {
            return step.text.contains(where: { !$0.isWhitespace })
        }
        return true
    }

    static func steps(_ message: ChatMessage) -> [ChatMessage] {
        guard !message.foldsProcessSteps else { return [] }
        return TraceStep.messages(of: message).filter(isVisibleStep)
    }

    /// 正在写入的思考取最新文本，已结束的思考不作为当前步骤。
    static func preview(_ message: ChatMessage) -> String? {
        guard message.role.isThinking else { return nil }
        let text = message.text
        return text.contains(where: { !$0.isWhitespace }) ? text : nil
    }

    /// 跟随追踪中最新一步：思考或工具调用共用同一活动行。
    static func line(_ message: ChatMessage) -> ToolCallBanner.ActivityLine? {
        let steps = message.trace
        if let newest = steps.last {
            if let text = preview(newest) {
                return .thought(text)
            }
            if newest.role == .tool, let call = newest.banner {
                return .call(call, token: callToken(of: steps))
            }
        }
        if let text = preview(message) {
            return .thought(text)
        }
        return banner(message).map { .call($0, token: callToken(of: steps)) }
    }

    /// 同样文案的后续调用也要刷新，以调用数量区分。
    private static func callToken(of steps: [ChatMessage]) -> Int {
        steps.count(where: { $0.role == .tool })
    }

    static func hasContent(_ message: ChatMessage) -> Bool {
        !title(message).isEmpty || source(message) != nil || line(message) != nil
            || (!message.foldsProcessSteps && message.receivedTokens != nil)
            || !steps(message).isEmpty
    }
}

/// Folded process rows belong beside their turn header, not at the position
/// of the newest model segment. Assistant text and attachments never move.
enum ChatProcessPresentation {
    private static let localTaskID = UUID()

    /// 只识别屏幕上同一轮从进行中到成功的那一次变化。收尾不是消息字段，重排时不会复活。
    static func completion(from old: [ChatMessage], to new: [ChatMessage], live: ChatTaskDisplay.Snapshot?,
                           since: Date) -> (turn: UUID, status: UUID, reply: UUID?)? {
        guard let live, let turn = live.turn, !live.phase.terminal,
              let status = new.last(where: { $0.role == .taskStatus }),
              let result = status.taskSummary, result.phase == .completed, result.turn == turn,
              result.started == live.started, result.latest >= since, result.latest >= live.latest,
              let before = old.last(where: { $0.role == .taskStatus }), before.id == status.id,
              before.taskSummary == live else { return nil }
        switch live.phase {
        case .working, .waiting, .thinking, .replying, .preparingTool, .tool, .parallel, .next: break
        default: return nil
        }
        let reply = new.last { $0.turnMessageID == turn && $0.isReply && $0.turnStats != nil }
        return (turn, status.id, reply?.id)
    }

    static func rows(_ items: [ChatMessage], live: ChatTaskDisplay.Snapshot? = nil,
                     isExpanded: (UUID) -> Bool) -> [ChatMessage] {
        var newest: [UUID: ChatMessage] = [:]
        var lastContent: [UUID: ChatMessage] = [:]
        var headed = Set<UUID>()
        for item in items {
            guard let turn = item.turnMessageID else { continue }
            if case .turn = item.role { headed.insert(turn) }
            if case .thinking = item.role {
                newest[turn] = item
                var candidate = item
                candidate.foldsProcessSteps = true
                // Completed segments keep their call in the trace. Read that
                // content without reviving its execution state. Recompute from
                // this snapshot so rewind/discard/replay never retain a ghost.
                candidate.banner = item.banner ?? item.trace.last { $0.role == .tool }?.banner
                if ChatActivityContent.hasContent(candidate) {
                    lastContent[turn] = candidate
                }
            }
        }
        var visible: [ChatMessage] = []
        visible.reserveCapacity(items.count)
        func append(_ message: ChatMessage) {
            var row = message
            if row.role == .assistant,
               !row.text.contains(where: { !$0.isWhitespace }), row.attachments.isEmpty,
               !row.offersActions, row.turnStats == nil
            {
                return
            }
            if row.role.isActivity {
                if let turn = row.turnMessageID, headed.contains(turn) {
                    row.receivedTokens = nil
                    row.receivedSettles = false
                }
                guard ChatActivityContent.hasContent(row) else { return }
                row.activityJoinsPrevious = visible.last.map {
                    $0.role.isActivity && $0.turnMessageID == row.turnMessageID
                } ?? false
            }
            visible.append(row)
        }
        // 历史结果在下一轮之前落位，未回显的操作和进行中的任务只属于当前尾页。
        // 先处理每个回合的边界，再过滤折叠的行；即使最后一条思考被隐藏也保留状态。
        var result: ChatTaskDisplay.Snapshot?
        var current = live
        var foundTurn = live?.turn == nil
        func appendStatus(_ value: ChatTaskDisplay.Snapshot) {
            var row = ChatMessage(id: ChatTranscript.rowID(forTask: value.turn ?? localTaskID), role: .taskStatus, text: "")
            row.taskSummary = value
            row.turnMessageID = value.turn
            visible.append(row)
        }
        func finishOutput(includeLive: Bool) {
            if let result { appendStatus(result) }
            result = nil
            if includeLive, let value = current, foundTurn {
                appendStatus(value)
                current = nil
            }
        }
        for item in items {
            if item.isQueued {
                // 队列消息本身先落位，当前等待状态在所有队列消息之后显示。
                finishOutput(includeLive: false)
            } else if item.startsOutput || (item.role == .user && (item.taskSummary != nil || item.turnMessageID != nil || item.id == live?.turn)) {
                finishOutput(includeLive: false)
                result = item.taskSummary
                if let turn = current?.turn { foundTurn = turn == item.id }
                if let result, let value = current,
                   value.turn == item.id || (value.turn == nil && value.phase.terminal && value.started == result.started) {
                    // 迟到的本地状态和历史回执不能各画一次。
                    current = nil
                }
            }
            guard !item.role.isApproval else { continue }
            if case let .turn(running, _) = item.role, let turn = item.turnMessageID {
                var header = item
                if !running, result?.turn == turn { header.taskSummary = result }
                // Legacy callers may still carry the count on a summary.
                // Current transcripts put it directly on this stable header.
                if running, header.headerReceivedTokens == nil, let summary = newest[turn] {
                    header.headerReceivedTokens = summary.receivedTokens
                    header.headerReceivedSettles = summary.receivedSettles
                }
                append(header)
                if running, !isExpanded(turn), var process = lastContent[turn] {
                    process.id = ChatTranscript.rowID(forProcess: turn)
                    append(process)
                }
                continue
            }
            if case .thinking = item.role, let turn = item.turnMessageID,
               headed.contains(turn), !isExpanded(turn)
            {
                continue
            }
            append(item)
        }
        finishOutput(includeLive: true)
        return visible
    }
}
