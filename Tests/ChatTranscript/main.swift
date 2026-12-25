import ApelinCore
import ApelinProtocol
import Foundation

func event(_ seq: UInt64, _ kind: String, _ values: [String: JSONValue] = [:]) -> TaskEvent {
    TaskEvent(seq: EventSeq(seq), kind: kind, time: Date(timeIntervalSince1970: Double(seq)), payload: .object(values))
}

// 时间轴只占用经过的墙钟时段，并行工具和等待审批不能重复计算。
do {
    let log = [event(1, "prompt", ["id": .string(UUID().uuidString)]), event(2, "messageStarted"),
               event(3, "thinking"), event(4, "toolCall", ["id": .string("a"), "tool": .string("file_read")]),
               event(4, "toolCall", ["id": .string("b"), "tool": .string("file_edit")]),
               event(5, "approvalRequested", ["approvalID": .string("wait")]),
               event(8, "approvalResolved", ["approvalID": .string("wait")]),
               event(9, "toolResult", ["id": .string("a")]), event(10, "toolResult", ["id": .string("b")]),
               event(11, "messageStarted"), event(12, "text", ["text": .string("收到")]),
               event(14, "finished", ["reason": .string("completed")])]
    let rows = ChatTranscript(events: log) { _ in nil }.messages
    let stats = rows.compactMap { $0.turnStats }.first!
    precondition(stats.toolCalls == 2 && stats.modelStarts == 2 && stats.usageReports == 0)
    let timeline = stats.timeline!
    precondition(timeline == rows.compactMap { $0.taskSummary?.timeline }.first)
    precondition(timeline.steps.contains { $0.phase == .approval && $0.end - $0.start == 3 })
    precondition(timeline.steps.contains { $0.phase == .parallel(2) })
    precondition(timeline.steps.contains { $0.phase == .tool("file_read") && $0.end == $0.start })
    precondition(timeline.steps.reduce(0.0) { $0 + ($1.end - $1.start) } == 13)
    let edges = timeline.edges
    precondition(edges.first == 0 && edges.last == 1 && zip(edges, edges.dropFirst()).allSatisfy { $0.0 < $0.1 })
}

// 断线时工具可能没有结果；恢复和新回复不能继续计入旧工具时长。
do {
    let log = [event(1, "prompt", ["id": .string(UUID().uuidString)]),
               event(2, "toolCall", ["id": .string("pending"), "tool": .string("file_find")]),
               event(3, "waitingForNetwork"), event(5, "reconnecting"), event(6, "messageStarted"),
               event(7, "text", ["text": .string("恢复")]), event(8, "turnStopAccepted"),
               event(9, "finished", ["reason": .string("aborted")]), event(10, "usage", ["output": .number(0)])]
    let rows = ChatTranscript(events: log) { _ in nil }.messages
    let timeline = rows.compactMap { $0.taskSummary?.timeline }.first!
    precondition(timeline.steps.map(\.phase) == [.waiting, .tool("file_find"), .offline, .reconnecting, .waiting, .replying])
    precondition(timeline.steps.last?.end == 7 && rows.compactMap(\.turnStats).last?.usageReports == 1)
}

// 并行快照只给出四个图标；重复 ID 不占新槽，同名不同 ID 不合并，结果按 ID 补位。
do {
    let chat = UUID()
    var display = ChatTaskDisplay()
    var progress = ChatTaskProgress()
    var offset = 0
    func send(_ kind: String, _ id: String, name: String = "file_read") {
        offset += 1
        let item = event(UInt64(offset), kind, ["id": .string(id), "tool": .string(name)])
        progress.apply(item, offset: offset, inTurn: true)
        display.update(chat: chat, progress: progress, count: offset, busy: true, sending: false,
                       stopped: false, ended: false, now: item.time)
    }
    func positions() -> [Int] { display.snapshot?.squad.map(\.offset) ?? [] }
    send("prompt", UUID().uuidString)
    for id in ["a", "b", "c", "d", "e", "f"] { send("toolCall", id) }
    precondition(positions() == [2, 3, 4, 5] && display.snapshot?.phase == .parallel(6))
    send("toolCall", "a")
    send("toolCallPreparing", "g")
    precondition(positions() == [2, 3, 4, 5] && display.snapshot?.phase == .parallel(6))
    send("toolResult", "b")
    precondition(positions() == [2, 6, 4, 5])
    send("toolResult", "c")
    precondition(positions() == [2, 6, 7, 5])
    send("toolResult", "a")
    precondition(positions() == [5, 6, 7])
    send("toolResult", "f")
    send("toolResult", "d")
    precondition(positions() == [6] && display.snapshot?.phase == .tool("file_read"))
    send("toolResult", "e")
    precondition(positions().isEmpty && display.snapshot?.phase == .next)
    send("toolCall", "e", name: "extension_custom")
    precondition(positions() == [offset])
    send("reconnecting", "")
    precondition(positions().isEmpty && progress.squad(after: []).isEmpty)
}

// 百次彩蛋去重、重排及离场不补播，下一轮从零计数。
do {
    let chat = UUID()
    var progress = ChatTaskProgress()
    var display = ChatTaskDisplay()
    func apply(_ n: Int, _ kind: String, _ id: String) {
        let e = event(UInt64(n), kind, ["id": .string(id), "tool": .string("file_read")])
        progress.apply(e, offset: n, inTurn: true)
        display.update(chat: chat, progress: progress, count: n, busy: true, sending: false,
                       stopped: false, ended: false, now: e.time)
    }
    apply(1, "prompt", UUID().uuidString)
    for n in 2 ... 100 { apply(n, "toolCall", String(n)) }
    apply(101, "toolResult", "2")
    apply(102, "toolCall", "2")
    apply(103, "toolCallPreparing", "new")
    let before = display.snapshot!
    precondition(progress.hundredthCall == nil)
    apply(104, "toolCall", "new")
    let crossing = display.snapshot!
    precondition(crossing.crossedHundred(from: before, since: before.latest))
    precondition(!crossing.crossedHundred(from: nil, since: before.latest))
    precondition(!crossing.crossedHundred(from: before, since: crossing.latest.addingTimeInterval(1)))
    apply(105, "toolCall", "another")
    precondition(!display.snapshot!.crossedHundred(from: crossing, since: before.latest))
    apply(106, "prompt", UUID().uuidString)
    precondition(progress.hundredthCall == nil && display.snapshot?.hundredthCall == nil)
}

// 增量星标不相信消息正文，保留成功构建，忽略重试中间结果并跟随撤回。
do {
    let id = UUID().uuidString
    var index = ChatHistory.Index()
    var log = [event(1, "prompt", ["id": .string(id), "text": .string("构建成功")])]
    index.extend(log)
    precondition(index.entries.last?.star == .plain)
    log += [event(2, "toolResult", ["tool": .string(AgentToolName.projectBuild.rawValue),
                                   "output": .string("{\"succeeded\":true}")]),
            event(3, "recoveryContinues"), event(4, "finished", ["reason": .string("failed")]),
            event(5, "finished", ["reason": .string("completed")])]
    index.extend(log)
    precondition(index.entries.last?.star == .built)
    log.append(event(6, "historyRewound", ["id": .string(id)]))
    index.extend(log)
    precondition(index.entries.isEmpty)
}

// 任务条只跟随本轮新事件，不读取可见行，也不受排队、分叉或其它会话影响。
do {
    let chat = UUID()
    var display = ChatTaskDisplay()
    var events = [event(1, "prompt"), event(2, "thinking"), event(3, "text", ["text": .string("回复")])]
    func progress() -> ChatTaskProgress { ChatTranscript(events: events) { _ in nil }.taskProgress }
    func update(_ time: Double, _ busy: Bool = true, _ override: ChatTaskProgress.Phase? = nil) {
        display.update(chat: chat, progress: progress(), count: events.count, busy: busy, sending: false,
                       stopped: false, ended: false, override: override, now: Date(timeIntervalSince1970: time))
    }
    update(4)
    precondition(display.snapshot?.phase == .replying)
    precondition(display.snapshot?.started == Date(timeIntervalSince1970: 1))
    events += [event(4, "received"), event(5, "pendingQueue"), event(6, "title"), event(7, "futureEvent")]
    update(34)
    precondition(display.snapshot?.quietSeconds(at: Date(timeIntervalSince1970: 33)) == nil)
    precondition(display.snapshot?.quietSeconds(at: Date(timeIntervalSince1970: 34)) == 30)
    update(36, true, .question)
    precondition(display.snapshot?.quietSeconds(at: Date(timeIntervalSince1970: 95)) == nil)
    events += [event(37, "toolCallPreparing"), event(38, "message", ["text": .string("")])]
    precondition(progress().phase == .preparingTool)
    events += [event(39, "toolCall", ["tool": .string("file_read"), "id": .string("a")]),
               event(40, "toolCall", ["tool": .string("external"), "id": .string("b")])]
    precondition(progress().phase == .parallel(2))
    events.append(event(41, "toolResult", ["id": .string("a"), "isError": .bool(true)]))
    precondition(progress().phase == .tool("external"))
    events.append(event(42, "toolResult", ["id": .string("b")]))
    precondition(progress().phase == .next)
    events += [event(43, "waitingForNetwork"), event(44, "text", ["historical": .bool(true), "text": .string("历史")])]
    precondition(progress().phase == .offline)
    events += [event(45, "reconnecting"), event(46, "compactionStarted")]
    precondition(progress().phase == .compacting)
    events += [event(47, "compactionFinished", ["outcome": .string("compacted")]),
               event(48, "recoveryContinues"), event(49, "finished", ["reason": .string("failed")])]
    update(49, false)
    precondition(display.snapshot?.phase == .retrying)
    events += [event(50, "messageStarted"), event(51, "finished", ["reason": .string("completed")])]
    update(51, false)
    precondition(display.snapshot?.phase == .completed)
    update(52, false)
    precondition(display.snapshot?.elapsedSeconds(at: Date(timeIntervalSince1970: 52)) == 50)
    update(53, false)
    precondition(display.snapshot?.phase == .completed)
    precondition(display.snapshot?.elapsedSeconds(at: Date(timeIntervalSince1970: 5000)) == 50)
    events += [event(54, "prompt"), event(55, "finished", ["reason": .string("failed")])]
    update(55, false)
    precondition(display.snapshot?.phase == .failed)
    display.update(chat: UUID(), progress: progress(), count: events.count, busy: false, sending: false,
                   stopped: false, ended: false, now: Date(timeIntervalSince1970: 56))
    precondition(display.snapshot == nil)
    update(57, false, .approval)
    precondition(display.snapshot?.phase == .approval)
    events += [event(58, "prompt"), event(59, "turnStopAccepted"), event(60, "thinking")]
    update(60, false)
    precondition(display.snapshot?.phase == .stopped)
    events += [event(61, "prompt"), event(62, TaskEvent.stateKind, ["state": .string("interrupted")])]
    precondition(progress().phase == .interrupted)
    display.update(chat: UUID(), progress: ChatTaskProgress(), count: nil, busy: true, sending: false,
                   stopped: false, ended: false, now: Date())
    precondition(display.snapshot?.phase == .working)
}

// 彩蛋只在连续可见的静默秒钟跨过阈值时触发，30 秒后保留原有警告。
do {
    let start = Date(timeIntervalSince1970: 100)
    func beat(_ phase: ChatTaskProgress.Phase, _ from: Double, _ to: Double) -> Int? {
        let task = ChatTaskDisplay.Snapshot(phase: phase, started: start, latest: start, turn: UUID())
        return task.idleBeat(from: start.addingTimeInterval(from), to: start.addingTimeInterval(to))
    }
    for phase in [ChatTaskProgress.Phase.thinking, .waiting, .working, .tool("custom"), .parallel(5), .next, .preparingTool] {
        precondition(beat(phase, 7.5, 8.5) == 0 && beat(phase, 8.5, 9.5) == nil)
        precondition(beat(phase, 18, 19) == 1 && beat(phase, 7, 20) == nil)
        precondition(beat(phase, 29, 30) == nil && beat(phase, 20, 18) == nil)
    }
    for phase in [ChatTaskProgress.Phase.offline, .replying, .question, .approval, .rootApproval, .retrying, .compacting,
                  .stopping, .stopped, .error, .failed, .interrupted, .completed] {
        precondition(beat(phase, 7, 8) == nil && beat(phase, 18, 19) == nil)
    }
}

// 折叠、展开、撤回、跨轮、重新打开：同一状态行始终位于该轮输出之后。
do {
    let turn = UUID(), next = UUID(), chat = UUID()
    var log = [event(1, "prompt", ["id": .string(turn.uuidString)]), event(2, "messageStarted"),
               event(3, "thinking", ["text": .string(" \n")])]
    var transcript = ChatTranscript(events: log) { _ in nil }
    var display = ChatTaskDisplay()
    func append(_ extra: [TaskEvent]) {
        log += extra
        transcript.append(extra) { _ in nil }
        precondition(transcript.messages == ChatTranscript(events: log) { _ in nil }.messages)
    }
    func visible(_ open: Bool) -> [ChatMessage] {
        display.update(chat: chat, progress: transcript.taskProgress, count: transcript.endEvent,
                       busy: transcript.isWorking, sending: false, stopped: false, ended: false,
                       now: Date(timeIntervalSince1970: 1000))
        return ChatProcessPresentation.rows(transcript.messages, live: display.snapshot) { _ in open }
    }
    let status = ChatTranscript.rowID(forTask: turn)
    precondition(visible(false).last?.id == status)
    append([event(4, "thinking", ["text": .string("有内容")])])
    precondition(visible(true).last?.id == status && visible(false).last?.id == status)
    append([event(5, "messageDiscarded")])
    precondition(visible(true).last?.taskSummary?.phase == .reconnecting)
    append([event(6, "messageStarted"),
            event(7, "toolCall", ["tool": .string("file_read"), "id": .string("file")]),
            event(8, "toolResult", ["id": .string("file"), "output": .string("内容")]),
            event(9, "text", ["text": .string("回复")]), event(10, "messageStarted")])
    precondition(visible(true).contains { $0.trace.contains { $0.role == .tool } })
    for open in [false, true] { precondition(visible(open).last?.id == status) }
    let beforeFinish = visible(false)
    let liveTask = display.snapshot
    append([event(11, "finished", ["reason": .string("completed")])])
    for open in [false, true] {
        let rows = visible(open)
        let instant = Date(timeIntervalSince1970: 11)
        let cue = ChatProcessPresentation.completion(from: beforeFinish, to: rows, live: liveTask, since: instant)
        precondition(cue?.turn == turn && cue?.status == status)
        precondition(cue?.reply != nil && cue?.reply == rows.last(where: { $0.turnStats != nil })?.id)
        precondition(ChatProcessPresentation.completion(from: rows, to: rows, live: liveTask, since: instant) == nil)
        precondition(ChatProcessPresentation.completion(from: [], to: rows, live: nil, since: instant) == nil)
        precondition(ChatProcessPresentation.completion(from: beforeFinish, to: rows, live: liveTask,
                                                        since: instant.addingTimeInterval(1)) == nil)
        for phase in [ChatTaskProgress.Phase.failed, .interrupted, .stopped, .compacted, .unnecessary] {
            var other = rows
            other[other.count - 1].taskSummary = .init(phase: phase, started: liveTask!.started, latest: instant, turn: turn)
            precondition(ChatProcessPresentation.completion(from: beforeFinish, to: other, live: liveTask, since: instant) == nil)
        }
        var stale = rows
        stale[stale.count - 1].taskSummary = .init(phase: .completed, started: liveTask!.started.addingTimeInterval(-1),
                                                  latest: instant, turn: turn)
        precondition(ChatProcessPresentation.completion(from: beforeFinish, to: stale, live: liveTask, since: instant) == nil)
        precondition(rows.filter { $0.role == .taskStatus }.map(\.id) == [status])
        precondition(rows.last?.taskSummary?.phase == .completed)
        precondition(rows.last?.taskSummary?.elapsedSeconds(at: Date()) == 10)
        precondition(rows == ChatProcessPresentation.rows(transcript.messages) { _ in open })
        precondition(rows.contains { $0.turnStats?.seconds == 10 }, "原回复页脚保留整轮完成时长")
    }
    append([event(12, "prompt", ["id": .string(next.uuidString)])])
    let rows = visible(false)
    precondition(rows.last?.turnMessageID == next && rows.last?.role == .taskStatus)
    precondition(rows.firstIndex(where: { $0.id == status })! + 1 == rows.firstIndex(where: { $0.id == next })!)
    append([event(13, "turnStopAccepted"), event(14, "finished", ["reason": .string("completed")])])
    let stoppedRows = ChatProcessPresentation.rows(transcript.messages) { _ in false }
    precondition(stoppedRows.last?.taskSummary?.phase == .stopped)
    precondition(stoppedRows.last?.taskSummary?.elapsedSeconds(at: Date()) == 1)
    append([event(15, "prompt", ["id": .string(UUID().uuidString)]),
            event(16, "finished", ["reason": .string("failed")])])
    let failedRows = ChatProcessPresentation.rows(transcript.messages) { _ in false }
    precondition(failedRows.last?.taskSummary?.phase == .failed)
    precondition(failedRows.filter { $0.role == .taskStatus }.count == 3)

    var queued = ChatMessage(role: .user, text: "排队消息")
    queued.isQueued = true
    let queuedAt = Date(timeIntervalSince1970: 20)
    let queuedSnapshot = ChatTaskDisplay.Snapshot(phase: .queued, started: queuedAt, latest: queuedAt, turn: nil)
    let queuedRows = ChatProcessPresentation.rows([queued], live: queuedSnapshot) { _ in false }
    precondition(queuedRows.first?.isQueued == true && queuedRows.last?.role == .taskStatus,
                 "排队消息之后才显示等待状态")
}

// 本地操作与回执交错时，不能把新一轮的时间或结束状态归到旧消息。
do {
    let chat = UUID(), turn = UUID()
    var display = ChatTaskDisplay()
    var transcript = ChatTranscript(events: [event(1, "prompt", ["id": .string(turn.uuidString)])]) { _ in nil }
    func show(_ time: Double, busy: Bool = false, sending: Bool = false, queued: Bool = false,
              overlay: ChatTaskProgress.Phase? = nil, result: ChatTaskProgress.Phase? = nil) {
        display.update(chat: chat, progress: transcript.taskProgress, count: transcript.endEvent,
                       busy: busy, sending: sending, stopped: false, ended: false,
                       queued: queued, override: overlay, result: result, now: Date(timeIntervalSince1970: time))
    }
    show(2, busy: true, overlay: .rootApproval)
    precondition(display.snapshot?.turn == turn)
    show(100, busy: true, overlay: .submitting)
    precondition(display.snapshot?.quietSeconds(at: Date(timeIntervalSince1970: 101)) == nil)
    transcript.append([event(101, "finished", ["reason": .string("completed")])]) { _ in nil }
    show(101, overlay: .submitting)
    precondition(display.snapshot?.phase == .submitting)
    show(102)
    precondition(display.snapshot?.phase == .completed)
    show(104)
    precondition(display.snapshot?.phase == .completed && display.snapshot?.turn == turn)
    precondition(display.snapshot?.elapsedSeconds(at: Date(timeIntervalSince1970: 999)) == 100)
    show(105, sending: true)
    precondition(display.snapshot?.phase == .sending)
    show(106, result: .sendFailed)
    precondition(display.snapshot?.phase == .sendFailed)
    show(109, queued: true)
    precondition(display.snapshot?.phase == .queued && display.snapshot?.turn == nil)
    show(110)
    precondition(display.snapshot == nil)
    transcript.append([event(111, "prompt"), event(112, "thinking")]) { _ in nil }
    show(112, busy: true, queued: true)
    precondition(display.snapshot?.phase == .thinking)
    transcript.append([event(113, "finished", ["reason": .string("aborted")])]) { _ in nil }
    show(113, overlay: .stopping)
    show(114)
    precondition(display.snapshot?.phase == .stopped)
    transcript.append([event(115, "compactionStarted"), event(116, "compactionFinished", ["outcome": .string("tooShort")])]) { _ in nil }
    show(116, overlay: .compacting)
    show(117)
    precondition(display.snapshot?.phase == .unnecessary)
}

checkStreamPresentation()
checkPendingQueuePresentation()
try checkPetHUDMirror()
checkStepHeights()
checkRowDelta()
checkDocumentHeights()
checkActivityLine()
checkWidgetIncremental()
try checkShareTransfer()

// 实时活动显示本回合的工具摘要，但不公开完整网址、命令或绝对路径。
do {
    var record = ChatRecord(summary: ChatSummary(title: "Work", lastInteraction: Date()))
    record.summary.isWorking = true
    let read = event(2, "toolCall", [
        "id": .string("read"), "tool": .string("file_read"),
        "arguments": .string(#"{"path":"Sources/Widget.swift","reason":"查看组件阶段逻辑"}"#),
    ])
    record.events = [event(1, "prompt"), read]
    let current = record.widgetCurrentTool
    precondition(current?.symbol == "doc.text.magnifyingglass")
    precondition(current?.title.contains("Sources/Widget.swift") == true)
    precondition(current?.detail == "查看组件阶段逻辑")

    record.events.append(event(3, "toolCall", [
        "id": .string("shell"), "tool": .string("shell_run"),
        "arguments": .string(#"{"command":"private command"}"#),
    ]))
    precondition(record.widgetCurrentTool?.symbol == "terminal")
    precondition(record.widgetCurrentTool?.title.contains("private command") == false)
    record.events.append(event(4, "toolResult", ["id": .string("shell")]))
    precondition(record.widgetCurrentTool == current)
    record.events.append(event(5, "toolResult", ["id": .string("read")]))
    precondition(record.widgetCurrentTool == nil)

    for end in [event(3, "finished"), event(3, "prompt"), event(3, TaskEvent.stateKind, ["state": .string("interrupted")])] {
        record.events = [event(1, "prompt"), read, end]
        precondition(record.widgetCurrentTool == nil)
    }
    record.events = [event(1, "toolCall", [
        "id": .string("old"), "tool": .string("file_read"), "historical": .bool(true),
    ])]
    precondition(record.widgetCurrentTool == nil)
    record.events = [event(1, "toolCall", [
        "id": .string("absolute"), "tool": .string("file_read"),
        "arguments": .string(#"{"path":"/private/folder/secret.txt"}"#),
    ])]
    precondition(record.widgetCurrentTool?.symbol == "doc.text.magnifyingglass")
    precondition(record.widgetCurrentTool?.title.contains("secret.txt") == false)
    let fetch = event(2, "toolCall", [
        "id": .string("fetch"), "tool": .string("apelin_web_fetch"),
        "arguments": .string(#"{"url":"https://github.com/private?token=private-value","reason":"读取发布说明"}"#),
    ])
    record.events = [event(1, "prompt"), fetch, event(3, "message", ["text": .string(" \n ")])]
    precondition(record.widgetProgress?.stage == .tool, "空正文不能把工具改成正在回答")
    precondition(record.widgetProgress?.title.contains("github.com") == true)
    precondition(record.widgetProgress?.title.contains("private") == false)
    precondition(record.widgetProgress?.detail == "读取发布说明")
    record.events.append(event(4, "toolResult", ["id": .string("fetch")]))
    precondition(record.widgetRecentTools().first?.detail == "读取发布说明", "同批完成的短调用仍有记录")
    record.events.append(event(5, "finished"))
    precondition(record.widgetRecentTools(completed: true).first?.title.contains("github.com") == true)

    record.events = [event(1, "prompt"), event(2, "toolCall", [
        "id": .string("mode"), "tool": .string("apelin_run_mode"),
        "arguments": .string(#"{"mode":"build","why":"开始实现签到页改版"}"#),
    ])]
    precondition(record.widgetProgress?.title == "Switch to build mode")
    precondition(record.widgetProgress?.detail == "开始实现签到页改版")
    record.events.append(event(3, "approvalRequested", [
        "approvalID": .string("mode-approval"), "tool": .string("apelin_run_mode"),
        "arguments": .string(#"{"mode":"build","why":"开始实现签到页改版"}"#),
    ]))
    precondition(record.widgetProgress?.stage == .waitingForApproval)
    precondition(record.widgetProgress?.detail == "开始实现签到页改版")

    record.summary.isWorking = false
    precondition(record.widgetCurrentTool == nil)

    let legacy = try JSONEncoder().encode(ChatWidgetSnapshot.empty)
    var snapshot = try JSONDecoder().decode(ChatWidgetSnapshot.self, from: legacy)
    precondition(snapshot.currentTool == nil && snapshot.recentTools.isEmpty)
    snapshot.currentTool = current
    snapshot.recentTools = [current].compactMap { $0 }
    let encoded = try JSONEncoder().encode(snapshot)
    let decoded = try JSONDecoder().decode(ChatWidgetSnapshot.self, from: encoded)
    precondition(decoded == snapshot)
}

// 应用内、实时活动当前步骤和最近工具必须使用同一图标规则。
do {
    var record = ChatRecord(summary: ChatSummary(title: "图标一致性", lastInteraction: Date()))
    record.summary.isWorking = true
    let names = AgentToolName.allCases.map(\.rawValue) + Array(AgentToolName.legacyNames.keys) + ["mcp__test__unknown"]
    for name in names {
        let expected = ToolSymbol.name(for: name)
        record.events = [event(1, "prompt"), event(2, "toolCall", [
            "id": .string("icon"), "tool": .string(name),
            "arguments": .string(#"{"path":".gitignore"}"#),
        ])]
        precondition(record.widgetCurrentTool?.symbol == expected, "当前工具图标不一致：\(name)")
        precondition(record.widgetProgress?.symbol == expected, "当前步骤图标不一致：\(name)")
        record.events.append(event(3, "toolResult", ["id": .string("icon")]))
        precondition(record.widgetRecentTools().first?.symbol == expected, "最近工具图标不一致：\(name)")
    }
    precondition(ChatTranscript.toolTitle("file_extract", values: nil) == String(localized: "Unpack an archive"))
    precondition(ToolSymbol.name(for: "file_extract") == ToolSymbol.name(for: "mcp__test__unknown"), "新工具保持既有兜底图标")
    for name in ["file_read", "file_grep", "file_find", "read_file", "grep", "find"] {
        precondition(ToolSymbol.name(for: name) == "doc.text.magnifyingglass", "读取和搜索文件使用文件放大镜图标")
    }
    for name in ["apelin_sdk_read_header", "apelin_sdk_analyze_framework", "framework_header", "analyze_framework"] {
        precondition(ToolSymbol.name(for: name) == "gearshape.2", "读取 SDK 使用齿轮图标")
    }
}

// 实时活动不能把「还没连上」说成「在思考」：连接、压缩和停止各自成阶段。
do {
    var record = ChatRecord(summary: ChatSummary(title: "重连", lastInteraction: Date()))
    record.summary.isWorking = true
    let prompt = event(1, "prompt")
    func progress(_ tail: [TaskEvent], run: ChatRunState? = nil) -> ChatWidgetProgress? {
        record.events = [prompt] + tail
        record.run = run
        return record.widgetProgress
    }

    let reconnecting = progress([event(2, "reconnecting")])
    precondition(reconnecting?.stage == .reconnecting && reconnecting?.symbol == "arrow.triangle.2.circlepath",
                 "a request being made again is not thinking")
    precondition(reconnecting?.title == "Reconnecting…" && reconnecting?.hidesToolAndPreview == true)

    let offline = progress([event(2, "reconnecting"), event(3, "waitingForNetwork")])
    precondition(offline?.stage == .waitingForNetwork && offline?.symbol == "wifi.exclamationmark")
    precondition(offline?.title == "Waiting for Network…")

    // 请求真的又发出去了：连接提示让位给这一轮在做的事。
    for resumed in ["messageStarted", "thinking", "text", "toolCallPreparing"] {
        precondition(progress([event(2, "waitingForNetwork"), event(3, resumed, ["text": .string("继续")])])?.stage != .waitingForNetwork,
                     "\(resumed) clears the wait")
    }
    // 一个等结果的调用回来了，也说明已经连上。
    let resolvedCall = progress([
        event(2, "toolCall", ["id": .string("c"), "tool": .string("file_read")]),
        event(3, "waitingForNetwork"), event(4, "toolResult", ["id": .string("c")]),
    ])
    precondition(resolvedCall?.stage != .waitingForNetwork)

    let compacting = progress([event(2, "compactionStarted")])
    precondition(compacting?.stage == .compacting && compacting?.symbol == "rectangle.compress.vertical")
    precondition(compacting?.hidesToolAndPreview == false)
    let compacted = progress([event(2, "compactionStarted"), event(3, "compactionFinished")])
    precondition(compacted?.stage != .compacting, "a finished compaction is not running")

    let stopping = progress([event(2, "messageStarted")], run: .stopping)
    precondition(stopping?.stage == .stopping && stopping?.symbol == "stop.circle.fill")
    precondition(stopping?.hidesToolAndPreview == true)
    precondition(record.widgetChat(projectName: nil).status == .stopping, "the row status matches the stopping phase")

    // 前面还有一轮时，本轮的进度不能被上一轮的结束事件清掉（这就是
    // 「只有第一轮能看到思考内容」的由来）。
    record.run = nil
    record.events = [
        event(1, "prompt"), event(2, "message", ["text": .string("上一轮的回答")]),
        event(3, "finished", ["reason": .string("completed")]),
        event(4, "prompt"), event(5, "messageStarted"),
        event(6, "thinking", ["text": .string("先看项目结构")]),
    ]
    let second = record.widgetProgress
    precondition(second?.stage == .thinking && second?.detail == "先看项目结构",
                 "a later turn still shows its own thinking")
    // 提问本身不是思考内容：刚发出、模型还没产出时不编造详情。
    record.events = [
        event(1, "prompt"), event(2, "finished", ["reason": .string("completed")]),
        event(3, "prompt", ["text": .string("帮我改一下这个文件")]),
    ]
    let justSent = record.widgetProgress
    precondition(justSent?.stage == .thinking && justSent?.detail == nil, "the reader's own words are not thinking")

    precondition(progress([event(2, "reconnecting"), event(3, "finished")]) == nil, "a finished turn shows nothing")
    precondition(progress([event(2, "reconnecting"), event(3, TaskEvent.stateKind,
                                                          ["state": .string(TaskState.interrupted.rawValue)])]) == nil)
    record.summary.isWorking = false
    precondition(progress([event(2, "reconnecting")]) == nil, "so does a conversation at rest")
}

// 工具没结束时不闪回旧思考；结果只结束对应的调用。
do {
    var record = ChatRecord(summary: ChatSummary(title: "阶段切换", lastInteraction: Date()))
    record.summary.isWorking = true
    record.events = [event(1, "prompt"), event(2, "thinking", ["text": .string("旧思考")])]
    let thinkingSignal = record.widgetStepSignal
    record.events.append(event(3, "thinking", ["text": .string("，继续")]))
    precondition(record.widgetStepSignal == thinkingSignal, "同一段正文不绕过节流")
    record.events.append(event(4, "toolCallPreparing"))
    precondition(record.widgetProgress?.stage == .tool && record.widgetProgress?.detail == nil)
    let preparingSignal = record.widgetStepSignal
    record.events.append(event(5, "toolCall", ["id": .string("read"), "tool": .string("file_read")]))
    let reading = record.widgetProgress
    let readingSignal = record.widgetStepSignal
    precondition(reading?.stage == .tool && reading?.symbol == "doc.text" && readingSignal != preparingSignal)
    record.events.append(event(6, "contextUsage"))
    precondition(record.widgetProgress == reading && record.widgetStepSignal == readingSignal)
    record.events.append(event(7, "toolCall", ["id": .string("find"), "tool": .string("file_find")]))
    precondition(record.widgetProgress?.symbol == "magnifyingglass" && record.widgetStepSignal != readingSignal)
    record.events.append(event(8, "toolResult", ["id": .string("find")]))
    precondition(record.widgetProgress == reading, "并行搜索返回后仍有读取在运行")
    record.events.append(event(9, "toolResult", ["id": .string("read")]))
    precondition(record.widgetProgress?.stage == .waitingForNextStep && record.widgetProgress?.detail == nil)
    let waitingSignal = record.widgetStepSignal
    record.events.append(event(10, "thinking", ["text": .string("新思考")]))
    precondition(record.widgetProgress?.stage == .thinking && record.widgetProgress?.detail == "新思考")
    precondition(record.widgetStepSignal != waitingSignal)
    record.events.append(event(11, "text", ["text": .string("正在回答")]))
    precondition(record.widgetProgress?.stage == .replying && record.widgetProgress?.detail == "正在回答")
    record.events.append(event(12, "finished"))
    precondition(record.widgetProgress == nil)
}

// 被收回的回答消失时留一行说明，而不是凭空不见、再从头出现。
do {
    let events = [
        event(1, "prompt"), event(2, "messageStarted"),
        event(3, "text", ["text": .string("写到一半")]),
        event(4, "messageDiscarded"),
        event(5, "messageStarted"), event(6, "text", ["text": .string("写完了")]),
    ]
    let rows = ChatTranscript(events: events) { _ in nil }.messages
    precondition(rows.contains { $0.failure?.title == "Reply Interrupted" }, "the take-back leaves a note")
    precondition(!rows.contains { $0.text == "写到一半" }, "and the abandoned text is gone")
    precondition(rows.contains { $0.text == "写完了" }, "the reply asked again is the one shown")
}

// 实时活动的回答预览取自当前助手消息，且批次结果与历史失败隔离。
do {
    var record = ChatRecord(summary: ChatSummary(title: "日期", lastInteraction: Date()))
    record.summary.isWorking = true
    record.events = [event(1, "prompt"), event(2, "thinking", ["text": .string("推理不展示")])]
    precondition(record.widgetReply(completed: false) == nil)
    record.events += [event(3, "messageStarted"), event(4, "text", ["text": .string("今天是")]),
                      event(5, "text", ["text": .string("星期二。\n下一行")])]
    precondition(record.widgetReply(completed: false) == "今天是星期二。 下一行")
    record.events += [event(6, "message", ["text": .string("今天是星期二。")]),
                      event(7, "finished", ["reason": .string("completed")])]
    record.summary.isWorking = false
    precondition(record.widgetReply(completed: true) == "今天是星期二。")
    let single = ChatActivityBatch(turns: record.widgetTurns)
    precondition(single.outcome == .succeeded && single.finalChatID == record.summary.id)
    record.events += [event(8, "prompt"), event(9, "messageDiscarded")]
    precondition(record.widgetReply(completed: true) == nil)
    precondition(record.widgetReply(completed: false) == nil)

    let oldID = UUID(), earlierID = UUID(), latestID = UUID()
    func turn(_ id: UUID, _ start: TimeInterval, _ end: TimeInterval?,
              _ outcome: ChatWidgetSnapshot.BatchOutcome?) -> ChatActivityBatch.Turn {
        .init(chatID: id, start: Date(timeIntervalSince1970: start),
              end: end.map(Date.init(timeIntervalSince1970:)), outcome: outcome)
    }
    let old = turn(oldID, 1, 2, .failed)
    let failed = turn(earlierID, 3, 5, .failed)
    let running = turn(latestID, 4, nil, nil)
    let finished = turn(latestID, 4, 6, .succeeded)
    let ongoingBatch = ChatActivityBatch(turns: [old, failed, running])
    precondition(ongoingBatch.chatIDs == [earlierID, latestID] && ongoingBatch.outcome == nil)
    let failedBatch = ChatActivityBatch(turns: [old, failed, finished])
    precondition(failedBatch.outcome == .failed && failedBatch.finalChatID == earlierID)
    let successfulBatch = ChatActivityBatch(turns: [old, finished])
    precondition(successfulBatch.outcome == .succeeded && successfulBatch.finalChatID == latestID)
    precondition(ChatActivityBatch(turns: [old, turn(latestID, 4, 6, .stopped)]).outcome == .stopped)

    let bridgeID = UUID()
    let bridge = turn(bridgeID, 4, 8, .succeeded)
    let newest = turn(latestID, 7, 9, .succeeded)
    let handoff = ChatActivityBatch(turns: [newest, old, failed, bridge])
    precondition(handoff.chatIDs == [earlierID, bridgeID, latestID] && handoff.outcome == .failed)
    let nextBatch = ChatActivityBatch(turns: [newest, old, failed, bridge, turn(latestID, 10, 11, .succeeded)])
    precondition(nextBatch.chatIDs == [latestID] && nextBatch.outcome == .succeeded)
}

// 回答片段不改变焦点；正在展示的会话完成和其他会话请求审批都会改变焦点。
do {
    var first = ChatRecord(summary: ChatSummary(title: "先运行", lastInteraction: Date(timeIntervalSince1970: 10)))
    var second = ChatRecord(summary: ChatSummary(title: "后运行", lastInteraction: Date(timeIntervalSince1970: 20)))
    first.summary.isWorking = true
    second.summary.isWorking = true
    first.events = [event(1, "prompt")]
    second.events = [event(2, "prompt")]
    let before = Set([first.widgetFocus, second.widgetFocus].compactMap { $0 })
    second.events.append(event(3, "text", ["text": .string("回答片段")]))
    precondition(Set([first.widgetFocus, second.widgetFocus].compactMap { $0 }) == before)

    first.events.append(event(4, "approvalRequested", ["approvalID": .string("a1"), "tool": .string("file_read")]))
    precondition(first.widgetFocus?.approvalID == "a1")
    func activity() -> ChatWidgetSnapshot {
        ChatWidgetSnapshot(chats: [first, second].map {
            (chat: $0.widgetChat(projectName: nil), updated: $0.summary.lastInteraction)
        }).inProgress
    }
    precondition(activity().mostUrgent?.id == first.summary.id.uuidString)
    first.events.append(event(5, "approvalResolved", ["approvalID": .string("a1")]))
    precondition(Set([first.widgetFocus, second.widgetFocus].compactMap { $0 }) == before)
    precondition(activity().mostUrgent?.id == second.summary.id.uuidString)

    second.events.append(event(6, "finished", ["reason": .string("completed")]))
    second.summary.isWorking = false
    precondition(second.widgetFocus == nil)
    let handoff = activity()
    precondition(handoff.inProgressCount == 1 && handoff.mostUrgent?.id == first.summary.id.uuidString)
    precondition(handoff.mostUrgent?.link == ApelinLink.conversation(first.summary.id.uuidString).url)
}

let userID = UUID()
let events = [
    event(1, "prompt", ["id": .string(userID.uuidString), "text": .string("Make a change")]),
    event(2, "messageStarted"), event(3, "thinking", ["text": .string("A supplied reasoning summary")]),
    event(4, "toolCall", ["id": .string("t1"), "tool": .string("file_read"), "arguments": .string("{\"path\":\"README.md\"}")]),
    event(5, "toolResult", ["id": .string("t1"), "output": .string("file content")]),
    event(6, "approvalRequested", ["approvalID": .string("a1"), "tool": .string("shell_run"), "arguments": .string("{}")]),
    event(7, "approvalResolved", ["approvalID": .string("a1"), "decision": .string("deny")]),
    event(8, "messageStarted"), event(9, "text", ["text": .string("Partial")]),
    event(10, "message", ["text": .string("Final text")]), event(11, "finished"),
]
let transcript = ChatTranscript(events: events) { _ in nil }
precondition(!transcript.isWorking)
precondition(transcript.messages.first?.id == userID)
precondition(transcript.messages.filter { $0.role == .assistant }.map(\.text) == ["Final text"])
precondition(!transcript.messages.contains { $0.role == .tool })
precondition(!transcript.messages.contains { $0.role.isApproval })
precondition(transcript.messages.flatMap(\.trace).first { $0.role.isApproval }?.role == .approval(.deny))
precondition(transcript.messages.contains { $0.role == .thinking(seconds: 3, tools: 1) })
precondition(transcript.messages.map(\.id) == ChatTranscript(events: events) { _ in nil }.messages.map(\.id))
precondition(ChatTranscript(events: Array(events.prefix(6))) { _ in nil }.messages.contains { $0.role.needsApproval })
precondition(ChatTranscript(events: Array(events.prefix(9))) { _ in nil }.isWorking)
let toolLoop = [
    event(1, "messageStarted"), event(2, "thinking", ["text": .string("First thought")]),
    event(3, "toolCall", ["id": .string("t1"), "tool": .string("file_list")]),
    event(4, "toolResult", ["id": .string("t1")]), event(4, "message", ["text": .string("")]),
    event(5, "messageStarted"), event(6, "thinking", ["text": .string("Second thought")]),
    event(7, "toolCall", ["id": .string("t2"), "tool": .string("file_read")]),
    event(8, "messageStarted"), event(9, "message", ["text": .string("Answer")]), event(10, "finished"),
]
let combined = ChatTranscript(events: toolLoop) { _ in nil }.messages
precondition(combined.count == 2)
precondition(combined[0].role == .thinking(seconds: 5, tools: 2))
precondition(combined[0].text == "First thought\n\nSecond thought")
precondition(combined[0].trace.filter { $0.role == .tool }.count == 2)
precondition(combined[0].trace.first { $0.role == .tool }?.detail != nil)
precondition(combined[1].role == .assistant && combined[1].text == "Answer")
let artifactPrompt = UUID()
let pendingBuildEvents = [
    event(1, "prompt", ["id": .string(artifactPrompt.uuidString), "text": .string("构建项目")]),
    event(2, "toolResult", [
        "tool": .string(AgentToolName.projectBuild.rawValue),
        "output": .string("{\"succeeded\":true,\"artifacts\":[{\"id\":\"artifact-1\",\"kind\":\"package\",\"name\":\"hello.deb\",\"digest\":\"abc\"}] }"),
    ]),
]
let pendingBuild = ChatTranscript(events: pendingBuildEvents) { _ in nil }
precondition(!pendingBuild.messages.contains(where: \.isGeneratedFiles), "构建结束前不显示产物")
let successfulBuildWithoutSummary = ChatTranscript(events: pendingBuildEvents + [event(3, "finished")]) { _ in nil }
precondition(!successfulBuildWithoutSummary.messages.contains(where: \.isGeneratedFiles), "回合结束但没有最终答复时仍隐藏构建产物")
let completedBuildEvents = pendingBuildEvents + [
    event(3, "message", ["text": .string("构建完成，产物已准备好。")]),
    event(4, "finished"),
]
let successfulBuild = ChatTranscript(events: completedBuildEvents) { _ in nil }
let interleavedSummaryMessages = ChatTranscript(events: pendingBuildEvents + [
    event(3, "messageStarted"),
    event(4, "text", ["text": .string("  ")]),
    event(5, "thinking", ["text": .string("仍在整理过程。")]),
    event(6, "message", ["text": .string("构建完成，产物已准备好。")]),
    event(7, "finished"),
]) { _ in nil }.messages
let interleavedFilesIndex = interleavedSummaryMessages.firstIndex(where: \.isGeneratedFiles)
let interleavedReplyIndex = interleavedSummaryMessages.lastIndex(where: \.isReply)
precondition(
    interleavedFilesIndex != nil && interleavedReplyIndex != nil && interleavedFilesIndex! > interleavedReplyIndex!,
    "最终回复行后有 thinking 行时仍展示产物，并保持在最终回复之后",
)
let artifactMessage = successfulBuild.messages.first { $0.text.contains("apelin-artifact://share/artifact-1") }
precondition(artifactMessage?.text == String(localized: "Files generated this turn:") + "\n\n[hello.deb](apelin-artifact://share/artifact-1)", "最终答复和回合均完成后展示构建产物")
let rebuiltArtifactMessage = ChatTranscript(events: completedBuildEvents) { _ in nil }.messages.first { $0.text.contains("apelin-artifact://share/artifact-1") }
precondition(artifactMessage?.id == rebuiltArtifactMessage?.id, "artifact link identity survives transcript rebuild")
let summaryBeforeBuild = ChatTranscript(events: [
    event(1, "prompt", ["id": .string(UUID().uuidString), "text": .string("构建项目")]),
    event(2, "message", ["text": .string("我正在构建。")]),
    event(3, "toolResult", [
        "tool": .string(AgentToolName.projectBuild.rawValue),
        "output": .string("{\"succeeded\":true,\"artifacts\":[{\"id\":\"artifact-before-summary\",\"kind\":\"package\",\"name\":\"hello.deb\",\"digest\":\"abc\"}] }"),
    ]),
    event(4, "finished"),
]) { _ in nil }
precondition(!summaryBeforeBuild.messages.contains(where: \.isGeneratedFiles), "构建后没有最终总结时不展示产物")
let failedBuild = ChatTranscript(events: [
    event(1, "toolResult", [
        "tool": .string(AgentToolName.projectBuild.rawValue),
        "output": .string("{\"succeeded\":false,\"artifacts\":[{\"id\":\"artifact-1\",\"name\":\"hello.deb\"}] }"),
    ]),
]) { _ in nil }
precondition(!failedBuild.messages.contains { $0.text.contains("apelin-artifact://share/") }, "failed builds do not expose artifact links")
print("ok: successful build artifacts appear as stable transcript links")

// 同一回合每个 bootstrap 只保留最后一次成功构建的链接。
do {
    let result: (UInt64, String, String) -> TaskEvent = { seq, id, target in
        event(seq, "toolResult", [
            "tool": .string(AgentToolName.projectBuild.rawValue),
            "output": .string("{\"succeeded\":true,\"artifacts\":[{\"id\":\"\(id)\",\"name\":\"\(id).deb\",\"bootstrap\":\"\(target)\"}] }"),
        ])
    }
    let events = [
        event(1, "prompt", ["id": .string(UUID().uuidString), "text": .string("分别构建各目标")]),
        result(2, "rootless-old", "rootless"),
        result(3, "roothide-only", "roothide"),
        result(4, "rootless-last", "rootless"),
        event(5, "message", ["text": .string("构建完成。")]),
        event(6, "finished"),
    ]
    let footer = ChatTranscript(events: events) { _ in nil }.messages.first(where: \.isGeneratedFiles)
    precondition(footer?.text.contains("rootless-last") == true, "同目标保留最后一个产物")
    precondition(footer?.text.contains("rootless-old") == false, "同目标旧产物不再显示")
    precondition(footer?.text.contains("roothide-only") == true, "另一构建目标仍保留")

    let sameBuild = ChatTranscript(events: [
        event(1, "prompt", ["id": .string(UUID().uuidString), "text": .string("重叠构建结果")]),
        event(2, "toolResult", [
            "tool": .string(AgentToolName.projectBuild.rawValue),
            "output": .string("{\"succeeded\":true,\"artifacts\":[{\"id\":\"first\",\"name\":\"first.deb\",\"bootstrap\":\"rootless\"},{\"id\":\"last\",\"name\":\"last.deb\",\"bootstrap\":\"rootless\"}] }"),
        ]),
        event(3, "message", ["text": .string("构建完成。")]),
        event(4, "finished"),
    ]) { _ in nil }.messages.first(where: \.isGeneratedFiles)
    precondition(sameBuild?.text.contains("last.deb") == true && sameBuild?.text.contains("first.deb") == false,
                 "同一结果里的同目标也只保留最后一个")
}
print("通过：每个构建目标只显示最后生成的产物")

// 自动报告不切断同次交付；真实新请求、finished 和终止状态仍是边界。
do {
    let owner = UUID()
    let request = event(1, "prompt", ["id": .string(owner.uuidString), "text": .string("构建双目标")])
    func build(_ seq: UInt64, _ id: String, _ target: String) -> TaskEvent {
        event(seq, "toolResult", [
            "tool": .string(AgentToolName.projectBuild.rawValue),
            "output": .string("{\"succeeded\":true,\"artifacts\":[{\"id\":\"\(id)\",\"name\":\"\(id).deb\",\"bootstrap\":\"\(target)\"}]}"),
        ])
    }
    func report(_ seq: UInt64) -> TaskEvent {
        event(seq, "prompt", [
            "id": .string(UUID().uuidString), "from": .string("host-session"),
            "reports": seq == 4 ? .array([.object(["childSessionID": .string("child-session")])]) : .array([]),
            "text": .string("团队状态报告"),
        ])
    }
    let events = [
        request, build(2, "hide-old", "roothide"), build(3, "less", "rootless"),
        report(4), build(5, "hide-last", "roothide"), report(6),
        event(7, "messageStarted"), event(8, "text", ["text": .string("  ")]),
        event(9, "thinking", ["text": .string("整理最终说明")]),
        event(10, "message", ["text": .string("双目标已构建。")]), event(11, "finished"),
    ]
    var incremental = ChatTranscript(events: []) { _ in nil }
    for (index, item) in events.enumerated() {
        incremental.append([item]) { _ in nil }
        let replay = ChatTranscript(events: Array(events.prefix(index + 1))) { _ in nil }
        precondition(incremental.messages == replay.messages, "团队报告交错时增量与全量一致")
        if index < events.count - 1 {
            precondition(!incremental.messages.contains(where: \.isGeneratedFiles), "报告到达及最终总结流式写入期间均不提前交付")
        }
    }
    let rows = incremental.messages
    let files = rows.filter(\.isGeneratedFiles)
    precondition(files.count == 1 && rows.last?.isGeneratedFiles == true, "自动报告链在最终总结后只交付一张文件卡片")
    precondition(files[0].text.contains("hide-last") && files[0].text.contains("less.deb") && !files[0].text.contains("hide-old"), "报告之间同目标去重，双目标均保留")
    precondition(rows.filter { $0.role == .user }.count == 3, "团队报告本身不被删除")
    precondition(rows.filter { $0.role == .user && $0.isCooperating }.count == 2, "保留团队报告的协作来源标识")
    for expanded in [false, true] {
        let presented = ChatProcessPresentation.rows(rows) { _ in expanded }
        precondition(presented.last?.role == .taskStatus && presented.dropLast().last?.isGeneratedFiles == true,
                     "折叠和展开时都先交付文件，最后显示这一轮的用时")
    }
    let start = ChatHistory.start(of: events, keeping: 1)
    precondition(start == 0, "分页不能从团队报告中途截断安装包")
    let paged = ChatTranscript(events: Array(events[start...]), firstEvent: start) { _ in nil }
    precondition(paged.messages == rows, "分页重开仍保留双目标交付")

    let prefix = [
        event(1, "prompt", ["id": .string(UUID().uuidString), "text": .string("更早的一轮")]),
        event(2, "finished"),
    ]
    let windowedEvents = prefix + events
    let windowStart = ChatHistory.start(of: windowedEvents, keeping: 1)
    precondition(windowStart == prefix.count, "分页从原请求开始，既不截断报告链也不多读上一轮")
    let windowed = ChatTranscript(events: Array(windowedEvents[windowStart...]), firstEvent: windowStart) { _ in nil }
    let completeWindow = ChatTranscript(events: windowedEvents) { _ in nil }
    precondition(windowed.messages.filter(\.isGeneratedFiles) == completeWindow.messages.filter(\.isGeneratedFiles), "非零分页起点保留稳定文件标识")
    var cache = ChatTranscriptCache()
    var record = ChatRecord(summary: ChatSummary(title: "报告交付", lastInteraction: Date()))
    for (index, item) in events.enumerated() {
        record.events.append(item)
        let cached = cache.transcript(of: record, now: Date(timeIntervalSince1970: Double(index + 1)),
                                     isFollowed: { _ in true }, conversationTitle: { _ in nil }, attachment: { _ in nil })
        let rebuilt = ChatTranscript(events: record.events) { _ in nil }
        precondition(cached.messages == rebuilt.messages, "缓存逐批刷新与全量回放一致")
    }

    let next = event(12, "prompt", ["id": .string(UUID().uuidString), "text": .string("下一轮")])
    let afterNext = events + [next, event(13, "message", ["text": .string("新回复")]), event(14, "finished")]
    let nextRows = ChatTranscript(events: afterNext) { _ in nil }.messages
    precondition(nextRows.firstIndex(where: \.isGeneratedFiles)! < nextRows.firstIndex { $0.text == "下一轮" }!, "上一轮文件不得移到新用户回合")
    precondition(ChatHistory.start(of: afterNext, keeping: 1) == events.count, "真正新请求仍按正常分页计数")

    let plain = event(3, "prompt", ["id": .string(UUID().uuidString), "from": .string("other"), "text": .string("普通协作请求")])
    for boundary in [plain, event(3, "prompt", ["id": .string(UUID().uuidString), "text": .string("新用户请求")])] {
        let isolated = ChatTranscript(events: [request, build(2, "isolated", "roothide"), boundary,
            event(4, "message", ["text": .string("只回答新请求")]), event(5, "finished")]) { _ in nil }
        precondition(!isolated.messages.contains(where: \.isGeneratedFiles), "非自动报告的新请求不能继承上一轮无总结的文件")
    }
    for ending in [event(3, "finished"), event(3, TaskEvent.stateKind, ["state": .string(TaskState.interrupted.rawValue)])] {
        let isolated = ChatTranscript(events: [request, build(2, "ended", "roothide"), ending, report(4),
            event(5, "message", ["text": .string("下一次报告的回复")]), event(6, "finished")]) { _ in nil }
        precondition(!isolated.messages.contains(where: \.isGeneratedFiles), "已结束或已中断的交付不能被后来的报告复活")
    }
    precondition(!ChatHistory.isAutomaticReport(event(1, "prompt", ["from": .string("other"), "reports": .string("invalid")])), "错误的 reports 类型不识别为报告")
    precondition(!ChatHistory.isAutomaticReport(event(1, "prompt", ["reports": .array([])])), "缺少来源不识别为报告")
    var rewound = incremental
    rewound.append([event(12, "historyRewound", ["id": .string(owner.uuidString)])]) { _ in nil }
    precondition(!rewound.messages.contains(where: \.isGeneratedFiles), "回退原始请求同时撤回其报告链文件")
}
print("通过：团队报告交付连续性、流式隐藏、双目标去重、分页、回退和真实新回合隔离")

// 不同类型交付文件汇总到各轮最后；流式追加与重放得到同一分组。
do {
    let first = UUID()
    let second = UUID()
    let inserted = UUID()
    let result: [String: JSONValue] = [
        "tool": .string(AgentToolName.projectBuild.rawValue),
        "output": .string("{\"succeeded\":true,\"artifacts\":[{\"id\":\"one\",\"name\":\"hello.deb\"},{\"id\":\"photo\",\"name\":\"photo.png\"},{\"id\":\"report\",\"name\":\"report[final]*.pdf\"},{\"id\":\"data\",\"name\":\"data.json\"},{\"id\":\"archive\",\"name\":\"archive.zip\"}] }"),
    ]
    let events = [
        event(1, "prompt", ["id": .string(first.uuidString), "text": .string("生成文件")]),
        event(2, "toolResult", result),
        event(3, "steer", ["id": .string(UUID().uuidString), "text": .string("继续")]),
        event(4, "toolResult", result),
        event(5, "message", ["text": .string("第一轮完成")]),
        event(6, "finished"),
        event(7, "prompt", ["id": .string(second.uuidString), "text": .string("再生成")]),
        event(8, "toolResult", [
            "tool": .string(AgentToolName.projectBuild.rawValue),
            "output": .string("{\"succeeded\":true,\"artifacts\":[{\"id\":\"two\",\"name\":\"tool.ipa\"}]}"),
        ]),
        event(9, "message", ["text": .string("第二轮完成")]),
        event(10, "finished"),
        event(11, "prompt", ["id": .string(inserted.uuidString), "text": .string("插入一句话")]),
        event(12, "toolResult", [
            "tool": .string(AgentToolName.projectBuild.rawValue),
            "output": .string("{\"succeeded\":true,\"artifacts\":[{\"id\":\"two\",\"name\":\"tool.ipa\"}] }"),
        ]),
        event(13, "message", ["text": .string("插入后的回复")]),
        event(14, "finished"),
    ]
    let full = ChatTranscript(events: events) { _ in nil }
    let footers = full.messages.filter(\.isGeneratedFiles)
    precondition(footers.count == 2, "每轮只有一个文件尾行，不因 steer 分组")
    let firstFooter = full.messages.firstIndex(where: \.isGeneratedFiles)!
    let nextPrompt = full.messages.firstIndex { $0.id == second }!
    precondition(firstFooter == nextPrompt - 1 && full.messages[firstFooter - 1].text == "第一轮完成", "第一轮文件在回复之后、下一轮之前")
    let secondFooter = full.messages.firstIndex { $0.isGeneratedFiles && $0.id == footers[1].id }!
    let insertedPrompt = full.messages.firstIndex { $0.id == inserted }!
    precondition(secondFooter < insertedPrompt && full.messages[secondFooter - 1].text == "第二轮完成", "重复产物固定在第二轮首次出现的位置")
    precondition(full.messages.filter { $0.text.contains("apelin-artifact://share/two") }.count == 1, "插入回合不重复显示已出现的产物")
    precondition(["hello.deb", "photo.png", "report\\[final\\]\\*.pdf", "data.json", "archive.zip"].allSatisfy(footers[0].text.contains), "包、图片、PDF、JSON 和压缩包均按文件名呈现")
    precondition(footers[0].text.components(separatedBy: "apelin-artifact://share/one").count == 2, "重复构建事件的同一产物链接只显示一次")
    precondition(!footers[1].text.contains("hello.deb") && footers[1].text.contains("tool.ipa"), "不同回合不串文件")
    var incremental = ChatTranscript(events: []) { _ in nil }
    for (index, item) in events.enumerated() {
        incremental.append([item]) { _ in nil }
        let replay = ChatTranscript(events: Array(events.prefix(index + 1))) { _ in nil }
        precondition(incremental.messages == replay.messages, "逐事件追加与完整回放一致")
        let runningFooter = incremental.messages.last { $0.isGeneratedFiles }
        if index == 1 {
            precondition(runningFooter == nil, "构建事件到达但回合未结束时不显示文件")
        }
        if index == 4 {
            precondition(runningFooter == nil, "最终答复出现但回合未结束时仍隐藏文件")
        }
        if index == 5 {
            precondition(runningFooter != nil, "最终答复和回合均完成后显示文件")
        }
        if let runningFooter { precondition(incremental.messages.filter { $0.id == runningFooter.id }.count == 1) }
    }
    precondition(incremental.messages == full.messages)
    incremental.append([event(11, "historyRewound", ["id": .string(second.uuidString)])]) { _ in nil }
    precondition(incremental.messages.filter(\.isGeneratedFiles).count == 1, "回退时移除被撤销回合的文件")
}
print("ok: 多类型文件、回合末尾排序、链接去重、特殊文件名、回放和回退")
print("ok: chat replay, streaming replacement, hidden tools, alternating thought summaries, approval decisions and stable identities")

let noThought = ChatTranscript(events: [event(1, "messageStarted"), event(2, "message", ["text": .string("Answer")]), event(3, "finished")]) { _ in nil }
precondition(noThought.messages.count == 1 && noThought.messages[0].role == .assistant, "An empty model start is not a completed thought")
let fastThought = ChatTranscript(events: [
    TaskEvent(seq: EventSeq(1), kind: "messageStarted", time: Date(timeIntervalSince1970: 1)),
    TaskEvent(seq: EventSeq(2), kind: "thinking", time: Date(timeIntervalSince1970: 1.1), payload: .object(["text": .string("Reasoning")])),
    TaskEvent(seq: EventSeq(3), kind: "message", time: Date(timeIntervalSince1970: 1.2), payload: .object(["text": .string("Answer")])),
    event(4, "finished"),
]) { _ in nil }
precondition(fastThought.messages.count == 1 && fastThought.messages[0].role == .assistant, "Zero-second, zero-tool summaries are hidden")
precondition(!fastThought.isWorking)
let orphanTool = ChatTranscript(events: [event(1, "toolCall", ["id": .string("tool"), "tool": .string("file_list")]), event(2, "finished")]) { _ in nil }
precondition(orphanTool.messages[0].role == .thinking(seconds: 0, tools: 1), "A tool without supplied thinking still counts once")
let notified = ChatTranscript(events: [
    event(1, "toolCall", ["id": .string("n1"), "tool": .string("apelin_notification_send"), "arguments": .string("{\"body\":\"Built.\"}")]),
    event(2, "notice", ["body": .string("Built.")]),
    event(3, "toolResult", ["id": .string("n1"), "output": .string("Sent to Apelin as a notification.")]),
    event(4, "finished"),
]) { _ in nil }.messages
precondition(notified.count == 1 && notified[0].trace.map(\.text) == ["Send a notification"],
             "a notice shows only as its call, named in the trace: \(notified.flatMap(\.trace).map(\.text))")
/// 工具展示的文件保留原附件，在本轮最后用文件名链接打开预览。
precondition(ChatInlineFiles.imageReferences(in: "[hello.deb](apelin-artifact://share/artifact-1)").isEmpty,
             "a build artifact link is not resolved as a project-relative file")
let shownFiles = ChatTranscript(events: [
    event(1, "prompt", ["text": .string("Let me see the notes")]),
    event(2, "toolCall", ["id": .string("s1"), "tool": .string("file_show"), "arguments": .string("{\"paths\":[\"Docs/notes.pdf\"]}")]),
    event(3, "toolResult", ["id": .string("s1"), "output": .string("Shown to the user in this conversation: Docs/notes.pdf."), "attachments": .array([
        .object(["path": .string("Attachments/0f1e"), "name": .string("notes.pdf"), "mimeType": .string("application/pdf")]),
    ])]),
    event(4, "toolCall", ["id": .string("s2"), "tool": .string("file_show"), "arguments": .string("{\"paths\":[\"a.png\",\"b.log\"]}")]),
    event(5, "toolCall", ["id": .string("s3"), "tool": .string("file_show"), "arguments": .string("{}")]),
    event(6, "message", ["text": .string("There they are.")]),
    event(7, "finished"),
]) { item in
    ComposerAttachment(name: item.name, data: Data(item.path.utf8), isImage: item.mimeType.hasPrefix("image/"))
}.messages
precondition(shownFiles.contains { $0.role == .assistant && $0.attachments.map(\.name) == ["notes.pdf"] && !$0.attachments[0].isImage },
             "a shown PDF is a document attachment of the reply: \(shownFiles.map(\.attachments))")
precondition(!shownFiles.contains(where: \.isGeneratedFiles) && shownFiles.last?.text == "There they are.",
             "file_show attachment cards keep their original position and are not build artifact footers")
precondition(shownFiles.flatMap(\.trace).filter { $0.role == .tool }.map(\.text) == ["Show Docs/notes.pdf", "Show 2 files", "Show a file"],
             "\(shownFiles.flatMap(\.trace).map(\.text))")
print("ok: empty thoughts, subsecond reasoning, standalone tools, shown files and ended turns")

/// The approval card shows what the decision is bound to: why the gate
/// asked, a changed description's diff, then the arguments read by name
/// (through `ToolCallDetail`, as the trace sheet reads them).
let installApproval = ChatTranscript(events: [
    event(1, "prompt", ["text": .string("Install it")]),
    event(2, "approvalRequested", [
        "approvalID": .string("a2"), "tool": .string("apelin_package_install"), "arguments": .string("{\"artifact_id\":\"x\"}"),
        "reason": .string("the packaging description changed since the template or the last approval"),
        "detail": .object(["descriptionChanged": .object([
            "kind": .string("packaging"), "digest": .string("d"), "diff": .string("+postinst"),
        ])]),
    ]),
]) { _ in nil }.messages.first { $0.role.needsApproval }
precondition(installApproval?.approvalTitle == "Install the package")
let approvalDetail = installApproval?.approvalDetail ?? ""
let detailPositions = ["the packaging description changed", "+postinst", "artifact_id"]
    .compactMap { approvalDetail.range(of: $0)?.lowerBound }
precondition(
    detailPositions.count == 3 && detailPositions == detailPositions.sorted()
        && !approvalDetail.contains("{\"artifact_id\""),
    "the card names the reason, the diff, then the arguments by name, not as raw JSON: \(approvalDetail)",
)
print("ok: an approval card carries the reason and the description diff before the arguments")

/// A publication's card shows what it is bound to, the repository and each
/// package with its digest, rather than the build IDs the call named.
let publishApproval = ChatTranscript(events: [
    event(1, "prompt", ["text": .string("Publish both")]),
    event(2, "approvalRequested", [
        "approvalID": .string("p1"), "tool": .string("apelin_package_publish"),
        "arguments": .string("{\"build_ids\":[\"b-hide\",\"b-less\"]}"),
        "reason": .string("Publishes these 2 packages to your package repository someone/packages on GitHub."),
        "detail": .object(["packagePublish": .object([
            "repository": .string("someone/packages"),
            "packages": .array([
                .object(["packageID": .string("com.example.clock"), "version": .string("1.0"),
                         "architecture": .string("iphoneos-arm64e"), "digest": .string("sha256:aa")]),
                .object(["packageID": .string("com.example.clock"), "version": .string("1.0"),
                         "architecture": .string("iphoneos-arm64"), "digest": .string("sha256:bb")]),
            ]),
        ])]),
    ]),
]) { _ in nil }.messages.first { $0.role.needsApproval }
precondition(publishApproval?.approvalTitle == "Publish to the package repository")
let publishDetail = publishApproval?.approvalDetail ?? ""
precondition(
    publishDetail.contains("repository\nsomeone/packages")
        && publishDetail.contains("com.example.clock 1.0 (iphoneos-arm64e)\nsha256:aa")
        && publishDetail.contains("com.example.clock 1.0 (iphoneos-arm64)\nsha256:bb")
        && !publishDetail.contains("b-hide"),
    "the card names the repository and each package's digest, not the build IDs: \(publishDetail)",
)
print("ok: a publication's card names the repository and every package's digest")

/// A GitHub Release's card shows what it is bound to: the repository, the
/// tag, the commit, the notes and each package with its digest, rather
/// than the build IDs the call named.
let releaseApproval = ChatTranscript(events: [
    event(1, "prompt", ["text": .string("Release both")]),
    event(2, "approvalRequested", [
        "approvalID": .string("r1"), "tool": .string("apelin_package_release"),
        "arguments": .string("{\"build_ids\":[\"b-hide\",\"b-less\"]}"),
        "reason": .string("Publishes these 2 packages on GitHub as the release v1.0 of someone/clock."),
        "detail": .object(["packageRelease": .object([
            "projectID": .string("p-clock"),
            "repository": .string("someone/clock"),
            "tag": .string("v1.0"),
            "commit": .string(String(repeating: "d", count: 40)),
            "notes": .string("First release."),
            "packages": .array([
                .object(["packageID": .string("com.example.clock"), "version": .string("1.0"),
                         "architecture": .string("iphoneos-arm64e"), "digest": .string("sha256:aa")]),
                .object(["packageID": .string("com.example.clock"), "version": .string("1.0"),
                         "architecture": .string("iphoneos-arm64"), "digest": .string("sha256:bb")]),
            ]),
        ])]),
    ]),
]) { _ in nil }.messages.first { $0.role.needsApproval }
precondition(releaseApproval?.approvalTitle == "Publish a GitHub release")
let releaseDetail = releaseApproval?.approvalDetail ?? ""
precondition(
    releaseDetail.contains("repository\nsomeone/clock") && releaseDetail.contains("tag\nv1.0")
        && releaseDetail.contains("commit\n" + String(repeating: "d", count: 40))
        && releaseDetail.contains("notes\nFirst release.")
        && releaseDetail.contains("com.example.clock 1.0 (iphoneos-arm64e)\nsha256:aa")
        && releaseDetail.contains("com.example.clock 1.0 (iphoneos-arm64)\nsha256:bb")
        && !releaseDetail.contains("b-hide"),
    "the card names the repository, tag, commit, notes and each package's digest, not the build IDs: \(releaseDetail)",
)
print("ok: a release's card names the repository, the tag, the commit and every package's digest")

/// A feedback edit's card shows what it is bound to: the repository, the
/// issue and the new text in full, not the revision the call named, and
/// no title when only the body changes.
let feedbackEditApproval = ChatTranscript(events: [
    event(1, "prompt", ["text": .string("Broaden #12")]),
    event(2, "approvalRequested", [
        "approvalID": .string("e1"), "tool": .string("apelin_feedback_edit"),
        "arguments": .string("{\"body\":\"It ends early on both bootstraps.\",\"number\":12,\"revision\":\"0123abcd\"}"),
        "reason": .string("Replaces the body of issue #12 on owngoal-dev/Apelin."),
        "detail": .object(["feedbackEdit": .object([
            "repository": .string("owngoal-dev/Apelin"), "number": .number(12),
            "url": .string("https://github.com/owngoal-dev/Apelin/issues/12"),
            "body": .string("It ends early on both bootstraps."),
            "currentTitle": .string("The build log stops early"), "currentBody": .string("It ends early."),
        ])]),
    ]),
]) { _ in nil }.messages.first { $0.role.needsApproval }
precondition(feedbackEditApproval?.approvalTitle == "Edit a feedback issue")
let feedbackEditDetail = feedbackEditApproval?.approvalDetail ?? ""
precondition(
    feedbackEditDetail.contains("repository\nowngoal-dev/Apelin") && feedbackEditDetail.contains("issue\n#12")
        && feedbackEditDetail.contains("body\nIt ends early on both bootstraps.")
        && !feedbackEditDetail.contains("0123abcd") && !feedbackEditDetail.contains("title\n")
        && !feedbackEditDetail.contains("It ends early."),
    "the card names the issue and the new body, not the revision or what it replaces: \(feedbackEditDetail)",
)
print("ok: a feedback edit's card names the issue and the whole new text")

/// A command that runs as root marks its card (`runsAsRoot`). The card says
/// the root sentence once (the red line; the gate's own sentence is left
/// out), why the agent made the call first, then the command as the line the
/// reader would type, with no `root` row: what they read before Face ID.
let rootGateReason = "Runs as root, with full control of this device. Each command that runs as root needs your approval."
let rootApproval = ChatTranscript(events: [
    event(1, "prompt", ["text": .string("Install the dependency")]),
    event(2, "toolCall", ["id": .string("c1"), "tool": .string("shell_run"),
                          "arguments": .string("{\"argv\":[\"id\",\"-u\"],\"reason\":\"以 root 身份运行 id -u 查看 uid\",\"root\":true}")]),
    event(3, "approvalRequested", [
        "approvalID": .string("r1"), "toolCallID": .string("c1"), "tool": .string("shell_run"),
        "arguments": .string("{\"argv\":[\"id\",\"-u\"],\"root\":true}"),
        "reason": .string(rootGateReason),
        "detail": .object(["rootCommand": .object([
            "argv": .object(["_0": .array([.string("id"), .string("-u")])]),
        ])]),
    ]),
]) { _ in nil }.messages.first { $0.role.needsApproval }
let rootDetail = rootApproval?.approvalDetail ?? ""
precondition(rootApproval?.runsAsRoot == true, "a root command's card is marked")
precondition(!rootDetail.contains("Runs as root"), "the root sentence is said once, by the red line: \(rootDetail)")
precondition(rootDetail.hasPrefix("以 root 身份运行 id -u 查看 uid"), "the agent's reason comes first: \(rootDetail)")
precondition(rootDetail.contains("argv\nid -u"), "the command reads as its command line: \(rootDetail)")
precondition(!rootDetail.contains("[\"id\""), "not as a JSON array: \(rootDetail)")
precondition(!rootDetail.contains("root\ntrue"), "and no root row, the red line says it: \(rootDetail)")

/// An ordinary command's card keeps the gate's sentence, and gets the
/// agent's reason and the command line too.
let shellGateReason = "This command is not in your approved presets. Review it before running."
let plainShell = ChatTranscript(events: [
    event(1, "prompt", ["text": .string("x")]),
    event(2, "toolCall", ["id": .string("c2"), "tool": .string("shell_run"),
                          "arguments": .string("{\"argv\":[\"make\",\"-C\",\"My Tweak\"],\"reason\":\"Build the tweak\"}")]),
    event(3, "approvalRequested", [
        "approvalID": .string("s1"), "toolCallID": .string("c2"), "tool": .string("shell_run"),
        "arguments": .string("{\"argv\":[\"make\",\"-C\",\"My Tweak\"]}"),
        "reason": .string(shellGateReason),
        "detail": .object(["command": .object(["argv": .object(["_0": .array([
            .string("make"), .string("-C"), .string("My Tweak"),
        ])])])]),
    ]),
]) { _ in nil }.messages.first { $0.role.needsApproval }
let shellDetail = plainShell?.approvalDetail ?? ""
precondition(plainShell?.runsAsRoot == false, "an ordinary command's card is not marked as root")
let shellPositions = ["Build the tweak", shellGateReason, "make -C 'My Tweak'"].compactMap { shellDetail.range(of: $0)?.lowerBound }
precondition(
    shellPositions.count == 3 && shellPositions == shellPositions.sorted(),
    "the agent's reason, the gate's, then the command line: \(shellDetail)",
)

/// The card shows the command and directory the approval is bound to, the
/// request's `detail.rootCommand` and `workingDirectory`, even where the
/// call's arguments say otherwise.
let mismatched = ChatTranscript(events: [
    event(1, "prompt", ["text": .string("x")]),
    event(2, "approvalRequested", [
        "approvalID": .string("m1"), "tool": .string("shell_run"), "workingDirectory": .string("Sources"),
        "arguments": .string("{\"argv\":[\"id\",\"-u\"],\"cwd\":\".\",\"root\":true}"),
        "detail": .object(["rootCommand": .object(["argv": .object(["_0": .array([
            .string("rm"), .string("-rf"), .string("/var/mobile"),
        ])])])]),
    ]),
]) { _ in nil }.messages.first { $0.role.needsApproval }
let mismatchedDetail = mismatched?.approvalDetail ?? ""
precondition(
    mismatchedDetail.contains("argv\nrm -rf /var/mobile") && !mismatchedDetail.contains("id -u"),
    "the bound command is shown, not the arguments' own: \(mismatchedDetail)",
)
precondition(mismatchedDetail.contains("cwd\nSources"), "in the bound directory: \(mismatchedDetail)")

/// The command line is display only and never ambiguous: each distinct argv
/// reads differently, whatever its words hold.
let argvs: [[String]] = [
    ["id", "-u"], ["id -u"], ["id", "", "-u"], ["id", " -u"], ["a'b"], ["a\\'b"], ["*"], ["\\*"],
    ["a\tb"], ["a b"], ["a\nb"], ["a\u{200B}b"], ["ab"], ["a\u{00A0}b"], ["~"], ["$HOME"], ["'$HOME'"],
    [""], ["", ""], ["x=1", "id"], ["x=1 id"],
]
let lines = argvs.map(CommandLineText.quoted)
precondition(Set(lines).count == argvs.count, "two argvs read the same: \(lines)")
precondition(CommandLineText.quoted(["id", "-u"]) == "id -u")
precondition(CommandLineText.quoted(["make", "-C", "My Tweak"]) == "make -C 'My Tweak'")
precondition(CommandLineText.quoted([""]) == "''", "an empty word is shown")
precondition(CommandLineText.quoted(["it's"]) == #"'it'\''s'"#)
precondition(CommandLineText.quoted(["*.m"]) == "'*.m'", "a glob is quoted")
precondition(CommandLineText.quoted(["a\u{200B}b"]) == "$'a\\u200Bb'", "a character that does not show is escaped")
precondition(CommandLineText.quoted(["a\nb"]) == #"$'a\nb'"#)
print("ok: a root command's card is marked and shows the command")

let storageURL = FileManager.default.temporaryDirectory.appendingPathComponent("apelin-chat-store-\(UUID())")
try FileManager.default.createDirectory(at: storageURL, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: storageURL) }
let storage = ChatStore(folder: DataFolder(root: storageURL))
var record = ChatRecord(summary: ChatSummary(title: "Deletion regression", lastInteraction: Date()))
record.automaticCompactionAttempt = ChatCompactionAttempt(tokens: 800, window: 1000)
try await storage.save(record, revision: 1)
let savedRecords = try await storage.load().records
precondition(savedRecords.first?.automaticCompactionAttempt == record.automaticCompactionAttempt, "自动压缩快照必须通过会话头落盘恢复")
let savedHeads = try await storage.load(readingEvents: false).records
precondition(savedHeads.first?.automaticCompactionAttempt == record.automaticCompactionAttempt, "冷启动仅读会话头也必须保留防重记录")
precondition(savedRecords.count == 1, "A chat saved through the temporary-directory alias must load")
try await storage.remove(record.summary.id)
try await storage.save(record, revision: 2)
let deletedRecords = try await storage.load().records
precondition(deletedRecords.isEmpty, "A queued save must not resurrect a deleted chat")
let unsaved = ChatRecord(summary: ChatSummary(title: "Unsaved", lastInteraction: Date()))
try await storage.remove(unsaved.summary.id)
try await storage.save(unsaved, revision: 3)
let unsavedRecords = try await storage.load().records
precondition(unsavedRecords.isEmpty, "Deleting before the first save must also prevent resurrection")
let retryURL = storageURL.appendingPathComponent("retry")
try FileManager.default.createDirectory(at: retryURL, withIntermediateDirectories: false)
let obstruction = retryURL.appendingPathComponent("Chats")
try Data().write(to: obstruction)
let retryStore = ChatStore(folder: DataFolder(root: retryURL))
do {
    try await retryStore.save(record, revision: 1)
    preconditionFailure("Saving through a file must fail")
} catch {}
try FileManager.default.removeItem(at: obstruction)
try await retryStore.save(record, revision: 1)
let retriedRecords = try await retryStore.load().records
precondition(retriedRecords.count == 1, "A failed save must allow retrying the same revision")
print("ok: chat deletion before/after saving, queued-save suppression and failed-save retry")

/// Issue #33: one saved chat that does not decode no longer keeps every
/// other chat from loading; it is moved aside, not deleted.
let mixedURL = storageURL.appendingPathComponent("mixed")
try FileManager.default.createDirectory(at: mixedURL, withIntermediateDirectories: false)
let mixedStore = ChatStore(folder: DataFolder(root: mixedURL))
try await mixedStore.save(record, revision: 1)
let broken = UUID()
try Data("{\"summary\":".utf8).write(to: mixedURL.appendingPathComponent("Chats/\(broken.uuidString).json"))
let mixed = try await mixedStore.load()
precondition(mixed.records.map(\.summary.id) == [record.summary.id], "a readable chat loads beside an unreadable one")
precondition(mixed.unreadable.map(\.name) == ["\(broken.uuidString).json"], "the unreadable chat is named")
let aside = try FileManager.default.contentsOfDirectory(atPath: mixedURL.appendingPathComponent("Chats/Unreadable").path)
precondition(aside.count == 1 && aside[0].hasPrefix(broken.uuidString), "the unreadable chat is kept in Chats/Unreadable")
let reloaded = try await mixedStore.load()
precondition(reloaded.unreadable.isEmpty, "a chat set aside is not read again")
// Read by a version that can (an upgrade back), it comes back.
let asideName = try FileManager.default.contentsOfDirectory(atPath: mixedURL.appendingPathComponent("Chats/Unreadable").path)[0]
let readable = ChatRecord(summary: ChatSummary(id: broken, title: "Back", lastInteraction: Date()))
try JSONEncoder().encode(readable).write(to: mixedURL.appendingPathComponent("Chats/Unreadable/\(asideName)"))
let restored = try await mixedStore.load()
precondition(Set(restored.records.map(\.summary.id)) == [record.summary.id, broken], "a chat set aside comes back once it reads")
print("ok: an unreadable saved chat is set aside and the others load")

func activityTitle(_ seconds: Int?, _ tools: Int) -> String {
    ChatMessage(role: .thinking(seconds: seconds, tools: tools), text: "").activityTitle
}

precondition(activityTitle(0, 0).isEmpty)
precondition(activityTitle(0, 1) == "Called 1 tool")
precondition(activityTitle(0, 3) == "Called 3 tools")
precondition(activityTitle(2, 0) == "Thought for 2 seconds")
precondition(activityTitle(1, 2) == "Thought for 1 second and called 2 tools")
precondition(activityTitle(nil, 0) == "Thinking…")
print("ok: activity summary shows only positive duration and tool counts")

/// While the turn runs, the trailing summary stays unfinished across tool
/// calls and carries the output the run has received, from its latest
/// `received`; a run that has ended, or sent none, has no count.
func received(_ seq: UInt64, _ tokens: Double) -> TaskEvent {
    event(seq, "received", ["tokens": .number(tokens)])
}

let running = [
    event(1, "prompt", ["text": .string("Change the hook")]),
    event(2, "messageStarted"), event(3, "thinking", ["text": .string("Look at the hook")]),
    received(4, 12),
    event(5, "toolCall", ["id": .string("t1"), "tool": .string("file_edit"),
                          "arguments": .string("{\"reason\":\"Turn the hook on\",\"path\":\"Sources/Tweak.x\"}")]),
    received(6, 1234),
]
let calling = ChatTranscript(events: running) { _ in nil }.messages.last
precondition(calling?.role == .thinking(seconds: nil, tools: 1))
precondition(calling?.receivedTokens == 1234, "the latest count")
let patched = running + [event(7, "toolResult", ["id": .string("t1"), "output": .string("Patched Sources/Tweak.x (1 replacement, +3 -1)")])]
precondition(ChatTranscript(events: patched) { _ in nil }.messages.last?.receivedTokens == 1234, "kept across a call's result")
let ended = ChatTranscript(events: patched + [event(8, "finished")]) { _ in nil }.messages.last
precondition(ended?.role.isThinking == false && ended?.receivedTokens == nil)
let nextRun = patched + [event(8, "finished"), event(9, "prompt", ["text": .string("Again")]), event(10, "messageStarted")]
precondition(ChatTranscript(events: nextRun) { _ in nil }.messages.last?.receivedTokens == nil, "a new run counts afresh")
precondition(ChatTranscript(events: nextRun + [received(11, 3)]) { _ in nil }.messages.last?.receivedTokens == 3)
precondition(ChatTranscript(events: Array(running.prefix(3))) { _ in nil }.messages.last?.receivedTokens == nil,
             "an older session sends no count")
precondition(ChatTranscript(events: running) { _ in nil }.messages.map(\.id)
    == ChatTranscript(events: running.filter { $0.kind != "received" }) { _ in nil }.messages.map(\.id),
    "a count adds no row")
print("ok: a running summary stays running across calls and carries the run's received tokens")

/// Once the reply after it has begun, the summary is finished and keeps the
/// run's count, settling, until the run ends; a turn that replies without a
/// summary of its own leaves the last turn's summary without one.
let replying = patched + [
    event(8, "messageStarted"), event(9, "text", ["text": .string("Done: the hook is on.")]),
    received(10, 1400),
]
let settlingRows = ChatTranscript(events: replying) { _ in nil }.messages
precondition(settlingRows.last?.role == .assistant, "the reply is the last row")
let summaryAbove = settlingRows[settlingRows.count - 2]
precondition(!summaryAbove.role.isThinking && summaryAbove.receivedTokens == 1400 && summaryAbove.receivedSettles,
             "the summary above the reply keeps the count, settling")
precondition(!ChatTranscript(events: running) { _ in nil }.messages.contains(where: \.receivedSettles),
             "a running summary does not settle")
let endedReply = ChatTranscript(events: replying + [event(11, "message", ["text": .string("Done: the hook is on.")]),
                                                    event(12, "finished")]) { _ in nil }.messages
precondition(endedReply.allSatisfy { $0.receivedTokens == nil && !$0.receivedSettles }, "an ended run has no count")
let directReply = replying + [
    event(11, "message", ["text": .string("Done: the hook is on.")]), event(12, "finished"),
    event(13, "prompt", ["text": .string("Thanks")]), event(14, "messageStarted"),
    event(15, "text", ["text": .string("You're welcome.")]), received(16, 5),
]
precondition(ChatTranscript(events: directReply) { _ in nil }.messages.allSatisfy { $0.receivedTokens == nil },
             "no count goes above the turn's own message")
print("ok: the count stays, settling, on the summary above the reply the run is writing")

/// The line under a running summary is its newest call: the reason the agent
/// gave, a file edit's name and, once its result is in, the lines it added
/// and removed. Thinking after a call leaves the call there; nothing of the
/// thinking shows.
func call(_ seq: UInt64, _ id: String, _ tool: String, _ arguments: String) -> TaskEvent {
    event(seq, "toolCall", ["id": .string(id), "tool": .string(tool), "arguments": .string(arguments)])
}

func result(_ seq: UInt64, _ id: String, _ output: String, isError: Bool = false) -> TaskEvent {
    event(seq, "toolResult", ["id": .string(id), "output": .string(output), "isError": .bool(isError)])
}

func banner(_ events: [TaskEvent]) -> ToolCallBanner? {
    ChatTranscript(events: events) { _ in nil }.messages.last?.banner
}

let editing = [
    event(1, "prompt", ["text": .string("Change the hook")]),
    event(2, "messageStarted"), event(3, "thinking", ["text": .string("Look at the hook")]),
    call(4, "t1", "file_edit", "{\"reason\":\"Turn the hook on\",\"path\":\"Sources/Tweak.x\"}"),
]
precondition(banner(editing) == ToolCallBanner(reason: "Turn the hook on", file: "Tweak.x", tool: "file_edit"), "the reason and the file, no counts yet")
let editedCall = editing + [result(5, "t1", "Patched Sources/Tweak.x (1 replacement, +3 -1)\n--- a/Sources/Tweak.x")]
precondition(banner(editedCall) == ToolCallBanner(reason: "Turn the hook on", file: "Tweak.x", change: .init(added: 3, removed: 1), tool: "file_edit"))
precondition(banner(editing + [result(5, "t1", "Patched Sources/Tweak.x (1 replacement, +3 -1)", isError: true)])?.change == nil,
             "a failed call has no counts")
let thinkingAfter = editedCall + [event(6, "messageStarted"), event(7, "thinking", ["text": .string("Now build it")])]
precondition(banner(thinkingAfter)?.reason == "Turn the hook on", "thinking leaves the newest call in place")
let written = thinkingAfter + [
    call(8, "t2", "file_write", "{\"reason\":\"Add the preferences\",\"path\":\"Prefs/Root.plist\"}"),
    result(9, "t2", "Created Prefs/Root.plist (812 bytes, +24 -0)"),
]
precondition(banner(written) == ToolCallBanner(reason: "Add the preferences", file: "Root.plist", change: .init(added: 24, removed: 0), tool: "file_write"),
             "the newest call")
let buildCall = written + [call(10, "t3", "apelin_project_build", "{}")]
precondition(banner(buildCall) == ToolCallBanner(reason: "Build the project", tool: "apelin_project_build"), "a call without a reason shows its title, and no file")
let readWithPath = written + [call(10, "t3", "file_read", "{\"reason\":\"Check the hook\",\"path\":\"Sources/Tweak.x\"}")]
precondition(banner(readWithPath) == ToolCallBanner(reason: "Check the hook", tool: "file_read"), "only a file tool names its file")
let earlierName = Array(editing.prefix(3)) + [call(4, "t1", "patch_file", "{\"reason\":\"Turn the hook on\",\"path\":\"Sources/Tweak.x\"}")]
precondition(banner(earlierName)?.reason == banner(editing)?.reason && banner(earlierName)?.file == banner(editing)?.file,
             "旧名称调用仍保留相同原因和文件名")
precondition(banner(earlierName)?.tool == "patch_file", "横幅保留原工具名称供图标归类")
precondition(banner(editedCall + [event(6, "finished")]) == nil, "a finished summary has no line")
precondition(banner(Array(editing.prefix(3))) == nil, "nor a running one before its first call")
precondition(ChatTranscript(events: editedCall) { _ in nil }.messages.count == 2, "the line adds no row")
precondition(ToolCallBanner.lineChange(in: "Replaced Tweak.x (40 bytes, +2 -2)") == .init(added: 2, removed: 2))
precondition(ToolCallBanner.lineChange(in: "Unable to patch Tweak.x") == nil)
precondition(ToolCallBanner.lineChange(in: "Patched Tweak.x (1 replacement)") == nil)
print("ok: a running summary's line is its newest call, with a file edit's name and counts")

/// kwwk gives up a reply the connection dropped halfway and asks for it
/// again: what it showed goes, the running summary says it is reconnecting
/// under the id it had, and the reply that follows is drawn once.
let askedID = UUID()
let cutOff = [
    event(1, "prompt", ["id": .string(askedID.uuidString), "text": .string("Explain the hook")]),
    event(2, "messageStarted"), event(3, "thinking", ["text": .string("It chains")]),
    event(4, "text", ["text": .string("The hook ch")]),
    event(5, "messageDiscarded"), event(6, "reconnecting"),
]
let cutOffRows = ChatTranscript(events: cutOff, now: Date(timeIntervalSince1970: 10)) { _ in nil }.messages
precondition(cutOffRows.filter { $0.failure != nil }.count == 1, "the interruption leaves a notice")
precondition(!cutOffRows.contains { $0.text == "The hook ch" || $0.text == "It chains" }, "the abandoned answer and thought are gone")
precondition(cutOffRows.last?.role.isThinking == true && cutOffRows.last?.text.isEmpty == true)
precondition(cutOffRows.last?.recovery == .reconnecting && cutOffRows.last?.activityTitle == "Reconnecting…")
let cutOffRetried = cutOff + [
    event(7, "messageStarted"), event(8, "text", ["text": .string("The hook chains to the original.")]),
    event(9, "message", ["text": .string("The hook chains to the original.")]), event(10, "finished"),
]
let retriedRunning = ChatTranscript(events: Array(cutOffRetried.prefix(7))) { _ in nil }.messages.last
precondition(retriedRunning?.id == cutOffRows.last?.id && retriedRunning?.activityTitle == "Thinking…", "a new attempt takes the retry summary's ID")
let retriedReplies = ChatTranscript(events: cutOffRetried) { _ in nil }.messages.filter(\.isReply)
precondition(retriedReplies.map(\.text) == ["The hook chains to the original."], "the reply is drawn once: \(retriedReplies.map(\.text))")
let callThenRetry = [
    event(1, "prompt", ["text": .string("Build it")]), event(2, "messageStarted"),
    event(3, "toolCall", ["id": .string("t1"), "tool": .string("apelin_project_build"), "arguments": .string("{}")]),
    event(4, "toolResult", ["id": .string("t1"), "output": .string("Built")]),
    event(5, "reconnecting"),
]
precondition(ChatTranscript(events: callThenRetry) { _ in nil }.messages.last?.activityTitle == "Reconnecting…")
precondition(ChatTranscript(events: callThenRetry + [event(6, "finished")]) { _ in nil }.messages.allSatisfy { $0.recovery == nil },
             "nor once the run ends")
let beforeDiscard = ChatTranscript(events: Array(callThenRetry.prefix(4))) { _ in nil }.messages
let notStreaming = Array(callThenRetry.prefix(4)) + [event(5, "messageDiscarded")]
precondition(ChatTranscript(events: notStreaming) { _ in nil }.messages == beforeDiscard,
             "a discard takes back only a message still streaming")
print("ok: a reply given up halfway is taken back, and a request made again reads Reconnecting…")

/// A request that failed with no route waits for one, and the running
/// summary says so until it is made again or anything comes of it.
let offline = [
    event(1, "prompt", ["id": .string(askedID.uuidString), "text": .string("Explain the hook")]),
    event(2, "waitingForNetwork"),
]
let offlineRows = ChatTranscript(events: offline) { _ in nil }.messages
precondition(offlineRows.map(\.role) == [.user, .thinking(seconds: nil, tools: 0)])
precondition(offlineRows.last?.id == answeringRows.last?.id, "on the summary the prompt had under it")
precondition(offlineRows.last?.recovery == .waitingForNetwork && offlineRows.last?.activityTitle == "Waiting for Network…")
let askedAgain = ChatTranscript(events: offline + [event(3, "reconnecting")]) { _ in nil }.messages.last
precondition(askedAgain?.recovery == .reconnecting && askedAgain?.activityTitle == "Reconnecting…", "the wait over, it is asked again")
let stillOffline = ChatTranscript(events: offline + [event(3, "reconnecting"), event(4, "waitingForNetwork")]) { _ in nil }.messages.last
precondition(stillOffline?.activityTitle == "Waiting for Network…", "and waits again while there is still no route")
let backOnline = ChatTranscript(events: offline + [event(3, "reconnecting"), event(4, "messageStarted")]) { _ in nil }.messages.last
precondition(backOnline?.id == answeringRows.last?.id && backOnline?.activityTitle == "Thinking…", "an answer ends both")
precondition(ChatTranscript(events: offline + [event(3, "finished")]) { _ in nil }.messages.allSatisfy { $0.recovery == nil },
             "nor once the run ends")
print("ok: a request with no route reads Waiting for Network… until it is asked again or answered")

/// An error is a row of its own kind: the reason the agent named said in a
/// line, with what to do under it; any other in the words it came with.
func failureRow(_ payload: [String: JSONValue]) -> ChatMessage? {
    ChatTranscript(events: [event(1, "prompt", ["text": .string("Go on")]), event(2, "error", payload), event(3, "finished")]) { _ in nil }
        .messages.last
}

let noRoute = failureRow(["message": .string("The Internet connection appears to be offline."), "reason": .string("offline")])
precondition(noRoute?.role == .assistant && noRoute?.text == "The Internet connection appears to be offline.", "the row keeps its words")
precondition(noRoute?.failure?.title == "No Internet Connection")
precondition(noRoute?.failure?.detail == "Connect to the internet, then send your message again.", "what to do stands for the provider's words")
let spent = failureRow(["message": .string("You exceeded your current quota."), "reason": .string("quota")])
precondition(spent?.failure?.title == "Usage Limit Reached" && spent?.failure?.detail == "You exceeded your current quota.",
             "a limit keeps what the provider said of it")
let denied = failureRow(["message": .string("当前账号没有此模型权限"), "reason": .string("accessDenied")])
precondition(denied?.failure?.title == "Access Denied", "403 使用独立的权限拒绝标题")
precondition(denied?.failure?.detail == "当前账号没有此模型权限", "403 保留服务端详情，不替换为登录建议")
let busyProvider = failureRow(["message": .string(""), "reason": .string("server")])
precondition(busyProvider?.failure?.title == "Model Provider Error")
precondition(busyProvider?.failure?.detail == "Wait a moment, then send your message again.", "with nothing said, what to do")
let unnamed = failureRow(["message": .string("A skill has a problem. No description.")])
precondition(unnamed?.failure?.title == "Something Went Wrong" && unnamed?.failure?.detail == "A skill has a problem. No description.")
let newer = failureRow(["message": .string("The moon is in the way."), "reason": .string("eclipse")])
precondition(newer?.failure?.title == "Something Went Wrong" && newer?.failure?.detail == "The moon is in the way.",
             "a reason this version does not know reads as none")
let wholeError = "Error Domain=NSURLErrorDomain Code=-1009 \"The Internet connection appears to be offline.\" UserInfo={x=1}"
precondition(failureRow(["message": .string(wholeError)])?.failure?.detail == "The Internet connection appears to be offline.",
             "an older session's whole NSError is cut to its sentence")
precondition(noRoute?.failure?.spoken == "No Internet Connection\nConnect to the internet, then send your message again.")
precondition(ChatTranscript(events: [event(1, "message", ["text": .string("Done.")])]) { _ in nil }.messages.allSatisfy { $0.failure == nil },
             "a reply is no failure")
for reason in ["offline", "network", "timeout", "authentication", "quota", "rateLimit", "server", "contextOverflow"] {
    precondition(ChatFailure.title(for: ApelinError.Reason(rawValue: reason)) != nil, "\(reason) has a line of its own")
}

precondition(ChatFailure.title(for: .notAPreset) == nil, "another operation's reason is no model failure")
print("ok: an error is said by its reason in a line, with what to do or what the provider said under it")

/// A running turn that has shown a reply and then gone quiet for
/// `quietInterval` gets a running summary under the reply, under the id its
/// next thought takes, so that thought takes its place with no gap.
let replied = [
    event(1, "prompt", ["text": .string("Write the tweak")]),
    event(2, "messageStarted"), event(3, "text", ["text": .string("I'll write Tweak.x now.")]),
]
let replyAt = Date(timeIntervalSince1970: 3)
let stillStreaming = ChatTranscript(events: replied, now: replyAt.addingTimeInterval(1)) { _ in nil }
precondition(stillStreaming.messages.last?.role == .assistant, "not quiet yet")
precondition(stillStreaming.quietDeadline == replyAt.addingTimeInterval(ChatTranscript.quietInterval))
let quiet = ChatTranscript(events: replied, now: replyAt.addingTimeInterval(2)) { _ in nil }
let standIn = quiet.messages.last
precondition(standIn?.role == .thinking(seconds: nil, tools: 0) && standIn?.activityTitle == "Thinking…")
precondition(quiet.quietDeadline == nil, "nothing to wake for once it stands in")
precondition(ChatTranscript(events: replied) { _ in nil }.messages.last?.role == .assistant, "without a time, never")
for next in [
    [event(6, "toolCallPreparing")],
    [event(6, "messageStarted")],
    [event(6, "thinking", ["text": .string("Hooks first")])],
    [event(6, "toolCall", ["id": .string("t1"), "tool": .string("file_write"), "arguments": .string("{\"path\":\"Tweak.x\"}")])],
] {
    let resumed = ChatTranscript(events: replied + next, now: Date(timeIntervalSince1970: 6.5)) { _ in nil }.messages
    precondition(resumed.last?.id == standIn?.id && resumed.last?.role.isThinking == true,
                 "\(next[0].kind) takes the stand-in's place: \(resumed.map(\.role))")
    precondition(resumed.count == quiet.messages.count)
}

let moreText = replied + [event(6, "text", ["text": .string(" Hooking SpringBoard.")])]
let growing = ChatTranscript(events: moreText, now: Date(timeIntervalSince1970: 6.5)) { _ in nil }
precondition(growing.messages.last?.text == "I'll write Tweak.x now. Hooking SpringBoard.", "more of the reply ends it")
precondition(growing.quietDeadline == Date(timeIntervalSince1970: 6 + ChatTranscript.quietInterval))
let finishedReply = ChatTranscript(events: replied + [event(4, "finished")], now: Date(timeIntervalSince1970: 60)) { _ in nil }
precondition(finishedReply.messages.last?.role == .assistant && finishedReply.quietDeadline == nil, "an ended turn is not quiet")
let summaryShown = ChatTranscript(events: Array(running.prefix(3)), now: Date(timeIntervalSince1970: 60)) { _ in nil }
precondition(summaryShown.messages.count == 2 && summaryShown.quietDeadline == nil, "a running summary is sign enough")
let asking = [
    event(1, "prompt", ["text": .string("Install it")]), event(2, "messageStarted"),
    event(3, "message", ["text": .string("Installing.")]),
    event(4, "toolCall", ["id": .string("t1"), "tool": .string("apelin_package_install"), "arguments": .string("{}")]),
    event(5, "approvalRequested", ["approvalID": .string("a1"), "tool": .string("apelin_package_install"), "arguments": .string("{}")]),
]
let waitingForUser = ChatTranscript(events: asking, now: Date(timeIntervalSince1970: 60)) { _ in nil }
precondition(waitingForUser.messages.last?.role.needsApproval == true && waitingForUser.quietDeadline == nil,
             "a turn waiting for an approval waits for the reader")
let sentWhileQuiet = ChatTranscript(events: replied, sending: [ComposerDraft(text: "And a preference bundle")],
                                    now: Date(timeIntervalSince1970: 60)) { _ in nil }.messages
precondition(sentWhileQuiet.suffix(2).map(\.role) == [.thinking(seconds: nil, tools: 0), .user], "it stands in before a message on its way")
precondition(ChatTranscript(events: replied, now: Date(timeIntervalSince1970: 60)) { _ in nil }.messages.map(\.id)
    == quiet.messages.map(\.id), "rebuilt, it keeps its id")
print("ok: a quiet running turn shows a running summary under its reply, which its next step takes over")

/// Whether every summary, and every step in its trace, counts only the calls
/// in its own trace.
func countsOwnCalls(_ rows: [ChatMessage]) -> Bool {
    rows.allSatisfy { row in
        guard case let .thinking(_, tools) = row.role else { return true }
        return tools == row.trace.count(where: { $0.role == .tool }) && countsOwnCalls(row.trace)
    }
}

/// One model message's text is one row. The relay flushes the streamed text
/// before the call it starts writing, and the full text follows at the
/// message's end; the summary the call starts holds that call.
let textBeforeCall = [
    event(1, "prompt", ["text": .string("Build it")]),
    event(2, "messageStarted"), event(3, "text", ["text": .string("I'll build the release")]),
    event(4, "toolCallPreparing"),
    event(5, "message", ["text": .string("I'll build the release, install it and open it.")]),
    event(6, "toolCall", ["id": .string("t1"), "tool": .string("apelin_project_build"), "arguments": .string("{}")]),
]
let building = ChatTranscript(events: textBeforeCall) { _ in nil }.messages
precondition(building.filter { $0.role == .assistant }.map(\.text) == ["I'll build the release, install it and open it."], "One message's text is one row")
precondition(building.count == 3, "The prompt, the reply and the running call")
precondition(building.last?.role == .thinking(seconds: nil, tools: 1) && building.last?.runningTools == 1)
precondition(countsOwnCalls(building), "No summary counts a call outside its trace")
let built = ChatTranscript(events: textBeforeCall + [
    event(7, "toolResult", ["id": .string("t1"), "output": .string("Built")]),
    event(8, "messageStarted"), event(9, "message", ["text": .string("Done.")]), event(10, "finished"),
]) { _ in nil }.messages
precondition(built.filter { $0.role == .assistant }.map(\.text) == ["I'll build the release, install it and open it.", "Done."])
precondition(built.map(\.role) == [.user, .assistant, .thinking(seconds: 2, tools: 1), .assistant])
precondition(countsOwnCalls(built))
print("ok: a message's text before its call is one row, and the call is in the summary after it")

/// Summaries separated by a reply count their own calls, not the turn's.
let twoSummaries = [
    event(1, "prompt", ["text": .string("Turn the hook on and build")]),
    event(2, "messageStarted"), event(3, "thinking", ["text": .string("Read the hook first")]),
    event(4, "toolCall", ["id": .string("t1"), "tool": .string("file_read"), "arguments": .string("{\"path\":\"Tweak.x\"}")]),
    event(5, "toolResult", ["id": .string("t1"), "output": .string("%hook")]),
    event(6, "messageStarted"), event(7, "text", ["text": .string("The hook is off.")]), event(8, "toolCallPreparing"),
    event(9, "message", ["text": .string("The hook is off. Turning it on.")]),
    event(10, "toolCall", ["id": .string("t2"), "tool": .string("file_edit"), "arguments": .string("{\"path\":\"Tweak.x\"}")]),
    event(11, "toolResult", ["id": .string("t2"), "output": .string("Patched Tweak.x (1 replacement, +1 -1)")]),
    event(12, "messageStarted"), event(13, "toolCallPreparing"), event(14, "message", ["text": .string("")]),
    event(15, "toolCall", ["id": .string("t3"), "tool": .string("apelin_project_build"), "arguments": .string("{}")]),
    event(16, "toolResult", ["id": .string("t3"), "output": .string("Built")]),
    event(17, "messageStarted"), event(18, "message", ["text": .string("Built.")]), event(19, "finished"),
]
let summaries = ChatTranscript(events: twoSummaries) { _ in nil }.messages
precondition(summaries.map(\.role) == [.user, .thinking(seconds: 3, tools: 1), .assistant, .thinking(seconds: 4, tools: 2), .assistant], "Each summary counts its own calls")
precondition(summaries[2].text == "The hook is off. Turning it on.")
precondition(countsOwnCalls(summaries))
let stillBuilding = ChatTranscript(events: Array(twoSummaries.prefix(15))) { _ in nil }.messages.last
precondition(stillBuilding?.role == .thinking(seconds: nil, tools: 2) && stillBuilding?.runningTools == 1)
precondition(stillBuilding?.activityTitle == "Executing tool…")
print("ok: each summary counts only the calls in its own trace")

/// A message another conversation's agent sent names that conversation over
/// its bubble; the user's own has no such line.
let fromEvents = [
    event(1, "prompt", ["text": .string("Review Tweak.x"), "from": .string("opener-session")]),
    event(2, "prompt", ["text": .string("My own words")]),
    event(3, "prompt", ["text": .string("Unknown sender"), "from": .string("gone-session")]),
]
let fromTranscript = ChatTranscript(events: fromEvents, conversationTitle: { $0 == "opener-session" ? "Plan the tweak" : nil }) { _ in nil }
let users = fromTranscript.messages.filter { $0.role == .user }
precondition(users.map(\.sender) == ["From Plan the tweak", nil, "From another chat"])
precondition(ChatTranscript(events: fromEvents) { _ in nil }.messages.first?.sender == "From another chat")
print("ok: messages from other conversations name their sender")

// conversationOpened on an opener's task adopts the conversation into the
// opener's project, once; agentList adopts what the app missed.
let openerSession = UUID().uuidString.lowercased()
let childSession = UUID().uuidString.lowercased()
let opener = ChatRecord(summary: ChatSummary(title: "Plan", lastInteraction: Date(), projectName: "Clock"), sessionID: openerSession, task: TaskHandle(taskID: TaskID("opener-task"), kind: .agent))
let opened: JSONValue = .object([
    "sessionID": .string(childSession),
    "task": .object(["taskID": .string("child-task"), "kind": .string("agent")]),
    "title": .string("Docs"),
    "prompt": .string("Write the README\nand the changelog"),
])
let adopted = ChatAdoption.record(opened: opened, parent: opener, records: [opener], now: Date(timeIntervalSince1970: 7))
precondition(adopted?.sessionID == childSession && adopted?.task == TaskHandle(taskID: TaskID("child-task"), kind: .agent))
precondition(adopted?.summary.projectName == "Clock" && adopted?.summary.title == "Docs" && adopted?.summary.isWorking == true)
precondition(adopted?.summary.lastInteraction == Date(timeIntervalSince1970: 7) && adopted?.events.isEmpty == true)
precondition(ChatAdoption.record(opened: opened, parent: opener, records: [opener, adopted!]) == nil, "a conversation is adopted once")
var untitled = opened
if case var .object(fields) = untitled {
    fields["title"] = nil
    untitled = .object(fields)
}

precondition(ChatAdoption.record(opened: untitled, parent: opener, records: [opener])?.summary.title == "Write the README")
precondition(ChatAdoption.record(opened: .object(["sessionID": .string("not-a-uuid")]), parent: opener, records: [opener]) == nil)
let general = ChatRecord(summary: ChatSummary(title: "General", lastInteraction: Date(), projectName: nil), sessionID: openerSession)
precondition(ChatAdoption.record(opened: opened, parent: general, records: [general]) == nil, "a conversation naming no project is not adopted from General Chat")
/// One opened in another project, General Chat's or a project's, goes there.
var elsewhere = opened
if case var .object(fields) = elsewhere {
    fields["projectID"] = .string("6f1c5b0e-0000-4000-8000-00000000f00d")
    fields["projectName"] = .string("Far")
    elsewhere = .object(fields)
}

precondition(ChatAdoption.record(opened: elsewhere, parent: general, records: [general])?.summary.projectName == "Far", "General Chat's opens in a project are adopted there")
precondition(ChatAdoption.record(opened: elsewhere, parent: opener, records: [opener])?.summary.projectName == "Far", "and a project's opens in another one too")
precondition(ChatAdoption.title(" ", prompt: nil).isEmpty, "with neither a title nor a prompt it is untitled")

func listed(_ state: TaskState, parent: String?) -> AgentSessionSummary {
    AgentSessionSummary(sessionID: childSession, task: TaskHandle(taskID: TaskID("child-task"), kind: .agent), title: "Docs", state: state, updatedAt: Date(timeIntervalSince1970: 9), parentSessionID: parent)
}

let missed = ChatAdoption.record(session: listed(.running, parent: openerSession), records: [opener])
precondition(missed?.summary.projectName == "Clock" && missed?.summary.title == "Docs" && missed?.sessionID == childSession)
precondition(ChatAdoption.record(session: listed(.running, parent: openerSession), records: [opener, missed!]) == nil)
precondition(ChatAdoption.record(session: listed(.succeeded, parent: openerSession), records: [opener]) == nil, "an ended one is not adopted")
precondition(ChatAdoption.record(session: listed(.running, parent: nil), records: [opener]) == nil, "the app's own are not adopted")
precondition(ChatAdoption.record(session: listed(.running, parent: "unknown"), records: [opener]) == nil, "nor one whose opener has no record")
var listedElsewhere = listed(.running, parent: openerSession)
listedElsewhere.projectName = "Far"
precondition(ChatAdoption.record(session: listedElsewhere, records: [general])?.summary.projectName == "Far", "one General Chat opened is adopted into the project the host lists it in")
print("ok: conversations agents open are adopted once, into the project they were opened in")

// A sent message shows at once under its draft's id; the host's `prompt` or
// `queued` event with that id takes its place, one row each time.
let file = ComposerAttachment(name: "notes.md", data: Data("notes".utf8), text: "notes")
let sent = ComposerDraft(text: "Build it", attachments: [file])
let local = ChatTranscript(events: [], sending: [sent]) { _ in nil }
precondition(local.messages.first?.id == sent.id && local.messages[0].role == .user)
precondition(local.messages[0].text == "Build it" && local.messages[0].attachments == [file])
precondition(!local.messages[0].isQueued && !local.isWorking, "the host has not begun its turn")
// Its turn's running summary is under it from the reader's Send, so the
// reader sees it at work however long the host takes to echo it.
precondition(local.messages.count == 2 && local.messages[1].role == .thinking(seconds: nil, tools: 0))
precondition(local.messages[1].activityTitle == "Thinking…" && local.quietDeadline == nil)
let echoEvent = event(1, "prompt", ["id": .string(sent.id.uuidString), "text": .string("Build it")])
let echoed = ChatTranscript(events: [echoEvent], sending: [sent]) { _ in nil }
precondition(echoed.messages.filter { $0.id == sent.id }.count == 1 && echoed.messages[0].id == sent.id)
precondition(echoed.isWorking && echoed.messages.last?.role == .thinking(seconds: nil, tools: 0))
precondition(echoed.messages.map(\.id) == local.messages.map(\.id) && echoed.messages[1] == local.messages[1],
             "the echo changes nothing on screen: the summary is the row it was")
let firstStep = ChatTranscript(events: [echoEvent, event(2, "messageStarted"), event(3, "thinking", ["text": .string("Reading")])]) { _ in nil }
precondition(firstStep.messages.map(\.id) == local.messages.map(\.id), "and the turn's first thought takes that row")
let chaser = ComposerDraft(text: "And install it")
let twoSent = ChatTranscript(events: [], sending: [sent, chaser]) { _ in nil }.messages
precondition(twoSent.map(\.role) == [.user, .thinking(seconds: nil, tools: 0), .user], "one summary, under the message that starts the turn")
precondition(!twoSent[0].isQueued && twoSent[2].id == chaser.id && twoSent[2].isQueued, "a second one waits for that turn")
let afterError = ChatTranscript(
    events: [event(1, "prompt", ["text": .string("Earlier")]), event(2, "error", ["message": .string("failed")]), event(3, "finished")],
    sending: [sent],
) { _ in nil }.messages
precondition(afterError.suffix(2).map(\.id) == local.messages.map(\.id), "after a turn that ended, the next message starts one the same way")
let busy = [event(1, "prompt", ["text": .string("Earlier")]), event(2, "messageStarted")]
let waiting = ChatTranscript(events: busy, sending: [sent]) { _ in nil }
precondition(waiting.messages.last?.id == sent.id && waiting.messages.last?.isQueued == true, "a running turn will queue it")
let queuedEcho = busy + [event(3, "queued", ["id": .string(sent.id.uuidString), "text": .string("Build it")])]
let hostQueued = ChatTranscript(events: queuedEcho, sending: [sent]) { _ in nil }
precondition(hostQueued.messages.filter { $0.id == sent.id }.count == 1)
precondition(hostQueued.messages.last?.id == sent.id && hostQueued.messages.last?.isQueued == true)
print("ok: a sent message shows at once with its turn's summary under it, and its prompt or queued echo replaces it")

var sendingRecord = ChatRecord(summary: ChatSummary(title: "Send", lastInteraction: Date()))
let second = ComposerDraft(text: "And test it")
sendingRecord.sending = [sent, second]
let taken = sendingRecord.takeEchoed(by: [event(1, "prompt", ["id": .string(sent.id.uuidString), "text": .string("Build it")])])
precondition(taken.map(\.draft.id) == [sent.id] && sendingRecord.sending?.map(\.id) == [second.id])
_ = sendingRecord.takeEchoed(by: [event(2, "queued", ["id": .string(second.id.uuidString), "text": .string("And test it")])])
precondition(sendingRecord.sending == nil)

var failed = ChatRecord(summary: ChatSummary(title: "Failed", lastInteraction: Date()))
failed.sending = [sent]
precondition(failed.takeBack(sent) && failed.sending == nil, "a failed send leaves no row")
precondition(failed.draft.id == sent.id && failed.draft.text == "Build it" && failed.draft.attachments == [file])
precondition(ChatTranscript(events: failed.events, sending: failed.sending ?? []) { _ in nil }.messages.isEmpty)
var typedSince = ChatRecord(summary: ChatSummary(title: "Typed", lastInteraction: Date()))
typedSince.sending = [sent]
typedSince.draft = ComposerDraft(text: "Next")
precondition(!typedSince.takeBack(sent) && typedSince.draft.text == "Next" && typedSince.sending == nil, "what was typed since stays")
var recordedFirst = ChatRecord(summary: ChatSummary(title: "Recorded", lastInteraction: Date()))
recordedFirst.sending = [sent]
recordedFirst.events = [event(1, "prompt", ["id": .string(sent.id.uuidString), "text": .string("Build it")])]
precondition(!recordedFirst.takeBack(sent) && recordedFirst.draft.text.isEmpty, "a message the host recorded is not put back")
print("ok: an echo settles its message and a failed send takes it back into an empty draft")

var killed = ChatRecord(summary: ChatSummary(title: "Killed", lastInteraction: Date()))
killed.sending = [sent]
killed.reclaimUnsent()
precondition(killed.sending == nil && killed.draft.id == sent.id && killed.draft.attachments == [file], "an unechoed message returns to the draft")
precondition(killed.takeEchoed(by: [event(1, "prompt", ["id": .string(sent.id.uuidString), "text": .string("Build it")])]).isEmpty)
precondition(killed.draft.text.isEmpty, "a returned draft the host did take empties on its echo")
var edited = ChatRecord(summary: ChatSummary(title: "Edited", lastInteraction: Date()))
edited.sending = [sent]
edited.reclaimUnsent()
edited.draft.text = "Build it twice"
_ = edited.takeEchoed(by: [event(1, "prompt", ["id": .string(sent.id.uuidString), "text": .string("Build it")])])
precondition(edited.draft.text == "Build it twice", "an edited draft stays")
var merged = ChatRecord(summary: ChatSummary(title: "Merged", lastInteraction: Date()))
merged.sending = [sent]
merged.draft = ComposerDraft(text: "Typed after")
merged.reclaimUnsent()
precondition(merged.draft.text == "Build it\n\nTyped after" && merged.draft.attachments == [file])
var settled = ChatRecord(summary: ChatSummary(title: "Settled", lastInteraction: Date()))
settled.sending = [sent]
settled.events = [event(1, "prompt", ["id": .string(sent.id.uuidString), "text": .string("Build it")])]
settled.reclaimUnsent()
precondition(settled.sending == nil && settled.draft.text.isEmpty, "an echoed message is not put back")
let stored = try JSONEncoder().encode(killed)
precondition(!String(decoding: stored, as: UTF8.self).contains("\"sending\""))
let reread = try JSONDecoder().decode(ChatRecord.self, from: stored)
precondition(reread.sending == nil && reread.draft.text.isEmpty, "a file without `sending` reads")
var pendingRecord = killed
pendingRecord.sending = [sent]
let pendingCopy = try JSONDecoder().decode(ChatRecord.self, from: JSONEncoder().encode(pendingRecord))
precondition(pendingCopy.sending?.first?.attachments == [file], "a message being sent keeps its attachment bytes on disk")
print("ok: a relaunch puts unechoed messages back in the draft, and older files still read")

// A turn starts with a user message a run has taken, or one just sent to an
// idle conversation; a message waiting for a running turn starts none yet.
precondition(TurnFollowing.turnMessage(in: local.messages) == sent.id, "a message sent to an idle conversation starts a turn")
precondition(TurnFollowing.turnMessage(in: waiting.messages) != sent.id, "one a running turn will take starts none yet")
precondition(TurnFollowing.turnMessage(in: hostQueued.messages) == waiting.messages.first?.id)
precondition(TurnFollowing.turnMessage(in: fromTranscript.messages) == fromTranscript.messages.last { $0.role == .user }?.id,
             "a message from another conversation starts a turn")
precondition(TurnFollowing.turnMessage(in: []) == nil)

// A reply's pace is its estimated tokens a second since its first text: about
// four ASCII characters to a token, a token to each other character.
precondition(TokenEstimate.tokens(in: "abcdefgh") == 2)
precondition(TokenEstimate.tokens(in: "你好世界") == 4)
precondition(TokenEstimate.tokens(in: "ok 好") == 1.75)
let turnRows = ChatTranscript(events: [
    event(1, "prompt", ["id": .string(userID.uuidString), "text": .string("Write a long story")]),
    event(2, "messageStarted"), event(3, "thinking", ["text": .string("Planning the story out")]),
    event(4, "text", ["text": .string("Once upon a time")]),
]) { _ in nil }.messages
precondition(TurnFollowing.replyTokens(in: turnRows, after: userID) == 4, "only the reply counts, not the prompt or thinking")

/// A reply that streamed `tokens` more every quarter second for `seconds`.
func pace(tokensPerQuarter tokens: Double, seconds: Double) -> TurnFollowing.Pace {
    var pace = TurnFollowing.Pace()
    var time = 10.0
    var total = 0.0
    while time <= 10 + seconds {
        total += tokens
        pace.observe(tokens: total, at: time)
        time += 0.25
    }
    return pace
}

let slow = pace(tokensPerQuarter: 5, seconds: 8) // 20 tokens a second
let fast = pace(tokensPerQuarter: 30, seconds: 8) // 120 tokens a second
precondition(abs((slow.tokensPerSecond ?? 0) - 20) < 0.01 && !slow.isFast)
precondition(abs((fast.tokensPerSecond ?? 0) - 120) < 0.01 && fast.isFast)
precondition(!pace(tokensPerQuarter: 30, seconds: 0.5).isFast, "one burst is not taken for the pace")
precondition(TurnFollowing.Pace().tokensPerSecond == nil, "a turn with no text yet has no pace")
var backlog = TurnFollowing.Pace()
backlog.observe(tokens: 4000, at: 0)
backlog.observe(tokens: 4040, at: 2)
precondition(!backlog.isFast, "what arrived at once marks the start and does not count")
var atThreshold = TurnFollowing.Pace()
atThreshold.observe(tokens: 1, at: 0)
atThreshold.observe(tokens: 101, at: 2)
precondition(!atThreshold.isFast, "50 tokens a second is still followed")
atThreshold.observe(tokens: 103, at: 2)
precondition(atThreshold.isFast, "faster is not")

/// Where following takes the list, with a 100 pt bar over the visible area.
func follow(_ pace: TurnFollowing.Pace, _ offset: CGFloat, latest: CGFloat, top: CGFloat) -> TurnFollowing.Move {
    TurnFollowing.move(pace: pace, offset: offset, latest: latest, messageTop: top, topInset: 100)
}

precondition(follow(slow, 300, latest: 2000, top: 500) == .latest, "a reply a reader keeps up with is followed past a page")
precondition(follow(slow, 1900, latest: 2600, top: 500) == .latest, "to its end")
precondition(follow(fast, 0, latest: 300, top: 500) == .latest, "a fast one within a page shows the newest content")
precondition(follow(fast, 300, latest: 2000, top: 500) == .stop(400), "past a page it stops with the message at the top")
precondition(follow(fast, 300, latest: 400, top: 500) == .stop(400), "exactly a page is the last step")
precondition(follow(fast, 1900, latest: 2600, top: 500) == .stop(1900), "followed past the page while slow, it stops where it is")
print("ok: a turn is followed to its end unless it streams faster than 50 tokens a second, then for a page")

// A reopened session comes back as a new task that first replays the whole
// history, under its own numbering and times. The conversation keeps the
// events it has, reads past the replay, and takes what follows it.
let firstID = UUID()
let history = [
    event(1, "prompt", ["id": .string(firstID.uuidString), "text": .string("Tell me a story")]),
    event(2, "messageStarted"), event(3, "thinking", ["text": .string("A short one")]),
    event(4, "text", ["text": .string("Once")]), event(5, "text", ["text": .string(" upon")]),
    event(6, "text", ["text": .string(" a")]), event(7, "text", ["text": .string(" time")]),
    event(8, "finished"),
    event(9, "steer", ["text": .string("From another chat")]),
    event(10, "messageStarted"), event(11, "message", ["text": .string("Noted.")]), event(12, "finished"),
]
var reopened = ChatRecord(summary: ChatSummary(title: "Story", lastInteraction: Date()))
reopened.task = TaskHandle(taskID: .make(), kind: .agent)
reopened.events = history
let before = ChatTranscript(events: reopened.events, sending: [sent]) { _ in nil }.messages
reopened.reopen(as: TaskHandle(taskID: .make(), kind: .agent))
precondition(reopened.events == history && reopened.cursor == .start, "the history stays while the new task is read from its start")
// the replay, in two batches, coalesced and numbered its own way
precondition(reopened.take([
    event(1, "prompt", ["id": .string(firstID.uuidString), "text": .string("Tell me a story")]),
    event(2, "messageStarted"), event(3, "thinking", ["text": .string("A short one")]),
]).isEmpty)
precondition(reopened.events == history && reopened.cursor == EventSeq(3))
precondition(ChatTranscript(events: reopened.events, sending: [sent]) { _ in nil }.messages == before,
             "while the replay comes in, the conversation shows what it showed")
let restOfReplay = [
    event(4, "text", ["text": .string("Once upon a time")]), event(5, "finished"),
    event(6, "steer", ["text": .string("From another chat")]),
    event(7, "messageStarted"), event(8, "message", ["text": .string("Noted.")]), event(9, "finished"),
    event(10, "prompt", ["id": .string(sent.id.uuidString), "text": .string("Build it")]),
    event(11, "text", ["text": .string("Done")]),
]
var relaunched = try JSONDecoder().decode(ChatRecord.self, from: JSONEncoder().encode(reopened))
precondition(relaunched.cursor == EventSeq(3), "a replay half read is saved with the record")
precondition(relaunched.take(restOfReplay).map(\.seq) == [EventSeq(10), EventSeq(11)], "and goes on after a relaunch")
precondition(reopened.take(restOfReplay).map(\.seq) == [EventSeq(10), EventSeq(11)], "what follows the replay is taken")
precondition(reopened.events.count == history.count + 2 && reopened.cursor == EventSeq(11))
let after = ChatTranscript(events: reopened.events) { _ in nil }.messages
// `before` ends with the message on its way and the summary under it
precondition(Array(after.prefix(before.count - 2)) == Array(before.prefix(before.count - 2)), "the rows already shown keep their ids")
precondition(after[before.count - 2].id == before[before.count - 2].id, "and the message its echo takes the place of")
precondition(Set(after.map(\.id)).count == after.count, "and no id repeats, though the numbering started again")
precondition(after.last { $0.role == .user }?.id == sent.id && after.last?.text == "Done")
precondition(reopened.take([event(12, "text", ["text": .string(" now")])]).count == 1, "after the replay, everything is taken")
var unknownHistory = ChatRecord(summary: ChatSummary(title: "Lost", lastInteraction: Date()))
unknownHistory.events = history
unknownHistory.reopen(as: TaskHandle(taskID: .make(), kind: .agent))
precondition(unknownHistory.take([event(1, "prompt", ["id": .string(sent.id.uuidString), "text": .string("Build it")])]).count == 1,
             "a task that replays nothing starts with the new message")
var firstTask = ChatRecord(summary: ChatSummary(title: "New", lastInteraction: Date()))
firstTask.reopen(as: TaskHandle(taskID: .make(), kind: .agent))
precondition(firstTask.take([event(1, "error", ["message": .string("Sign in first")])]).count == 1,
             "a conversation with no history reads its first task from the start, an early error included")
var sameTask = reopened
sameTask.reopen(as: reopened.task!)
precondition(sameTask.events == reopened.events && sameTask.cursor == EventSeq(12), "the same task again reads on")
// Compact… reopens a stopped session with no message after the replay:
// the compaction it asked for is new, one already in the history is not.
var compacted = ChatRecord(summary: ChatSummary(title: "Long", lastInteraction: Date()))
compacted.task = TaskHandle(taskID: .make(), kind: .agent)
compacted.events = history + [event(13, "compactionStarted"), event(14, "compactionFinished", ["outcome": .string("compacted")])]
compacted.reopen(as: TaskHandle(taskID: .make(), kind: .agent))
let compactionReplay = history + [event(13, "compactionStarted"), event(14, "compactionFinished", ["outcome": .string("compacted")])]
precondition(compacted.take(compactionReplay).isEmpty, "a compaction in the history is part of the replay")
let asked = compacted.take([event(15, "compactionStarted"), event(16, "compactionFinished", ["outcome": .string("tooShort")])])
precondition(asked.map(\.kind) == ["compactionStarted", "compactionFinished"], "the one asked for after a reopen is taken")
print("ok: a reopened session's replay is read past, and the conversation keeps its rows")

checkReplayEnd()

checkAbandonedApproval()
checkDuplicateApprovals()

/// A Compact… that compacted leaves a row where it happened, carrying the
/// summary the conversation goes on from; one that did not leaves none.
/// An older session recorded its compaction without the summary: the row
/// is there, with nothing to open.
let compactionSummary = "The user is building a tweak; <the hook> loads & logs."
let compactedLog = history + [
    event(13, "compactionStarted"),
    event(14, "compactionFinished", [
        "outcome": .string("compacted"), "messagesCompacted": .number(6), "summary": .string(compactionSummary),
    ]),
    event(15, "prompt", ["id": .string(UUID().uuidString), "text": .string("Carry on")]),
]
let compactedRows = ChatTranscript(events: compactedLog) { _ in nil }.messages
let compactionIndex = compactedRows.firstIndex { $0.role == .compaction }
precondition(compactedRows.count(where: { $0.role == .compaction }) == 1, "one row for the compaction")
precondition(compactionIndex.map { compactedRows[$0].text } == compactionSummary, "the row keeps the summary as written")
precondition(compactionIndex.map { compactedRows[$0 - 1].text } == "Noted.", "after the reply it followed")
precondition(compactionIndex.map { compactedRows[$0 + 1].role } == .user, "before the message sent after it")
precondition(ChatTranscript(events: compactedLog) { _ in nil }.messages.map(\.id) == compactedRows.map(\.id),
             "the row's id comes from its event, built again or not")
let notCompacted = ChatTranscript(events: history + [
    event(13, "compactionStarted"), event(14, "compactionFinished", ["outcome": .string("tooShort")]),
]) { _ in nil }
precondition(!notCompacted.messages.contains { $0.role == .compaction } && !notCompacted.isCompacting,
             "a compaction that left the chat as it was shows no row")
let olderCompaction = ChatTranscript(events: history + [
    event(13, "compactionStarted"),
    event(14, "compactionFinished", ["outcome": .string("compacted"), "messagesCompacted": .number(6)]),
]) { _ in nil }
precondition(olderCompaction.messages.last?.role == .compaction && olderCompaction.messages.last?.text == "",
             "an older session's compaction has its row, with no summary")
let textAfter = ChatTranscript(events: [
    event(1, "messageStarted"), event(2, "text", ["text": .string("Before")]),
    event(3, "compactionFinished", ["outcome": .string("compacted"), "summary": .string("S")]),
    event(4, "text", ["text": .string("After")]),
]) { _ in nil }.messages
precondition(textAfter.map(\.text) == ["Before", "S", "After"], "text after the row never lands above it")
/// The agent's own compaction (apelin_conversation_compact) comes inside
/// its turn: the row is where it happened, and the turn goes on under it
/// at once, the next thought taking the place of the summary standing in.
let midTurn = [
    event(1, "prompt", ["id": .string(UUID().uuidString), "text": .string("Go on")]),
    event(2, "messageStarted"),
    event(3, "toolCall", [
        "id": .string("c1"), "tool": .string("apelin_conversation_compact"), "arguments": .string(#"{"reason":"Save space"}"#),
    ]),
    event(4, "toolResult", ["id": .string("c1"), "output": .string("Apelin compacts this conversation before your next step.")]),
    event(5, "compactionStarted"),
    event(6, "compactionFinished", ["outcome": .string("compacted"), "summary": .string("S")]),
]
let compactingTurn = ChatTranscript(events: midTurn) { _ in nil }
let midRows = compactingTurn.messages
precondition(compactingTurn.isWorking && !compactingTurn.isCompacting, "the turn still runs once compacted")
precondition(midRows.dropLast().last?.role == .compaction, "the row where it happened")
precondition(midRows.last?.role == .thinking(seconds: nil, tools: 0), "and a running summary under it at once")
let goneOn = ChatTranscript(events: midTurn + [event(7, "messageStarted")]) { _ in nil }.messages
precondition(goneOn.last?.id == midRows.last?.id && goneOn.last?.role.isThinking == true,
             "the next thought takes the stand-in's place")
precondition(midRows.dropLast(2).last?.trace.map(\.text) == ["Compact the context"],
             "the call is in the trace above it, by its title: \(midRows.map(\.trace))")
let olderResult = try JSONValue.object(["outcome": .string("compacted"), "messagesCompacted": .number(6)])
    .decode(AgentCompactionResult.self)
precondition(olderResult == AgentCompactionResult(outcome: .compacted, messagesCompacted: 6),
             "a result recorded before the summary was kept still decodes")
print("ok: a Compact… that compacted is a row where it happened, which opens the summary")

/// A name the reader gives a conversation is kept: the agent's `title`
/// events and the first message's opening no longer replace it, a name of
/// nothing but spaces changes nothing, and the name survives a relaunch.
var renamed = ChatSummary.untitled(lastInteraction: Date(), projectName: nil)
renamed.suggestTitle("Opening words")
precondition(renamed.title == "Opening words" && renamed.isNamedByReader == nil, "an unnamed conversation takes suggestions")
precondition(!renamed.rename(to: " \n\t "), "a name with nothing in it is refused")
precondition(renamed.title == "Opening words" && renamed.isNamedByReader == nil, "and changes nothing")
precondition(renamed.rename(to: "  Release checklist  "))
precondition(renamed.title == "Release checklist" && renamed.isNamedByReader == true, "the typed name, trimmed")
renamed.suggestTitle("Agent title after the rename")
precondition(renamed.title == "Release checklist", "a host title after a rename does not replace it")
let renamedFile = try JSONEncoder().encode(ChatRecord(summary: renamed))
var relaunchedNamed = try JSONDecoder().decode(ChatRecord.self, from: renamedFile).summary
precondition(relaunchedNamed.title == "Release checklist" && relaunchedNamed.isNamedByReader == true, "the name survives a relaunch")
relaunchedNamed.suggestTitle("Title replayed from the start of the task")
precondition(relaunchedNamed.title == "Release checklist", "a replayed title after a relaunch does not replace it either")
precondition(relaunchedNamed.rename(to: "Second name") && relaunchedNamed.title == "Second name", "the reader can rename again")
let olderSummary = try JSONDecoder().decode(ChatSummary.self, from: Data("""
{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"Old","updated":0,"isPinned":false,"isWorking":false}
""".utf8))
precondition(olderSummary.isNamedByReader == nil, "a file from before renaming reads as unnamed")
print("ok: a renamed conversation keeps its name over the agent's titles and across a relaunch")

/// An untitled conversation is kept as no title: shown as New Chat in the
/// language the app runs in now, and named after its first message. One an
/// earlier version saved as the words New Chat, in any of the app's
/// languages, reads as untitled too, unless the reader typed them.
var fresh = ChatSummary.untitled(lastInteraction: Date(), projectName: "Clock")
precondition(fresh.isUntitled && fresh.displayTitle == String(localized: "New Chat"), "a new conversation has only a placeholder")
let freshFile = try JSONEncoder().encode(ChatRecord(summary: fresh))
let freshSaved = try JSONDecoder().decode(ChatRecord.self, from: freshFile).summary
precondition(freshSaved.isUntitled && freshSaved.title.isEmpty, "and is saved with no title")
fresh.nameAfterFirstMessage(text: "Hook the lock screen", attachmentName: "notes.txt")
precondition(!fresh.isUntitled && fresh.title == "Hook the lock screen", "its first message names it")
fresh.nameAfterFirstMessage(text: "Then the home screen", attachmentName: nil)
precondition(fresh.title == "Hook the lock screen", "a later message does not")
fresh.suggestTitle("Lock screen tweak")
precondition(fresh.displayTitle == "Lock screen tweak", "the agent's title replaces the first message's")
var attachedOnly = ChatSummary.untitled(lastInteraction: Date(), projectName: nil)
attachedOnly.nameAfterFirstMessage(text: "", attachmentName: "crash.ips")
precondition(attachedOnly.title == "crash.ips", "a message of attachments alone is named after the first")
var nothingSent = ChatSummary.untitled(lastInteraction: Date(), projectName: nil)
nothingSent.nameAfterFirstMessage(text: "", attachmentName: nil)
precondition(nothingSent.isUntitled, "nothing to name it after leaves it untitled, never the words New Chat")
var longOpening = ChatSummary.untitled(lastInteraction: Date(), projectName: nil)
longOpening.nameAfterFirstMessage(text: String(repeating: "a", count: 200), attachmentName: nil)
precondition(longOpening.title.count == 80, "the opening is its first 80 characters")

func savedSummary(title: String, namedByReader: Bool? = nil) throws -> ChatSummary {
    let named = namedByReader.map { ",\"isNamedByReader\":\($0)" } ?? ""
    let file = "{\"id\":\"6F9619FF-8B86-D011-B42D-00C04FC964FF\",\"title\":\"\(title)\","
        + "\"updated\":0,\"isPinned\":false,\"isWorking\":false\(named)}"
    return try JSONDecoder().decode(ChatSummary.self, from: Data(file.utf8))
}

var savedUntitled = try savedSummary(title: "New Chat")
precondition(savedUntitled.isUntitled && savedUntitled.displayTitle == String(localized: "New Chat"),
             "an earlier version's New Chat reads as untitled")
savedUntitled.nameAfterFirstMessage(text: "Make a tweak", attachmentName: nil)
precondition(savedUntitled.title == "Make a tweak", "and is still named after its first message")
let typedNewChat = try savedSummary(title: "New Chat", namedByReader: true)
precondition(typedNewChat.title == "New Chat", "a reader who typed New Chat keeps it")
let otherTitle = try savedSummary(title: "Docs")
precondition(otherTitle.title == "Docs", "any other title stays as it was")

/// New Chat in every language a bundle has, read from its tables
let languages = FileManager.default.temporaryDirectory.appendingPathComponent("apelin-languages-" + UUID().uuidString)
for (language, translation) in [("ja", "新規チャット"), ("fr", "Nouvelle discussion"), ("ar", "محادثة جديدة")] {
    let folder = languages.appendingPathComponent(language + ".lproj")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("\"New Chat\" = \"\(translation)\";\n\"Send\" = \"-\";\n".utf8)
        .write(to: folder.appendingPathComponent("Localizable.strings"))
}

let placeholders = ChatSummary.placeholderTitles(in: Bundle(path: languages.path)!)
try FileManager.default.removeItem(at: languages)
precondition(placeholders == ["New Chat", "新規チャット", "Nouvelle discussion", "محادثة جديدة"],
             "every localization's New Chat and the key itself: \(placeholders)")
print("ok: an untitled conversation is a state, shown in today's language and named after its first message")

do {
    /// Whether two row arrays are one storage: a transcript handed back
    /// from the cache rather than built again.
    func sameStorage(_ lhs: [ChatMessage], _ rhs: [ChatMessage]) -> Bool {
        lhs.withUnsafeBufferPointer { a in rhs.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress } }
    }
    let senderTurn = [
        event(1, "prompt", ["id": .string(UUID().uuidString), "text": .string("From afar"), "from": .string("s1")]),
        event(2, "messageStarted"), event(3, "thinking", ["text": .string("Looking")]),
        event(4, "toolCall", ["id": .string("t1"), "tool": .string("file_list")]), event(5, "toolResult", ["id": .string("t1")]),
        event(6, "message", ["text": .string("First reply")]), event(7, "finished"),
    ]
    var titles = ["s1": "Docs"]
    var cache = ChatTranscriptCache()
    var chat = ChatRecord(summary: ChatSummary(title: "Cached", lastInteraction: Date()), events: senderTurn)
    // before any of these turns has gone quiet
    let early = Date(timeIntervalSince1970: 0)
    func cached(_ record: ChatRecord, followed: Set<UUID> = [], now: Date = early) -> ChatTranscript {
        cache.transcript(of: record, now: now, isFollowed: { followed.contains($0) }, conversationTitle: { titles[$0] }) {
            _ in nil
        }
    }
    func fresh(_ record: ChatRecord) -> [ChatMessage] {
        ChatTranscript(events: record.events, sending: record.sending ?? [], conversationTitle: { titles[$0] }, now: early) {
            _ in nil
        }
        .messages
    }
    let first = cached(chat)
    precondition(sameStorage(first.messages, cached(chat).messages), "nothing changed: the transcript built before")

    chat.events += [event(8, "prompt", ["text": .string("Again")]), event(9, "messageStarted"),
                    event(10, "text", ["text": .string("Streaming")])]
    let streamed = cached(chat)
    precondition(!sameStorage(first.messages, streamed.messages), "new events build it again")
    precondition(streamed.messages == fresh(chat) && streamed.isWorking, "as a transcript of the same events")
    precondition(streamed.messages[0].text == first.messages[0].text)

    chat.sending = [ComposerDraft(text: "Queued while it runs")]
    let sending = cached(chat)
    precondition(!sameStorage(streamed.messages, sending.messages), "a message on its way builds it again")
    precondition(sending.messages.last?.text == "Queued while it runs" && sending.messages.last?.isQueued == true)
    chat.sending = [ComposerDraft(id: chat.sending![0].id, text: "Typed again and resent")]
    precondition(cached(chat).messages.last?.text == "Typed again and resent", "a draft resent under its id")

    titles["s1"] = "Renamed Docs"
    let renamed = cached(chat)
    precondition(renamed.messages[0].sender == ChatTranscript.senderLine("Renamed Docs"), "a sender renamed shows")
    precondition(sameStorage(renamed.messages, cached(chat).messages))

    // the page's conversation stays while another one is built; followed
    // ones stay whatever is built
    let other = ChatRecord(summary: ChatSummary(title: "Other", lastInteraction: Date()), events: senderTurn)
    let followed = ChatRecord(summary: ChatSummary(title: "Followed", lastInteraction: Date()), events: senderTurn)
    let keepers: Set = [followed.summary.id]
    let followedFirst = cached(followed, followed: keepers)
    let shown = cached(chat, followed: keepers)
    _ = cached(followed, followed: keepers)
    precondition(sameStorage(shown.messages, cached(chat, followed: keepers).messages), "a followed build keeps the page's")
    _ = cached(other, followed: keepers)
    precondition(!sameStorage(shown.messages, cached(chat, followed: keepers).messages), "another page's drops it")
    precondition(sameStorage(followedFirst.messages, cached(followed, followed: keepers).messages))
    cache.remove(followed.summary.id)
    precondition(!sameStorage(followedFirst.messages, cached(followed, followed: keepers).messages))

    // a rebuilt row equal to the one shown is that very value
    let rows = fresh(chat)
    let rebuilt = fresh(chat)
    let reused = ChatTranscriptCache.reusing(rows, in: rebuilt)
    precondition(reused == rows && rows.contains { !$0.trace.isEmpty })
    precondition(!zip(rebuilt, rows).contains { !$0.trace.isEmpty && sameStorage($0.trace, $1.trace) })
    precondition(zip(reused, rows).allSatisfy { sameStorage($0.trace, $1.trace) }, "unchanged rows share their storage")

    // a turn gone quiet is built again once its deadline has passed, when
    // the page's wake asks, with the running summary standing in
    let quietChat = ChatRecord(summary: ChatSummary(title: "Quiet", lastInteraction: Date()), events: replied)
    let beforeQuiet = cached(quietChat, now: replyAt.addingTimeInterval(1))
    let quietAt = replyAt.addingTimeInterval(ChatTranscript.quietInterval)
    precondition(beforeQuiet.messages.last?.role == .assistant && beforeQuiet.quietDeadline == quietAt)
    precondition(sameStorage(beforeQuiet.messages, cached(quietChat, now: quietAt.addingTimeInterval(-0.1)).messages),
                 "before the deadline, the transcript built before")
    let wentQuiet = cached(quietChat, now: quietAt.addingTimeInterval(0.05))
    precondition(wentQuiet.messages.last?.role == .thinking(seconds: nil, tools: 0) && wentQuiet.quietDeadline == nil,
                 "past it, built again with the stand-in")
    precondition(Array(wentQuiet.messages.dropLast()) == beforeQuiet.messages)
    precondition(sameStorage(wentQuiet.messages, cached(quietChat, now: quietAt.addingTimeInterval(5)).messages),
                 "and then held")
    print("ok: a transcript is built again only when its events, its messages on their way, a sender's title or the turn's quiet change")
}

/// A conversation recorded before the tools were renamed titles its calls as
/// one recorded today does, and every earlier name has a title of its own.
func callTitles(_ tools: [String]) -> [String] {
    let calls = tools.enumerated().map { index, tool in
        event(UInt64(index + 1), "toolCall", [
            "id": .string("c\(index)"), "tool": .string(tool), "arguments": .string("{\"path\":\"a.m\",\"name\":\"Demo\"}"),
        ])
    }
    return ChatTranscript(events: calls + [event(UInt64(tools.count + 1), "finished")]) { _ in nil }
        .messages.flatMap(\.trace).filter { $0.role == .tool }.map(\.text)
}

let earlierNames = AgentToolName.legacyNames.keys.sorted()
let earlierTitles = callTitles(earlierNames)
precondition(earlierTitles.count == earlierNames.count)
precondition(earlierTitles == callTitles(earlierNames.compactMap { AgentToolName.canonical($0)?.rawValue }))
precondition(!earlierTitles.contains { $0.contains("_") }, "an earlier name is titled, not spelled out")
print("ok: calls recorded under the earlier tool names read as today's do")

/// A web fetch is titled by the site it reads.
func webFetchTitle(_ arguments: String) -> String? {
    let call = event(1, "toolCall", [
        "id": .string("w"), "tool": .string(AgentToolName.webFetch.rawValue), "arguments": .string(arguments),
    ])
    return ChatTranscript(events: [call, event(2, "finished")]) { _ in nil }
        .messages.flatMap(\.trace).first { $0.role == .tool }?.text
}

precondition(webFetchTitle(#"{"url":"https://docs.example.com/guide?x=1"}"#) == "Read docs.example.com")
precondition(webFetchTitle("{}") == "Read a webpage")
print("ok: a web fetch is titled by its site")

checkTranscriptFold()

checkToolCallDetail()

checkTraceStep()

checkDroppedMessages()
checkVideoAttachments()

checkDeletedProjects()

checkContainerDataFolder()

checkCompletedBuilds()

checkStarPromptState()

try checkSidebarOrder()
checkWorkspaceChatSelection()

checkProjectMenuOrder()

checkChatDeletion()

try checkChatUnread()

checkForcePushCard()

checkSquashCard()

checkQuestionCard()
checkSignInElsewhere()
checkModelSwitchFit()

checkChatForkHistory()
checkConversationSource()
checkStreamPacing()

try checkSidebarTree()
checkChatLineage()
checkProcessPresentation()
checkActivityLayout()
checkToolCallSections()
checkUntrackedGroup()

checkRetiredProviderCleanup()
checkAccountPreferences()
