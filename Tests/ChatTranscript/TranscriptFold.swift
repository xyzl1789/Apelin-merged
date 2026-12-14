import ApelinCore
import ApelinProtocol
import Foundation

/// 验证整段历史的增量索引、远跳和双向移动。每次从不同位置重放时，seq 可以重复。
private func checkHistoryWindows() {
    let ids = (0 ..< 241).map { _ in UUID() }
    let report = UUID(), pending = UUID()
    var events: [TaskEvent] = []
    var index = ChatHistory.Index()
    var queueOffset = 0
    var replyOffset = 0
    for (turn, id) in ids.enumerated() {
        if turn == 35 {
            queueOffset = events.count
            events.append(event(1, "pendingQueue", ["messages": .array([
                .object(["id": .string(pending.uuidString), "text": .string("稍后发送")])
            ])]))
        }
        events.append(event(1, "prompt", ["id": .string(id.uuidString), "text": .string("问题\(turn)"),
                                          "at": .number(5 + Double(turn))]))
        if turn == 37 { replyOffset = events.count }
        events.append(event(2, "message", ["text": .string("回答\(turn)")]))
        if turn == 40 {
            events.append(event(3, "prompt", ["id": .string(report.uuidString), "text": .string("报告"),
                                               "from": .string("worker"), "reports": .array([])]))
        }
        if turn.isMultiple(of: 17) { index.extend(events) }
    }
    index.extend(events)
    precondition(index.entries.count == ids.count + 1 && index.turnCount == ids.count)
    precondition(index.entries[37].sentAt == Date(timeIntervalSince1970: 42))
    precondition(index.window(around: report) == index.window(around: ids[40]))
    precondition(index.window(around: ids.last!) == index.latest())
    precondition(index.window(around: pending) == nil)
    let target = index.window(around: ids[37])!
    precondition(target.contains(37) && target.count == ChatHistory.turns)
    precondition(index.offsets(for: target).count <= ChatHistory.turns * 2 + 2, "远跳没有重放后面的两百轮")
    let latest = index.offsets(for: index.latest())
    precondition(index.pendingOffset(before: latest.lowerBound) == queueOffset)
    precondition(index.pendingOffset(before: 0) == nil && index.pendingOffset(before: queueOffset) == nil)
    precondition(index.pendingOffset(before: queueOffset + 1) == queueOffset)
    var record = ChatRecord(summary: ChatSummary(title: "长会话", lastInteraction: Date()))
    record.events = events
    var cache = ChatTranscriptCache()
    let tail = cache.transcript(of: record, from: latest.lowerBound, history: index, now: Date(),
                                isFollowed: { _ in false }, conversationTitle: { _ in nil }, attachment: { _ in nil })
    precondition(tail.pendingMessages.map(\.id) == [pending])
    var window = index.latest()
    while let previous = index.moved(window, earlier: true) {
        precondition(previous.lowerBound < window.lowerBound && previous.overlaps(window))
        precondition(previous.count <= ChatHistory.turns + ChatHistory.step)
        window = previous
    }
    precondition(window.lowerBound == 0)
    while let next = index.moved(window, earlier: false) {
        precondition(next.upperBound > window.upperBound && next.overlaps(window))
        precondition(next.count <= ChatHistory.turns + ChatHistory.step)
        window = next
    }
    precondition(window.upperBound == ids.count)
    for id in ids.suffix(150) {
        events.append(event(3, "checkpoint", ["id": .string(id.uuidString)]))
    }
    events.append(event(4, "messageEdited", ["id": .string(ids[37].uuidString), "text": .string("提问修改")]))
    events.append(event(5, "replyEdited", ["id": .string(ids[37].uuidString), "text": .string("回答修改")]))
    events.append(event(6, "checkpoint", ["id": .string(ids[37].uuidString)]))
    events.append(event(7, "replyDeleted", ["id": .string(ids[39].uuidString)]))
    index.extend(events)
    let relevant = index.laterChanges(in: index.offsets(for: target), events: events)
    precondition(relevant == Array((events.count - 4) ..< events.count),
                 "只应按文件顺序补入本页的四次修改，跳过其他消息的 150 条检查点")
    precondition(index.laterChanges(in: index.offsets(for: index.latest()), events: events).isEmpty)
    let page = index.page(target, in: events, conversationTitle: { _ in nil }, attachment: { _ in nil })
    let full = ChatTranscript(events: events, runEnded: true) { _ in nil }.messages
    precondition(index.entries[37].text == "提问修改" && page.first { $0.id == ids[37] }?.hasCheckpoint == true)
    let reply = ChatTranscript.rowID(forEventAt: replyOffset)
    precondition(page.first { $0.id == reply }?.text == "回答修改")
    precondition(page.first { $0.id == reply } == full.first { $0.id == reply })
    let lastTurn = ids[target.upperBound - 1]
    let boundary = page.last { $0.turnMessageID == lastTurn && $0.isReply }
    precondition(boundary != nil && boundary == full.last { $0.turnMessageID == lastTurn && $0.isReply },
                 "页末回复的时间和操作应与完整回放一致")
    precondition(!page.contains { $0.isQueued || $0.text == "回答39" })
    events.append(event(8, "historyRewound", ["id": .string(ids[38].uuidString)]))
    index.extend(events)
    precondition(index.turnCount == 38 && index.entries.count == 38)
    precondition(index.window(around: report) == nil && index.window(around: ids[38]) == nil)
    precondition(index.moved(window, earlier: true) == nil)
    let rewound = index.page(index.latest(), in: events, conversationTitle: { _ in nil }, attachment: { _ in nil })
    precondition(rewound.last { $0.role == .user }?.id == ids[37])
    record.events = events
    let first = index.offsets(for: index.latest()).lowerBound
    let now = Date(timeIntervalSince1970: 100)
    var preloaded = ChatTranscriptCache()
    let warm = preloaded.transcript(of: record, from: first, history: index, now: now,
                                    isFollowed: { _ in false }, conversationTitle: { _ in nil }, attachment: { _ in nil })
    var foreground = ChatTranscriptCache()
    foreground.stage(preloaded, for: record.summary.id)
    let taken = foreground.transcript(of: record, from: first, history: index, now: now,
                                      isFollowed: { _ in false }, conversationTitle: { _ in nil }, attachment: { _ in nil })
    precondition(!warm.messages.isEmpty && warm.messages.withUnsafeBufferPointer { original in
        taken.messages.withUnsafeBufferPointer { $0.baseAddress == original.baseAddress }
    }, "接管已预热的尾页时不应在主线程重放被撤回的轮次")
    precondition(taken.endEvent == events.count && taken.pendingMessages.map(\.id) == [pending])
    record.events.append(event(9, "pendingQueue", ["messages": .array([])]))
    record.events.append(event(10, "messageEdited", ["id": .string(ids[37].uuidString), "text": .string("再次修改")]))
    index.extend(record.events)
    let caughtUp = foreground.transcript(of: record, from: first, history: index, now: now,
                                         isFollowed: { _ in false }, conversationTitle: { _ in nil }, attachment: { _ in nil })
    let rebuilt = ChatTranscript(events: Array(record.events[first...]), firstEvent: first, now: now) { _ in nil }
    expectSame(caughtUp, rebuilt, "回退后的尾页接管与增量追加")
    precondition(caughtUp.pendingMessages.isEmpty && caughtUp.endEvent == record.events.count)
    index.extend([])
    precondition(index.entries.isEmpty && index.offsets(for: index.latest()).isEmpty)
    let fallback = ChatTranscript.rowID(forEventAt: 1)
    index.extend([event(1, "title"), event(1, "prompt", ["text": .string("无编号")])])
    precondition(index.entries.first?.id == fallback && index.window(around: fallback) == (0 ..< 1))

    let text = "正文\n![图](ok.png)\n![图](missing.png)"
    let row = ChatMessage(role: .assistant, text: text)
    let file = ComposerAttachment(name: "ok.png", data: Data([1]), isImage: true)
    let shown = ChatTranscript.applyingInlineFiles(to: row, references: ChatInlineFiles.imageReferences(in: text)) {
        $0 == file.name ? file : nil
    }
    precondition(shown.attachments == [file] && shown.text == "正文\n![图](missing.png)")
    precondition(shown.originalReply == text && row.text == text && row.attachments.isEmpty)
}

/// 在同一个查询里跨越整页、半页和实时尾页，逐个从目标窗口重新找回原文。
private func checkChatSearch() {
    let query = "1103945342"
    let ids = (0 ..< 67).map { _ in UUID() }
    let report = UUID()
    var events: [TaskEvent] = []
    for (turn, id) in ids.enumerated() {
        let prompt = turn == 0 ? "📎\(query) 和 \(query)" : "问题\(turn)"
        events.append(event(1, "prompt", ["id": .string(id.uuidString), "text": .string(prompt)]))
        var reply = "回答\(turn)"
        switch turn {
        case 1: reply = "[隐藏的地址](https://example.org/\(query))"
        case 2: reply = query // 页外删除
        case 19: reply = "**\(query)** [\(query)](https://example.org/\(query))"
        case 20: reply = "```text\n[原文](\(query))\n```"
        case 41: reply = "| 账号 |\n| --- |\n| \(query) |"
        case 66: reply = String(repeating: "长行\n", count: 200) + query
        default: break
        }
        events.append(event(2, "message", ["text": .string(reply)]))
        if turn == 27 {
            events.append(event(3, "compactionFinished", ["outcome": .string("compacted"), "summary": .string("摘要 \(query)")]))
        }
        if turn == 46 {
            events.append(event(4, "prompt", ["id": .string(report.uuidString), "from": .string("worker"),
                                              "reports": .array([]), "text": .string("协作正文\n\(query)")]))
        }
    }
    events.append(event(5, "replyDeleted", ["id": .string(ids[2].uuidString)]))
    events.append(event(6, "messageEdited", ["id": .string(ids[35].uuidString), "text": .string(query)]))
    var index = ChatHistory.Index()
    index.extend(events)
    func page(_ window: Range<Int>) -> [ChatMessage] {
        index.page(window, in: events, conversationTitle: { _ in nil }, attachment: { _ in nil })
    }
    var live = page(index.latest())
    let results = ChatSearchResults.scan(query, index: index, events: events, live: live)!
    let anchors = [ids[0], ids[0], ids[19], ids[19], ids[20], ids[27], ids[35], ids[41], report, ids[66]]
    precondition(results.count == 10 && results.match(at: -1) == nil && results.match(at: 10) == nil)
    for (position, anchor) in anchors.enumerated() {
        let match = results.match(at: position)!
        precondition(match.anchor == anchor && results.position(of: match) == position)
        let rows = ChatProcessPresentation.rows(page(index.window(around: anchor)!)) { _ in false }
        let row = rows.first { $0.id == match.messageID }!
        let body = results.highlight(for: row, current: match)!
        precondition(body.current == match.range && body.ranges[match.occurrence] == match.range)
        precondition((body.text as NSString).substring(with: match.range) == query)
        precondition(results.highlight(for: row, current: nil)?.current == nil)
        if position == 0 { precondition(match.range.location == 2) }
        if position == 1 || position == 3 { precondition(match.occurrence == 1) }
        if position == 5 { precondition(row.role == .compaction) }
        if position == 8 { precondition(row.isCooperating) }
    }
    let last = results.match(at: 9)!
    let offset = live.firstIndex { $0.id == last.messageID }!
    live[offset].text += " \(query)"
    precondition(results.highlight(for: live[offset], current: last) == nil)
    let pending = results.highlight(for: live[offset], current: last, streaming: true)
    precondition(pending?.current == last.range && pending?.ranges.count == 1)
    let grown = results.replacingTail(live, index: index, query: query)
    precondition(grown.count == 11 && grown.position(of: last) == 9 && grown.match(at: 10)?.occurrence == 1)
    live[offset].text = "已移除"
    let shrunk = grown.replacingTail(live, index: index, query: query)
    precondition(shrunk.count == 9 && shrunk.position(of: last) == nil && shrunk.match(at: 8) == results.match(at: 8))
    precondition(ChatSearchMatcher.ranges(of: "cafe", in: "☕ Café").count == 1)
    precondition(ChatSearchMatcher.body(of: ChatMessage(role: .tool, text: query)) == nil)
    precondition(ChatSearchResults.scan("", index: index, events: events, live: live) == nil)
    print("通过：跨页搜索的十处高亮、重复步进、尾页更新与历史修改")
}

/// 审批、思考和调用混排的长过程只计实际工具，回复后重新计数。
private func checkLongProcessCounts() {
    var steps: [ChatMessage] = []
    for call in 0 ..< 512 {
        steps.append(ChatMessage(role: .tool, text: "操作\(call)"))
        if call.isMultiple(of: 8) {
            steps.append(ChatMessage(role: .approval(.approve), text: "批准"))
            steps.append(ChatMessage(role: .thinking(seconds: 1, tools: 0), text: "继续"))
        }
    }
    let separator = ChatMessage(role: .assistant, text: "小结")
    let last = ChatMessage(role: .tool, text: "最后一次")
    let rows = ChatTranscript.presentationRows(steps + [separator, last])
    precondition(rows.count == 3 && rows[1] == separator)
    precondition(rows[0].role == .thinking(seconds: 64, tools: 512) && rows[0].trace == steps)
    precondition(rows[2].role == .thinking(seconds: 0, tools: 1) && rows[2].trace == [last])
}

/// A transcript read in batches, and shown again at other times, is the one
/// built from every event at once: `ChatTranscript.append` and the cache
/// that uses it, over random logs split at random, at times either side of
/// the quiet deadline.
func checkTranscriptFold() {
    checkHistoryWindows()
    checkChatSearch()
    checkLongProcessCounts()
    checkPayloadReaders()
    checkRunActivity()
    var seen = FoldCoverage()
    for seed in UInt64(1) ... 64 {
        checkFold(seed: seed, seen: &seen)
    }
    for seed in UInt64(1) ... 32 {
        checkCache(seed: seed, seen: &seen)
    }
    seen.expectEverything()
    print("ok: a transcript read in batches, its cache too, is the one built from every event at once "
        + "(\(seen.states) states)")
}

/// 后台只读运行状态，不依赖消息行。对每个批次边界检查冷读、增量和两条会话的隔离。
private func checkRunActivity() {
    let events = [
        event(1, "prompt"),
        event(2, "messageStarted"),
        event(3, "thinking", ["text": .string("持续输出")]),
        event(4, "approvalRequested", ["approvalID": .string("确认")]),
        event(5, TaskEvent.stateKind, ["state": .string(TaskState.waitingForApproval.rawValue)]),
        event(6, "approvalResolved", ["approvalID": .string("确认"), "decision": .string("approve")]),
        event(7, "compactionStarted"),
        event(8, "compactionFinished"),
        event(9, "finished"),
        event(10, "compactionStarted"),
        event(11, "steer"),
        event(12, TaskEvent.stateKind, ["state": .string(TaskState.interrupted.rawValue)]),
    ]
    let expected: [(working: Bool, compacting: Bool)] = [
        (true, false), (true, false), (true, false), (true, false), (true, false), (true, false),
        (true, true), (true, false), (false, false), (false, true), (true, true), (false, false),
    ]
    var followed = ChatRunActivity()
    var other = ChatRunActivity(events: [event(1, "prompt")])
    precondition(!followed.isActive(runEnded: false))
    for (index, next) in events.enumerated() {
        followed.apply(next)
        let cold = ChatRunActivity(events: Array(events.prefix(index + 1)))
        let state = expected[index]
        precondition(followed.isWorking == state.working && followed.isCompacting == state.compacting)
        precondition(cold.isWorking == state.working && cold.isCompacting == state.compacting)
        precondition(cold.isActive(runEnded: false) == (state.working || state.compacting))
        precondition(!cold.isActive(runEnded: true), "宿主确认任务终止后，残留的压缩事件不能让会话继续忙碌")
        precondition(other.isActive(runEnded: false), "本会话的审批、压缩和结束不改变另一条会话")
    }
    other.endTask()
    precondition(!other.isActive(runEnded: false))
    print("ok: run activity follows appended events without building message rows")
}

/// What the states compared showed, so the logs are known to reach every
/// part of the transcript the batches could get wrong.
private struct FoldCoverage {
    var states = 0
    var waitingForQuiet = 0
    var standingInForQuiet = 0
    var counting = 0
    var settling = 0
    var compacting = 0
    var compacted = 0
    var queued = 0
    var onTheirWay = 0
    var decided = 0
    var senders = 0
    var attached = 0
    var bannered = 0
    var reconnecting = 0

    /// `transcript`, built at once with `sending`, at a time `wentQuiet`
    /// says is past its quiet deadline or not.
    mutating func note(_ transcript: ChatTranscript, sending: [ComposerDraft], wentQuiet: Bool) {
        let rows = transcript.messages
        states += 1
        waitingForQuiet += transcript.quietDeadline == nil ? 0 : 1
        standingInForQuiet += wentQuiet ? 1 : 0
        counting += rows.contains { $0.receivedTokens != nil } ? 1 : 0
        settling += rows.contains(where: \.receivedSettles) ? 1 : 0
        compacting += transcript.isCompacting ? 1 : 0
        compacted += rows.contains { $0.role == .compaction && !$0.text.isEmpty } ? 1 : 0
        queued += rows.contains { row in row.isQueued && !sending.contains { $0.id == row.id } } ? 1 : 0
        onTheirWay += sending.contains { draft in rows.contains { $0.id == draft.id && $0.text == draft.text } } ? 1 : 0
        decided += rows.contains { row in
            row.trace.contains { $0.role == .approval(.approve) || $0.role == .approval(.deny) }
        } ? 1 : 0
        senders += rows.contains { $0.sender != nil } ? 1 : 0
        attached += rows.contains { !$0.attachments.isEmpty } ? 1 : 0
        // a running summary's line: its newest call, with a file tool's counts
        bannered += rows.contains { $0.role.isThinking && $0.banner?.change != nil } ? 1 : 0
        reconnecting += rows.contains { $0.recovery == .reconnecting } ? 1 : 0
    }

    func expectEverything() {
        let counts = [
            waitingForQuiet, standingInForQuiet, counting, settling, compacting, compacted, queued, onTheirWay, decided, senders,
            attached, bannered, reconnecting,
        ]
        precondition(!counts.contains(0), "the random logs reach every part of a transcript: \(self)")
    }
}

/// The payload readers read what decoding reads, malformed lists included.
private func checkPayloadReaders() {
    let attachment: JSONValue = .object([
        "path": .string("A/1.png"), "name": .string("1.png"), "mimeType": .string("image/png"),
    ])
    let id = JSONValue.string(UUID().uuidString)
    let values: [JSONValue?] = [
        nil, .null, .string("x"), .number(1), .array([]), .object([:]),
        .array([attachment]), .array([attachment, attachment]),
        .array([attachment, .object(["path": .string("p"), "name": .string("n")])]),
        .array([.object(["path": .number(1), "name": .string("n"), "mimeType": .string("m")])]),
        .array([.object(["path": .string("p"), "name": .string("n"), "mimeType": .string("m"), "extra": .null])]),
        .array([attachment, .null]), .array([id]), .array([id, id]), .array([id, .string("not an id")]),
        .array([.number(3)]),
    ]
    for value in values {
        let decodedFiles = value.flatMap { try? $0.decode([AgentAttachment].self) } ?? []
        precondition(ChatTranscript.attachments(in: value) == decodedFiles, "attachments as decoded: \(value as Any)")
        let decodedIDs = Set(value.flatMap { try? $0.decode([UUID].self) } ?? [])
        precondition(ChatTranscript.identifiers(in: value) == decodedIDs, "ids as decoded: \(value as Any)")
    }
}

/// One log read in random batches, each compared with the transcript of
/// the same events built at once.
private func checkFold(seed: UInt64, seen: inout FoldCoverage) {
    var random = FoldRandom(seed: seed)
    let log = FoldLog.make(count: 240, random: &random)
    var files = FoldFiles()
    let title = FoldLog.title
    var folded = ChatTranscript(events: []) { files.file($0) }
    var read = 0
    while read < log.events.count {
        // none at times: the rows shown again, later, with nothing new
        let next = min(log.events.count, read + random.int(in: 0 ... 7))
        let sending = log.sending(random: &random)
        let now = log.now(after: next, random: &random)
        folded.append(log.events[read ..< next], sending: sending, conversationTitle: title, now: now) {
            files.file($0)
        }
        read = next
        let events = Array(log.events[..<read])
        let built = ChatTranscript(events: events, sending: sending, conversationTitle: title, now: now) {
            files.file($0)
        }
        expectSame(folded, built, "seed \(seed), \(read) events")
        seen.note(built, sending: sending, wentQuiet: wentQuiet(built, events: events, now: now))
    }
}

/// Whether `built`, made at `now`, shows the summary that stands in once its
/// turn has gone quiet: without a time, the same events still wait for it.
private func wentQuiet(_ built: ChatTranscript, events: [TaskEvent], now: Date?) -> Bool {
    guard now != nil, built.isWorking, built.quietDeadline == nil else { return false }
    return ChatTranscript(events: events) { _ in nil }.quietDeadline != nil
}

/// One record whose events grow, whose messages on their way change, whose
/// senders are renamed, asked for at times either side of the quiet
/// deadline: the cache's transcript is always the one built at once. Its
/// time only goes forward, as the clock's does: a summary that stood in
/// once a turn went quiet stays until the next event.
private func checkCache(seed: UInt64, seen: inout FoldCoverage) {
    var random = FoldRandom(seed: seed &* 31)
    let log = FoldLog.make(count: 240, random: &random)
    var files = FoldFiles()
    var cache = ChatTranscriptCache()
    var record = ChatRecord(summary: ChatSummary(title: "Fold", lastInteraction: Date()))
    var renamed = false
    var clock = Date.distantPast
    while record.events.count < log.events.count {
        switch random.int(in: 0 ... 9) {
        case 0: renamed.toggle()
        case 1: break
        default:
            let next = min(log.events.count, record.events.count + random.int(in: 1 ... 6))
            record.events += log.events[record.events.count ..< next]
        }
        let drafts = log.sending(random: &random)
        record.sending = drafts.isEmpty ? nil : drafts
        clock = max(clock, log.now(after: record.events.count, random: &random) ?? clock)
        let now = clock
        let title: (String) -> String? = { session in
            renamed ? FoldLog.title(session).map { $0 + " (renamed)" } : FoldLog.title(session)
        }
        let cached = cache.transcript(of: record, now: now, isFollowed: { _ in true }, conversationTitle: title) {
            files.file($0)
        }
        let built = ChatTranscript(events: record.events, sending: drafts, conversationTitle: title, now: now) {
            files.file($0)
        }
        expectSame(cached, built, "cache seed \(seed), \(record.events.count) events")
        seen.note(built, sending: drafts, wentQuiet: wentQuiet(built, events: record.events, now: now))
    }
}

/// The two show the same rows, state, approvals, deadline and token figure,
/// having read as many events; else the first row they differ in is said.
private func expectSame(_ folded: ChatTranscript, _ built: ChatTranscript, _ context: String) {
    if folded.messages == built.messages, folded.isWorking == built.isWorking,
       folded.isCompacting == built.isCompacting, folded.approvalIDs == built.approvalIDs,
       folded.quietDeadline == built.quietDeadline, folded.eventCount == built.eventCount,
       folded.messages.map(\.receivedTokens) == built.messages.map(\.receivedTokens)
    {
        return
    }
    var report = "a transcript read in batches must be the one built at once: \(context)"
    report += "\n  rows \(folded.messages.count) vs \(built.messages.count)"
    if let (fold, whole) = zip(folded.messages, built.messages).first(where: { $0 != $1 }) {
        report += "\n  read in batches: \(fold)\n  built at once:   \(whole)"
    }
    report += "\n  working \(folded.isWorking)/\(built.isWorking)"
    report += ", compacting \(folded.isCompacting)/\(built.isCompacting)"
    report += "\n  deadline \(String(describing: folded.quietDeadline))/\(String(describing: built.quietDeadline))"
    preconditionFailure(report)
}

/// Attachments as the runtime gives them: one value per path, so a row
/// built twice compares equal, and none for a file that cannot be read.
private struct FoldFiles {
    private var files: [String: ComposerAttachment] = [:]

    mutating func file(_ item: AgentAttachment) -> ComposerAttachment? {
        guard !item.path.contains("missing") else { return nil }
        if let file = files[item.path] {
            return file
        }
        let image = item.mimeType.hasPrefix("image/")
        let file = ComposerAttachment(name: item.name, data: Data(item.path.utf8), isImage: image)
        files[item.path] = file
        return file
    }
}

/// A seeded generator, so a failing seed can be run again.
private struct FoldRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }

    mutating func int(in range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &self)
    }

    mutating func chance(_ odds: Int) -> Bool {
        int(in: 1 ... odds) == 1
    }

    /// An id from the seed too, so the log is the same each run.
    mutating func id() -> UUID {
        let high = next()
        let low = next()
        return withUnsafeBytes(of: (high, low)) { UUID(uuid: $0.load(as: uuid_t.self)) }
    }
}

/// A random but plausible session log: every kind the transcript reads, and
/// ids reused the way a session reuses them — a queued message taken by a
/// prompt, a call answered by its result, an approval by its decision — with
/// malformed payloads, a numbering that starts again as a reopened task's
/// does, and times that stand still or jump.
private struct FoldLog {
    var events: [TaskEvent] = []
    /// Ids the log's prompts and queued messages carry, which a message on
    /// its way may share.
    var messageIDs: [UUID] = []

    static func title(_ session: String) -> String? {
        session == "session-0" ? nil : "Chat \(session)"
    }

    static func make(count: Int, random: inout FoldRandom) -> FoldLog {
        var log = FoldLog()
        var seq: UInt64 = 0
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        var openCalls: [String] = []
        var openApprovals: [String] = []
        var queued: [UUID] = []
        var calls = 0
        func add(_ kind: String, _ payload: [String: JSONValue]) {
            seq += 1
            if random.chance(40) {
                // a reopened task numbers its events from the start again
                seq = 1
            }
            switch random.int(in: 0 ... 9) {
            case 0: break
            case 1: time += Double(random.int(in: 2 ... 30))
            default: time += Double(random.int(in: 1 ... 900)) / 1000
            }
            log.events.append(TaskEvent(seq: EventSeq(seq), kind: kind, time: time, payload: .object(payload)))
        }
        func files() -> JSONValue? {
            switch random.int(in: 0 ... 5) {
            case 0:
                .array([.object([
                    "path": .string("Attachments/\(log.events.count).png"), "name": .string("a.png"),
                    "mimeType": .string("image/png"),
                ])])
            case 1:
                .array([.object([
                    "path": .string("Attachments/missing-\(log.events.count).txt"), "name": .string("a.txt"),
                    "mimeType": .string("text/plain"),
                ])])
            case 2: .array([.object(["path": .string("broken")])])
            default: nil
            }
        }
        // Today's names, and now and then one an earlier release recorded.
        let tools = [
            "file_write", "file_read", "shell_run", "file_edit", "apelin_project_build", "apelin_notification_send",
            "apelin_project_create", "patch_file", "build",
        ]
        while log.events.count < count {
            switch random.int(in: 0 ... 29) {
            case 0, 1:
                let id = random.id()
                log.messageIDs.append(id)
                var payload: [String: JSONValue] = [
                    "text": .string("prompt \(log.events.count)"), "id": .string(id.uuidString),
                ]
                payload["attachments"] = files()
                if random.chance(4) {
                    payload["from"] = .string("session-\(random.int(in: 0 ... 2))")
                }
                add("prompt", payload)
            case 2:
                if let id = queued.popLast(), random.chance(2) {
                    add("prompt", ["text": .string("taken"), "id": .string(id.uuidString)])
                } else {
                    add("steer", ["text": .string("steer \(log.events.count)")])
                }
            case 3:
                let id = random.id()
                queued.append(id)
                log.messageIDs.append(id)
                var payload: [String: JSONValue] = ["text": .string("queued"), "id": .string(id.uuidString)]
                payload["attachments"] = files()
                add("queued", payload)
            case 4:
                let ids: [JSONValue] = queued.suffix(random.int(in: 0 ... 2)).map { .string($0.uuidString) }
                add("queueDropped", ["ids": .array(random.chance(5) ? ids + [.string("bad")] : ids)])
            case 5, 6: add("messageStarted", [:])
            case 7, 8, 9: add("thinking", ["text": .string(random.chance(3) ? " \n" : "thought \(log.events.count) ")])
            case 10: add("toolCallPreparing", ["id": .string("call-\(calls + 1)")])
            case 11, 12:
                calls += 1
                let id = "call-\(calls)"
                openCalls.append(id)
                let tool = tools[random.int(in: 0 ... tools.count - 1)]
                let arguments = random.chance(6)
                    ? "{not json"
                    : "{\"path\":\"Sources/F\(calls).swift\",\"name\":\"Proj\",\"reason\":\"because\"}"
                var payload: [String: JSONValue] = ["tool": .string(tool), "arguments": .string(arguments)]
                if !random.chance(10) {
                    payload["id"] = .string(id)
                }
                add("toolCall", payload)
            case 13, 14:
                let id = random.chance(6) ? "call-unknown" : openCalls.popLast() ?? "call-none"
                var payload: [String: JSONValue] = [
                    "id": .string(id), "output": .string("Wrote F (3 lines, +2 -1)\nmore"),
                ]
                payload["attachments"] = files()
                if random.chance(5) {
                    payload["isError"] = .bool(true)
                }
                add("toolResult", payload)
            case 15:
                // now and then an id asked about twice, as a replayed request
                let id = random.chance(8) ? openApprovals.last ?? "approval" : "approval-\(log.events.count)"
                openApprovals.append(id)
                var payload: [String: JSONValue] = [
                    "approvalID": .string(id), "tool": .string("shell_run"),
                    "arguments": .string("{\"command\":\"ls\"}"), "reason": .string("why"),
                ]
                if random.chance(3) {
                    payload["detail"] = .object(["descriptionChanged": .object(["diff": .string("- a\n+ b")])])
                }
                add("approvalRequested", payload)
            case 16:
                let id = random.chance(6) ? "approval-unknown" : openApprovals.popLast() ?? "approval-none"
                let decision = random.chance(2) ? "approve" : "deny"
                add("approvalResolved", ["approvalID": .string(id), "decision": .string(decision)])
            case 17, 18, 19: add("text", ["text": .string(random.chance(4) ? "" : "reply \(log.events.count) ")])
            case 20: add("message", ["text": .string(random.chance(5) ? "" : "whole reply \(log.events.count)")])
            case 21: add("error", ["message": .string("failed \(log.events.count)")])
            case 22: add("received", ["tokens": .number(Double(random.int(in: 0 ... 5000)))])
            case 23: add("finished", ["reason": .string(random.chance(3) ? "failed" : "completed")])
            case 24:
                if random.chance(2) {
                    add("compactionStarted", [:])
                } else {
                    // compacted, with a summary or without (an older session's), or not compacted
                    let outcomes = ["compacted", "compacted", "tooShort", "failed"]
                    var payload: [String: JSONValue] = ["outcome": .string(outcomes[random.int(in: 0 ... 3)])]
                    if random.chance(2) {
                        payload["summary"] = .string("summary \(log.events.count)")
                    }
                    add("compactionFinished", random.chance(6) ? [:] : payload)
                }
            case 25:
                let states = ["running", "succeeded", "failed", "cancelled", "interrupted", "waitingForApproval"]
                add(TaskEvent.stateKind, ["state": .string(states[random.int(in: 0 ... states.count - 1)])])
            // a message given up, kwwk's or the network's request made again
            case 26: add("messageDiscarded", [:])
            case 27: add("reconnecting", [:])
            default:
                add(random.chance(2) ? "title" : "conversationOpened", ["text": .string("t")])
            }
        }
        return log
    }

    /// Messages on their way: none, a new one, or one whose id the log's
    /// own messages carry, so its row may already be there.
    func sending(random: inout FoldRandom) -> [ComposerDraft] {
        switch random.int(in: 0 ... 5) {
        case 0: [ComposerDraft(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!, text: "on its way")]
        case 1 where !messageIDs.isEmpty:
            [ComposerDraft(id: messageIDs[random.int(in: 0 ... messageIDs.count - 1)], text: "echoed")]
        default: []
        }
    }

    /// No time at all now and then; else a time either side of the quiet
    /// deadline after the first `count` events, on it exactly too.
    func now(after count: Int, random: inout FoldRandom) -> Date? {
        guard count > 0, !random.chance(6) else { return nil }
        let deadline = events[count - 1].time.addingTimeInterval(ChatTranscript.quietInterval)
        let offsets: [TimeInterval] = [-1, -0.001, 0, 0.001, 1, 30]
        return deadline.addingTimeInterval(offsets[random.int(in: 0 ... offsets.count - 1)])
    }
}
