import ApelinCore
import ApelinProtocol
import Foundation

extension ChatHistory {
    enum Star: Int, CaseIterable, Sendable {
        case plain, completed, built, failed, stopped, live
    }

    struct Prompt: Equatable, Sendable {
        let id: UUID
        var text: String
        let sentAt: Date?
        var star: Star = .plain
    }

    /// 事件按文件位置编号。自动报告也在滑轨中，但跟随所属轮次翻页。
    struct Index: Sendable {
        private(set) var count = 0
        private(set) var entries: [Prompt] = []
        private(set) var positions: [UUID: Int] = [:]
        private var promptOffsets: [Int] = []
        private var starts: [Int] = []
        /// 只记绝对偏移，不复制事件或正文。
        private var changesByMessage: [UUID: [Int]] = [:]
        private var queues: [Int] = []
        var turnCount: Int { starts.count }
        private(set) var revision = -1
        private var activePrompt: Int?
        private var recovering = false

        /// 仅在事件到达时归类。构建状态只认工具的结构化返回，绝不从聊天文字推断。
        private mutating func recordStar(_ event: TaskEvent) {
            guard let index = activePrompt, entries.indices.contains(index) else { return }
            switch event.kind {
            case "toolResult":
                guard event.payload?["tool"]?.stringValue == AgentToolName.projectBuild.rawValue else { return }
                if event.payload?["isError"]?.boolValue == true {
                    entries[index].star = .failed
                } else if let output = event.payload?["output"]?.stringValue,
                          let data = output.data(using: .utf8),
                          let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let succeeded = result["succeeded"] as? Bool {
                    entries[index].star = succeeded ? .built : .failed
                }
            case "recoveryContinues": recovering = true
            case "turnStopAccepted":
                entries[index].star = .stopped
                activePrompt = nil
            case "finished":
                let reason = event.payload?["reason"]?.stringValue
                if recovering, reason != "aborted" { recovering = false; return }
                switch reason {
                case "failed": entries[index].star = .failed
                case "aborted": entries[index].star = .stopped
                case "completed":
                    if entries[index].star == .plain { entries[index].star = .completed }
                default: break
                }
                activePrompt = nil
            default: break
            }
        }

        mutating func extend(_ events: [TaskEvent]) {
            if events.count < count { self = Index() }
            for offset in count ..< events.count {
                let event = events[offset]
                switch event.kind {
                case "prompt":
                    let id = ChatTranscript.userMessageID(of: event) ?? ChatTranscript.rowID(forEventAt: offset)
                    guard positions[id] == nil else { continue }
                    if !ChatHistory.isAutomaticReport(event) || starts.isEmpty { starts.append(offset) }
                    if starts.last == offset || activePrompt == nil {
                        activePrompt = entries.count
                        recovering = false
                    }
                    positions[id] = entries.count
                    promptOffsets.append(offset)
                    let sentAt = (event.payload?["at"]?.doubleValue).map { Date(timeIntervalSince1970: $0) } ?? event.time
                    entries.append(Prompt(id: id, text: event.payload?["text"]?.stringValue ?? "", sentAt: sentAt))
                case "toolResult", "recoveryContinues", "turnStopAccepted", "finished":
                    recordStar(event)
                case "pendingQueue":
                    queues.append(offset)
                case "messageEdited", "replyEdited", "replyDeleted", "checkpoint", "historyRewound":
                    guard let id = event.payload?["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else { continue }
                    changesByMessage[id, default: []].append(offset)
                    revision = offset
                    guard let position = positions[id] else { continue }
                    if event.kind == "messageEdited" {
                        entries[position].text = event.payload?["text"]?.stringValue ?? ""
                    } else if event.kind == "historyRewound" {
                        let removed = promptOffsets[position]
                        if let activePrompt, activePrompt >= position {
                            self.activePrompt = nil
                            recovering = false
                        }
                        while let last = starts.last, last >= removed { starts.removeLast() }
                        for prompt in entries[position...] { positions[prompt.id] = nil }
                        entries.removeSubrange(position...)
                        promptOffsets.removeSubrange(position...)
                    }
                default: break
                }
            }
            count = events.count
        }

        func latest(keeping turns: Int = ChatHistory.turns) -> Range<Int> {
            max(0, turnCount - turns) ..< turnCount
        }

        /// 远跳只折叠目标附近一页。二分查找包含自动报告的实际交付轮次。
        func window(around id: UUID) -> Range<Int>? {
            guard let position = positions[id] else { return nil }
            let offset = promptOffsets[position]
            var low = 0, high = turnCount
            while low < high {
                let middle = (low + high) / 2
                if starts[middle] <= offset { low = middle + 1 } else { high = middle }
            }
            let turn = max(0, low - 1)
            let tail = latest()
            if tail.contains(turn) { return tail }
            let start = max(0, turn - ChatHistory.turns / 2)
            return start ..< min(start + ChatHistory.turns, turnCount)
        }

        /// 保留相邻的一页作滚动锚点，反方向超过两页的部分移出显示窗口。
        func moved(_ window: Range<Int>, earlier: Bool) -> Range<Int>? {
            guard window.upperBound <= turnCount else { return nil }
            let limit = ChatHistory.turns + ChatHistory.step
            if earlier {
                guard window.lowerBound > 0 else { return nil }
                let start = max(0, window.lowerBound - ChatHistory.step)
                return start ..< min(window.upperBound, start + limit)
            }
            guard window.upperBound < turnCount else { return nil }
            let end = min(turnCount, window.upperBound + ChatHistory.step)
            return max(window.lowerBound, end - limit) ..< end
        }

        func offsets(for window: Range<Int>) -> Range<Int> {
            let lower = window.lowerBound == 0 ? 0 : starts[window.lowerBound]
            let upper = window.upperBound == turnCount ? count : starts[window.upperBound]
            return lower ..< upper
        }

        // 重用最新队列快照的位置。快照按写入位置递增，翻到早期消息也不反扫之后的所有快照。
        func pendingOffset(before first: Int) -> Int? {
            guard first > 0 else { return nil }
            var low = 0, high = queues.count
            while low < high {
                let middle = (low + high) / 2
                if queues[middle] < first { low = middle + 1 } else { high = middle }
            }
            return low == 0 ? nil : queues[low - 1]
        }

        /// 只查当前窗口中消息的页外修改。事件 seq 可以从头编号，按文件位置排序。
        func laterChanges(in range: Range<Int>, events: [TaskEvent]) -> [Int] {
            guard revision >= range.upperBound else { return [] }
            var seen: Set<UUID> = []
            var offsets: [Int] = []
            for offset in range {
                let event = events[offset]
                guard event.kind == "prompt" || event.kind == "steer" else { continue }
                let id = ChatTranscript.userMessageID(of: event) ?? ChatTranscript.rowID(forEventAt: offset)
                guard seen.insert(id).inserted, let changes = changesByMessage[id] else { continue }
                offsets.append(contentsOf: changes.reversed().prefix { $0 >= range.upperBound })
            }
            return offsets.sorted()
        }

        func page(_ window: Range<Int>, in events: [TaskEvent],
                  conversationTitle: (String) -> String?,
                  attachment: (AgentAttachment) -> ComposerAttachment?) -> [ChatMessage] {
            let range = offsets(for: window)
            var slice = Array(events[range])
            for offset in laterChanges(in: range, events: events) { slice.append(events[offset]) }
            // 末轮没有 finished 时，全量折叠会在下一个 prompt 处结束该轮。
            // 页外编辑可能晚了好几天，不能让它改变本轮的耗时。
            let end: Date?
            if range.upperBound < events.count {
                let next = events[range.upperBound]
                end = (next.payload?["at"]?.doubleValue).map { Date(timeIntervalSince1970: $0) } ?? next.time
            } else {
                end = nil
            }
            let transcript = ChatTranscript(events: slice, firstEvent: range.lowerBound, runEnded: true,
                                            conversationTitle: conversationTitle, now: end, attachment: attachment)
            return transcript.messages.filter { !$0.isQueued }
        }
    }
}

/// The transcripts the runtime keeps, one per conversation, each brought up
/// to date only when what it shows changed. One is asked for after every
/// change to any conversation: each streamed batch, of this one or of
/// another streaming beside it. A batch is read onto the transcript the
/// ones before it made (`ChatTranscript.append`); only a sender's new title
/// has it built again from every event.
///
/// Kept for the conversations being followed and for the last other one
/// built, the page's, so browsing does not keep every history twice.
struct ChatTranscriptCache {
    private var entries: [UUID: Entry] = [:]
    private var unfollowed: UUID?
    /// 在磁盘读取任务里预折叠一份尾页。直到真正请求它才接管，预读不能挤掉屏幕上的会话。
    private var prepared: (id: UUID, entry: Entry)?

    mutating func stage(_ cache: ChatTranscriptCache, for id: UUID) {
        guard entries[id] == nil, let entry = cache.entries[id] else { return }
        prepared = (id, entry)
    }

    /// `record`'s transcript: the one kept, while it still shows `record` at
    /// `now`, or brought up to date with the events since. `isFollowed` says
    /// which conversations a reader follows; `now`, `conversationTitle` and
    /// `attachment` are the transcript's.
    mutating func transcript(
        of record: ChatRecord,
        from firstEvent: Int = 0,
        history: ChatHistory.Index? = nil,
        now: Date,
        isFollowed: (UUID) -> Bool,
        conversationTitle: (String) -> String?,
        attachment: (AgentAttachment) -> ComposerAttachment?,
    ) -> ChatTranscript {
        let id = record.summary.id
        let sending = (record.sending ?? []).map(Entry.Sent.init)
        let runEnded = record.run == .ended
        var entry = entries.removeValue(forKey: id)
        let takingPrepared = prepared?.id == id
        if takingPrepared {
            if let warm = prepared?.entry, warm.runEnded == runEnded, entry == nil {
                entry = warm
            }
            prepared = nil
        }
        let titlesHold = entry?.senderTitles.allSatisfy { conversationTitle($0.key) == $0.value } ?? false
        let built: Entry
        if titlesHold, let kept = entry,
           kept.firstEvent == firstEvent,
           kept.shows(record, sending: sending, runEnded: runEnded, now: now)
        {
            if !takingPrepared {
                entries[id] = kept
                return kept.transcript
            }
            built = kept
        } else if titlesHold, var kept = entry,
           kept.firstEvent == firstEvent,
           kept.transcript.endEvent <= record.events.count
        {
            // Out of the table and held only here, so its rows change in
            // place rather than being copied first.
            entry = nil
            kept.catchUp(
                with: record,
                sending: sending,
                runEnded: runEnded,
                now: now,
                conversationTitle: conversationTitle,
                attachment: attachment,
            )
            built = kept
        } else {
            built = Entry(
                record,
                from: firstEvent,
                history: history,
                sending: sending,
                runEnded: runEnded,
                now: now,
                shown: entry?.transcript.messages,
                conversationTitle: conversationTitle,
                attachment: attachment,
            )
        }
        if !isFollowed(id) {
            unfollowed = id
        }
        entries = entries.filter { isFollowed($0.key) || $0.key == unfollowed }
        entries[id] = built
        return built.transcript
    }

    mutating func remove(_ id: UUID) {
        entries.removeValue(forKey: id)
        if prepared?.id == id { prepared = nil }
    }

    /// `rows`, each one equal to its row in `shown` taken from there. The
    /// page compares the rows it shows with new ones and the list diffs them
    /// again; a row that is the very value shown before compares by its
    /// storage, where one built anew is read again text by text.
    static func reusing(_ shown: [ChatMessage], in rows: [ChatMessage]) -> [ChatMessage] {
        let earlier = Dictionary(shown.map { ($0.id, $0) }) { first, _ in first }
        return rows.map { row in
            guard let earlier = earlier[row.id], earlier == row else { return row }
            return earlier
        }
    }

    /// A transcript and what it was built from.
    private struct Entry {
        /// A message being sent, as its row shows it.
        struct Sent: Equatable {
            let id: UUID
            let text: String
            let attachments: [UUID]

            init(_ draft: ComposerDraft) {
                id = draft.id
                text = draft.text
                attachments = draft.attachments.map(\.id)
            }
        }

        /// It has read the record's first `transcript.eventCount` events;
        /// they are only ever appended to (`ChatRecord.take`).
        var transcript: ChatTranscript
        /// The record's index its first event sits at.
        var firstEvent: Int
        /// The time it judged the turn's quiet by.
        var builtAt: Date
        var sending: [Sent]
        /// Whether the record said the run was over when this was built.
        var runEnded = false
        /// The titles it names other conversations' messages by, by session
        /// ID, as it read them; a rename there shows here.
        var senderTitles: [String: String?] = [:]

        /// `record`'s transcript built from every event, each row that did
        /// not change taken from `shown`.
        init(
            _ record: ChatRecord,
            from firstEvent: Int,
            history: ChatHistory.Index?,
            sending: [Sent],
            runEnded: Bool,
            now: Date,
            shown: [ChatMessage]?,
            conversationTitle: (String) -> String?,
            attachment: (AgentAttachment) -> ComposerAttachment?,
        ) {
            var senderTitles: [String: String?] = [:]
            let pending: TaskEvent?
            if let history {
                pending = history.pendingOffset(before: firstEvent).map { record.events[$0] }
            } else {
                pending = record.events[..<firstEvent].last { $0.kind == "pendingQueue" }
            }
            transcript = ChatTranscript(
                events: firstEvent == 0 ? record.events : Array(record.events[firstEvent...]),
                firstEvent: firstEvent,
                pendingSnapshot: pending,
                sending: record.sending ?? [],
                runEnded: runEnded,
                conversationTitle: { sessionID in
                    let title = conversationTitle(sessionID)
                    senderTitles.updateValue(title, forKey: sessionID)
                    return title
                },
                now: now,
                attachment: attachment,
            )
            self.firstEvent = firstEvent
            if let shown {
                transcript.messages = ChatTranscriptCache.reusing(shown, in: transcript.messages)
            }
            builtAt = now
            self.sending = sending
            self.runEnded = runEnded
            self.senderTitles = senderTitles
        }

        /// Whether it still shows `record`, whose messages on their way are
        /// `sending`, as a transcript built at `now` would, once its sender
        /// titles are known to hold: the same events and messages, the same
        /// word on whether the run is over, and no quiet deadline passed
        /// since it was built, which a running summary would now stand in
        /// for.
        func shows(_ record: ChatRecord, sending: [Sent], runEnded: Bool, now: Date) -> Bool {
            let wentQuiet = transcript.quietDeadline.map { builtAt < $0 && $0 <= now } ?? false
            return transcript.endEvent == record.events.count && self.sending == sending
                && self.runEnded == runEnded && !wentQuiet
        }

        /// Reads the events `record` gained since onto the transcript and
        /// shows it again with `sending` at `now`.
        mutating func catchUp(
            with record: ChatRecord,
            sending: [Sent],
            runEnded: Bool,
            now: Date,
            conversationTitle: (String) -> String?,
            attachment: (AgentAttachment) -> ComposerAttachment?,
        ) {
            let shown = transcript.messages
            var looked: [String: String?] = [:]
            transcript.append(
                record.events[transcript.endEvent...],
                sending: record.sending ?? [],
                runEnded: runEnded,
                conversationTitle: { sessionID in
                    let title = conversationTitle(sessionID)
                    looked.updateValue(title, forKey: sessionID)
                    return title
                },
                now: now,
                attachment: attachment,
            )
            transcript.messages = ChatTranscriptCache.reusing(shown, in: transcript.messages)
            senderTitles.merge(looked) { _, latest in latest }
            builtAt = now
            self.sending = sending
            self.runEnded = runEnded
        }
    }
}
