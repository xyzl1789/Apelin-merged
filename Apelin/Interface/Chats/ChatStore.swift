import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

struct ChatRecord: Codable, Sendable {
    var summary: ChatSummary
    var draft = ComposerDraft()
    var sessionID: String?
    var task: TaskHandle?
    /// What the app knows about the run its last turn belongs to. The events
    /// alone cannot say whether more is coming: a task that ended — or a
    /// session the host no longer has — leaves a turn that looks as if it
    /// were still going, with nothing left to stop, unless this says so.
    var run: ChatRunState?
    /// Only ever appended to (`take`): the runtime's transcript of them reads
    /// on from the ones it has read (`ChatTranscriptCache`).
    var events: [TaskEvent] = []
    /// Messages sent and not yet echoed by the host, oldest first: shown at
    /// once, and kept on disk until their `prompt` or `queued` event comes
    /// back, so a kill mid-send loses none. Absent from older files.
    var sending: [ComposerDraft]?
    /// Set while the task of a reopened session replays the history
    /// `events` already hold (`reopen(as:)`). Absent from older files.
    var replay: SessionReplay?
    /// 只有会话头成功写入后才确认分享已投递。
    var receivedShares: Set<UUID>?
    /// 发出后，服务端副本与原分享附件的对应关系。
    var sharedFiles: [SharedHistoryFile]?
    /// 自动压缩的最近一次占用快照；重进页面或更新应用后仍只尝试一次。
    var automaticCompactionAttempt: ChatCompactionAttempt?
}

/// 自动压缩请求所针对的占用快照，不依赖聊天页面的渲染类型。
struct ChatCompactionAttempt: Codable, Sendable, Equatable {
    var tokens: Int
    var window: Int
}

struct SharedHistoryFile: Codable, Sendable, Identifiable {
    let id: UUID
    let path: String
    let name: String
    let draftFile: UUID
    let identity: ShareTransfer.FileIdentity?

    init(path: String, name: String, draftFile: UUID, summary: ChatSummary, folder: DataFolder?) {
        id = UUID()
        self.path = path
        self.name = name
        self.draftFile = draftFile
        if let folder, let url = Self.localURL(path, in: summary, folder: folder) {
            identity = ShareTransfer.identity(of: url)
        } else {
            identity = nil
        }
    }

    func localURL(in summary: ChatSummary, folder: DataFolder) -> URL? {
        guard let url = Self.localURL(path, in: summary, folder: folder), let identity,
              ShareTransfer.identity(of: url) == identity else { return nil }
        return url
    }

    private static func localURL(_ path: String, in summary: ChatSummary, folder: DataFolder) -> URL? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "Attachments", let key = UUID(uuidString: String(parts[1])),
              path == "Attachments/" + key.uuidString.lowercased(),
              let dataRoot = CanonicalPath.resolve(folder.root.path) else { return nil }
        let group: URL
        let name: String
        if let project = summary.projectName {
            guard folder.project(named: project) != nil else { return nil }
            group = folder.projects
            name = project
        } else {
            group = folder.root.appendingPathComponent("Temporary")
            name = summary.id.uuidString
        }
        let root = group.appendingPathComponent(name)
        let parent = root.appendingPathComponent("Attachments")
        let url = root.appendingPathComponent(path)
        let base = dataRoot + "/" + group.lastPathComponent + "/" + name
        guard ShareTransfer.isDirectory(group), ShareTransfer.isDirectory(root), ShareTransfer.isDirectory(parent),
              CanonicalPath.resolve(root.path) == base,
              CanonicalPath.resolve(url.path) == base + "/" + path else { return nil }
        return url
    }
}

extension ChatRecord {
    /// 批准可以发生在 prompt 之前；显示入口只依赖当前任务的真实等待区间。
    /// 模型回合、发送乐观状态和插件执行许可均不由此改变。
    func pendingApprovalID(isFollowed: Bool, excluding expired: Set<String> = []) -> String? {
        guard isFollowed, sessionID != nil, task != nil, replay == nil,
              run != .ended, run != .stopping else { return nil }
        var waiting = false
        var closed = expired
        var candidates: [String] = []
        // 延迟到达的重复请求不能盖过较早的结束回执；只扫描本次等待区间。
        scan: for event in events.reversed() {
            let payload = event.payload
            if ChatFork.isHistorical(event) { continue }
            switch event.kind {
            case TaskEvent.stateKind:
                guard let raw = payload?["state"]?.stringValue,
                      let state = TaskState(rawValue: raw) else { continue }
                guard state == .waitingForApproval else { break scan }
                waiting = true
            case "finished", "prompt", "steer", "messageStarted", "turnStopAccepted", "historyRewound":
                break scan
            case "approvalResolved", "approvalExpired":
                if let id = payload?["approvalID"]?.stringValue { closed.insert(id) }
            case "approvalRequested":
                if waiting, let id = payload?["approvalID"]?.stringValue, !id.isEmpty { candidates.append(id) }
            default: break
            }
        }
        return candidates.first { !closed.contains($0) }
    }
}

/// What the app knows about the run a conversation's last turn belongs to.
/// Missing from older records, which read it from their events.
enum ChatRunState: String, Codable, Sendable {
    /// The host serves a run for this conversation.
    case running
    /// Stop was taken; the host has not said the run is over yet.
    case stopping
    /// Nothing more is coming for that turn.
    case ended
}

/// 只缓存由历史正文派生的展示信息；标题、草稿、活动时间、历史条数只信会话头。
struct ChatIndexEntry: Codable, Sendable, Equatable {
    static let currentVersion = 2
    static let maximumPreviewCharacters = 600

    let id: UUID
    let eventsMtime: TimeInterval
    let eventsSize: Int64
    let previewText: String
    let widgetFailed: Bool
    let widgetWaitingTool: String?

    init(id: UUID, stamp: (mtime: TimeInterval, size: Int64), events: [TaskEvent]) {
        self.id = id
        eventsMtime = stamp.mtime
        eventsSize = stamp.size
        previewText = Self.previewText(of: events)
        let widget = Self.widgetSummary(of: events)
        widgetFailed = widget.failed
        widgetWaitingTool = widget.waitingTool
    }

    static func previewText(of record: ChatRecord) -> String {
        previewText(of: record.events)
    }

    static func previewText(of events: [TaskEvent]) -> String {
        var chunks: [String] = []
        var remaining = maximumPreviewCharacters
        for event in events.reversed() where remaining > 0 {
            let text: String? = switch event.kind {
            case "prompt", "steer", "message": event.payload?["text"]?.stringValue
            default: nil
            }
            guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
            let slice = raw.count > remaining ? String(raw.prefix(remaining)) : raw
            chunks.append(slice)
            remaining -= slice.count + 1
        }
        return chunks.reversed().joined(separator: " ")
    }

    static func widgetSummary(of events: [TaskEvent]) -> (failed: Bool, waitingTool: String?) {
        var waiting: [(id: String, tool: String)] = []
        var turnOpen = false
        var failed = false
        var stopped = false
        for event in events {
            let payload = event.payload
            switch event.kind {
            case "turnStopAccepted":
                turnOpen = false
                failed = false
                stopped = true
                waiting.removeAll()
            case "prompt", "steer":
                turnOpen = true
                failed = false
                stopped = false
            case "messageStarted":
                guard !stopped else { continue }
                turnOpen = true
                failed = false
            case "approvalRequested":
                if !ChatFork.isHistorical(event), let id = payload?["approvalID"]?.stringValue {
                    let tool = payload?["tool"]?.stringValue ?? ""
                    waiting.append((id, AgentToolName.canonical(tool)?.rawValue ?? tool))
                }
            case "approvalResolved", "approvalExpired":
                let id = payload?["approvalID"]?.stringValue
                waiting.removeAll { $0.id == id }
            case "finished", TaskEvent.stateKind:
                if event.kind == "finished" {
                    failed = payload?["reason"]?.stringValue == "failed"
                } else {
                    guard let state = payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)), state.isTerminal else { continue }
                    failed = failed || (turnOpen && (state == .failed || state == .interrupted))
                }
                turnOpen = false
                waiting.removeAll()
            default:
                break
            }
        }
        return (failed, waiting.last?.tool)
    }
}

/// The replay a reopened session's task starts with: every event of the
/// session again, renumbered and newly timed, before anything new. It ends
/// at the first user message or compaction the conversation has not seen:
/// Compact… reopens a stopped session too, with no message after it. It
/// also ends where the task does, when the task stops before getting that
/// far: its worker died, the host stopped, or a second open of the session
/// failed.
///
/// One thing in it is new: the resolution of each approval an earlier task
/// left waiting, which the reopened worker writes (deny, "the session
/// restarted") before anything new. That task has ended, so the approval
/// can never be answered; read past, its card stood in for the composer on
/// every later turn, and neither Approve nor Deny could take it away
/// (issue #38). `take` keeps it and goes on reading past the rest.
struct SessionReplay: Codable, Sendable {
    private static let userMessageKinds: Set<String> = ["prompt", "steer"]
    private static let compactionKind = "compactionStarted"
    /// The reader's changes to the history (`agentRewind` and the rest),
    /// which a stopped session reopened for them records with no message
    /// after it, as Compact… does.
    private static let historyKinds: Set<String> = ["historyRewound", "messageEdited", "replyEdited", "replyDeleted"]

    /// How far the task has been read.
    var cursor = EventSeq.start
    /// The user messages still to come again: those with an id, and how many
    /// without one (a steer, or a message another conversation sent).
    private var messageIDs: Set<UUID> = []
    private var unnamedMessages = 0
    /// The compactions still to come again. Absent from older files, which
    /// have none.
    private var compactions: Int?
    /// The history's changes still to come again, by kind. Absent from
    /// older files, which have none.
    private var historyChanges: [String: Int]?
    /// The approvals the history asked and never saw resolved. Absent from
    /// older files, which take none.
    private var waitingApprovals: Set<String>?
    /// 旧版事件没有历史标记；只吞掉之前确实见过的请求。
    private var replayedApprovalIDs: Set<String>?
    /// Queue snapshots already shown by the app. A recovery or a queue-only
    /// edit can be the first new event after reopening, with no prompt.
    private var pendingSnapshots: Int?
    /// 已显示的轮次/压缩结束回执仍属回放；恢复新补的结束回执必须保留。
    private var activityEnds: [String: Int]?

    var needsActivityRecovery: Bool { activityEnds == nil }

    /// The replay of a session whose history is `events`.
    init(of events: [TaskEvent]) {
        var waiting: Set<String> = []
        var known = Set<String>()
        for event in events {
            if Self.userMessageKinds.contains(event.kind) {
                if let id = ChatTranscript.userMessageID(of: event) {
                    messageIDs.insert(id)
                } else {
                    unnamedMessages += 1
                }
            } else if let approval = Self.approvalID(event, kind: "approvalRequested") {
                known.insert(approval)
                waiting.insert(approval)
            } else if let approval = Self.approvalID(event, kind: "approvalResolved") ?? Self.approvalID(event, kind: "approvalExpired") {
                waiting.remove(approval)
            }
        }
        compactions = events.count { $0.kind == Self.compactionKind }
        var changes: [String: Int] = [:]
        for event in events where Self.historyKinds.contains(event.kind) {
            changes[event.kind, default: 0] += 1
        }
        historyChanges = changes
        replayedApprovalIDs = known
        waitingApprovals = waiting
        pendingSnapshots = events.count { $0.kind == "pendingQueue" }
        var ends: [String: Int] = [:]
        for event in events where event.kind == "finished" || event.kind == "compactionFinished" {
            ends[event.kind, default: 0] += 1
        }
        activityEnds = ends
    }

    /// 恢复进程补写的结束不是新的用户输入，但必须更新旧的忙碌/压缩状态。
    mutating func resolvesActivityEnd(_ event: TaskEvent) -> Bool {
        guard event.kind == "finished" || event.kind == "compactionFinished",
              let remaining = activityEnds else { return false }
        let count = remaining[event.kind, default: 0]
        if count > 0 {
            activityEnds?[event.kind] = count - 1
            return false
        }
        return true
    }

    /// Whether `event` resolves an approval the history left waiting, which
    /// the conversation has not seen: once for each.
    mutating func resolvesWaitingApproval(_ event: TaskEvent) -> Bool {
        guard let approval = Self.approvalID(event, kind: "approvalResolved") else { return false }
        return waitingApprovals?.remove(approval) != nil
    }

    private static func approvalID(_ event: TaskEvent, kind: String) -> String? {
        event.kind == kind ? event.payload?["approvalID"]?.stringValue : nil
    }

    /// Whether `event` is still part of the replay, counting off the user
    /// message it repeats. The `state` a task ends with never is: the
    /// worker replays only the states an approval sets, so one that ends
    /// the task is this task's own end, and the turn ends on it as in a
    /// first task.
    mutating func replays(_ event: TaskEvent) -> Bool {
        if ChatTranscript.endsTask(event) {
            return false
        }
        // 重开后的 BeforePrompt 可以先于 prompt 到达，历史事件则明确带有标记。
        if let id = Self.approvalID(event, kind: "approvalRequested") {
            return ChatFork.isHistorical(event) || replayedApprovalIDs?.contains(id) == true
        }
        if event.kind == "approvalExpired" { return false }
        if event.kind == "pendingQueue" {
            guard let remaining = pendingSnapshots, remaining > 0 else { return false }
            pendingSnapshots = remaining - 1
            return true
        }
        if event.kind == Self.compactionKind {
            guard let remaining = compactions, remaining > 0 else { return false }
            compactions = remaining - 1
            return true
        }
        if Self.historyKinds.contains(event.kind) {
            guard let remaining = historyChanges?[event.kind], remaining > 0 else { return false }
            historyChanges?[event.kind] = remaining - 1
            return true
        }
        guard Self.userMessageKinds.contains(event.kind) else { return true }
        if let id = ChatTranscript.userMessageID(of: event) {
            return messageIDs.remove(id) != nil
        }
        guard unnamedMessages > 0 else { return false }
        unnamedMessages -= 1
        return true
    }
}

extension ChatRecord {
    /// 旧版回放没有结束回执计数。只重置回放游标重新核对，不删除或重写历史。
    @discardableResult
    mutating func restoreReplayBoundaries() -> Bool {
        guard replay?.needsActivityRecovery == true else { return false }
        replay = SessionReplay(of: events)
        return true
    }

    /// Whether a message is still on its way to the host.
    var isSending: Bool {
        !(sending ?? []).isEmpty
    }

    /// `message` sent by the reader, shown at once from `sending` until the
    /// host echoes it, the composer emptied if it held that draft. Writing
    /// in a conversation is what moves it up the sidebar (`lastInteraction`),
    /// and a conversation the reader writes in is read.
    mutating func submit(_ message: ComposerDraft, at now: Date = Date()) {
        sending = (sending ?? []) + [message]
        if draft.id == message.id {
            draft = ComposerDraft()
        }
        summary.lastInteraction = now
        summary.markRead()
    }

    /// Takes out of `sending` each message `events` echo, and returns it
    /// with the event that echoed it. A draft put back by
    /// `reclaimUnsent` that the host did take is emptied too, unless its
    /// text was changed since.
    mutating func takeEchoed(by events: [TaskEvent], folder: DataFolder? = nil) -> [(draft: ComposerDraft, event: TaskEvent)] {
        var echoed: [(draft: ComposerDraft, event: TaskEvent)] = []
        let acknowledgements = events.flatMap(ChatTranscript.acceptedMessages)
        for event in acknowledgements {
            guard let id = ChatTranscript.userMessageID(of: event) else { continue }
            if let index = sending?.firstIndex(where: { $0.id == id }), let draft = sending?.remove(at: index) {
                echoed.append((draft, event))
                let remote = ChatTranscript.attachments(in: event.payload?["attachments"])
                let sent = ComposerAttachment.wireParts(of: draft.attachments)
                if remote.count == sent.count {
                    var files = sharedFiles ?? []
                    for (item, part) in zip(remote, sent) {
                        let local = part.file
                        guard local.shareBatch != nil, let key = local.storedFile,
                              !files.contains(where: { $0.path == item.path }) else { continue }
                        files.append(SharedHistoryFile(path: item.path, name: local.name, draftFile: key, summary: summary, folder: folder))
                    }
                    if !files.isEmpty { sharedFiles = files }
                }
            }
            if draft.id == id, draft.text == event.payload?["text"]?.stringValue ?? "" {
                draft = ComposerDraft()
            }
        }
        if sending?.isEmpty == true {
            sending = nil
        }
        return echoed
    }

    /// A send that failed: the message leaves `sending`, and its draft
    /// returns if nothing was typed since and the host did not record it
    /// before failing (its event shows it then). Returns whether it did.
    mutating func takeBack(_ message: ComposerDraft) -> Bool {
        sending?.removeAll { $0.id == message.id }
        if sending?.isEmpty == true {
            sending = nil
        }
        let recorded = events.contains { event in
            ChatTranscript.acceptedMessages(in: event).contains { ChatTranscript.userMessageID(of: $0) == message.id }
        }
        guard !recorded, draft.text.isEmpty, draft.attachments.isEmpty else { return false }
        draft = message
        return true
    }

    /// 没有 host 会话的记录结束过期运行态；调用者须先排除正在打开的请求。
    /// 有 sessionID 时必须向 host 核实，不能仅凭本地记录结束实际任务。
    @discardableResult
    mutating func endRunWithoutSession() -> Bool {
        guard sessionID == nil else { return false }
        summary.isWorking = false
        run = .ended
        return true
    }

    /// The session is now `task`. One that is not the task `events` came
    /// from belongs to a reopened session, and starts by replaying the whole
    /// history under its own numbering; `events` already hold it, so `take`
    /// reads past that replay instead of showing it again. With no history
    /// there is nothing to read past: a first task's events are all new,
    /// an error before its first prompt included.
    mutating func reopen(as task: TaskHandle, ended: Bool = false) {
        // A task is followed again, so whatever turn it is in is going until
        // the host or its events say otherwise — unless the host has already
        // reported it ended, which the newest task of a stored session is.
        run = ended ? .ended : (run == .stopping ? .stopping : .running)
        guard self.task != task else { return }
        self.task = task
        replay = events.isEmpty ? nil : SessionReplay(of: events)
    }

    /// host 会在两轮之间继续持有 agent task；是否正在生成只能由事件流判断。
    mutating func reconcileRun(isActive: Bool?, taskEnded: Bool = false) {
        if taskEnded {
            run = .ended
            summary.isWorking = isSending
        } else if let isActive {
            // 停止回执的本地栅栏一直保留到下一条 prompt/steer；迟到事件不能解除它。
            if isActive, run != .stopping { run = .running }
            if !isActive, run == nil { run = .running }
            summary.isWorking = isActive || (run == .stopping ? false : isSending)
        } else if isSending {
            summary.isWorking = true
        }
    }

    /// 旧版可能在历史未加载时换过任务，留下属于旧任务的越界游标。
    /// 只在同一任务的真实末尾证实越界后重建回放；历史、草稿及发送队列不变。
    @discardableResult
    mutating func recoverReplayIfAhead(of batch: TaskEventBatch) -> Bool {
        guard task?.taskID == batch.taskID, replay == nil,
              let latest = batch.snapshotLastSeq, cursor > latest,
              !events.isEmpty else { return false }
        replay = SessionReplay(of: events)
        return true
    }

    /// The task this replay belongs to has ended, so the rest of the history
    /// it was reading past is never coming: what arrives next is new.
    mutating func dropReplay() {
        replay = nil
    }

    /// Where reading the session's task goes on from.
    var cursor: EventSeq {
        replay?.cursor ?? events.last?.seq ?? .start
    }

    /// Adds the events of `batch` past the cursor, less a reopened task's
    /// replay, and returns them. Of the replay, only the resolutions of
    /// approvals the history left waiting are added (`SessionReplay`).
    mutating func take(_ batch: [TaskEvent]) -> [TaskEvent] {
        let fresh = batch.filter { $0.seq > cursor }
        guard var replay else {
            events += fresh
            return fresh
        }
        var resolved: [TaskEvent] = []
        for (index, event) in fresh.enumerated() {
            if replay.resolvesWaitingApproval(event) || replay.resolvesActivityEnd(event) {
                resolved.append(event)
            } else if !replay.replays(event) {
                self.replay = nil
                let taken = resolved + fresh[index...]
                events += taken
                return taken
            }
            replay.cursor = event.seq
        }
        self.replay = replay
        events += resolved
        return resolved
    }

    /// Where the end of the finished task `batch` answered for is, when this
    /// conversation read past it: the cursor is there, and its transcript
    /// still runs a turn (`isWorking`) though the task has ended. An earlier
    /// version read the `state` a reopened session's task ended with during
    /// its replay as part of the replay, and moved the cursor past it,
    /// where no attach brings it again. The host appends nothing after that
    /// `state`, so it is the task's last event, at `batch.lastSeq`. Nil
    /// when nothing is missing.
    func missedEnd(of batch: TaskEventBatch, isWorking: Bool) -> EventSeq? {
        guard isWorking, batch.finished, batch.lastSeq > .start, cursor >= batch.lastSeq else { return nil }
        return batch.lastSeq
    }

    /// Takes `end`, read again from the task, as the end `missedEnd` found
    /// at `seq`: that one event, once, which ends a replay still waiting.
    /// Nil, or anything but a `state` that ends the task at `seq`, is left
    /// out. Either way the row stops working, since the task has ended.
    /// Returns whether it took the event.
    @discardableResult
    mutating func takeMissedEnd(_ end: TaskEvent?, at seq: EventSeq) -> Bool {
        summary.isWorking = false
        // The task has ended, so the row must not keep the run it showed as
        // going: a saved `running` beside a cleared `isWorking` is what the
        // host's next list made look like a new run.
        run = .ended
        guard let end, end.seq == seq, ChatTranscript.endsTask(end), events.last != end else { return false }
        replay = nil
        events.append(end)
        return true
    }

    /// After a relaunch, what is still in `sending` may never have reached
    /// the host, so it goes back to the draft, before anything typed after
    /// it. A lone message keeps its id: if the host did take it, sending it
    /// again is not a second message, and its echo empties the draft.
    mutating func reclaimUnsent(folder: DataFolder? = nil) {
        _ = takeEchoed(by: events, folder: folder)
        guard let unsent = sending else { return }
        sending = nil
        let parts = (unsent + [draft]).filter { !$0.text.isEmpty || !$0.attachments.isEmpty }
        if parts.count == 1, let only = parts.first {
            draft = only
        } else {
            draft = ComposerDraft(text: parts.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n"),
                                  attachments: parts.flatMap(\.attachments))
        }
    }
}

/// Serial disk writes keep a slow earlier save from replacing a newer transcript.
actor ChatStore {
    private struct IndexFile: Codable {
        var version: Int
        var entries: [String: ChatIndexEntry]
    }

    // 文件名与记录身份不符时原样保留，不迁移、不覆盖也不当作空工作区。
    private enum RecordError: Error { case wrongIdentity }

    private let folder: DataFolder
    private var revisions: [UUID: Int] = [:]
    private var indexCache: [String: ChatIndexEntry] = [:]
    private var indexLoaded = false
    // 包括首屏提交前的待发送恢复。仅改头不改变正文版本，不必丢弃正在生成的预览。
    private var changedWhileIndexing: Set<UUID> = []

    init(folder: DataFolder) {
        self.folder = folder
    }

    private var chatsDirectory: URL {
        folder.root.appendingPathComponent("Chats", isDirectory: true)
    }

    /// 只在首屏之后读入或重建，不据此推断会话是否存在。
    private var indexStarted = false

    /// What `load` read, and the files that did not decode: each one moved
    /// into `Chats/Unreadable/` with why, so one file that does not decode — cut
    /// short, or written by another version — never takes every other
    /// conversation with it on each launch (issue #33), and is kept rather
    /// than overwritten.
    struct Loaded: Sendable {
        var records: [ChatRecord] = []
        /// How many events each conversation's file holds. A launch takes
        /// this and reads no events, so the sidebar and the pruning rules
        /// know a chat has a history without its megabytes.
        var eventCounts: [UUID: Int] = [:]
        var skippedRecord = false
        var unreadable: [(name: String, error: any Error)] = []
    }

    /// A conversation as it is kept on disk now: everything but its events,
    /// which live beside it in `ChatEventsFile` — how many there are, so the
    /// count the app prunes and pages by costs no read of them.
    private struct Head: Codable {
        var version = 2
        var summary: ChatSummary
        var draft = ComposerDraft()
        var sessionID: String?
        var task: TaskHandle?
        var run: ChatRunState?
        var sending: [ComposerDraft]?
        var replay: SessionReplay?
        var receivedShares: Set<UUID>?
        var sharedFiles: [SharedHistoryFile]?
        var automaticCompactionAttempt: ChatCompactionAttempt?
        var eventCount = 0

        init(_ record: ChatRecord) {
            summary = record.summary
            draft = record.draft
            sessionID = record.sessionID
            task = record.task
            run = record.run
            sending = record.sending
            replay = record.replay
            receivedShares = record.receivedShares
            sharedFiles = record.sharedFiles
            automaticCompactionAttempt = record.automaticCompactionAttempt
            eventCount = record.events.count
        }

        func record(events: [TaskEvent]) -> ChatRecord {
            ChatRecord(
                summary: summary,
                draft: draft,
                sessionID: sessionID,
                task: task,
                run: run,
                events: events,
                sending: sending,
                replay: replay,
                receivedShares: receivedShares,
                sharedFiles: sharedFiles,
                automaticCompactionAttempt: automaticCompactionAttempt,
            )
        }

        func counting(_ count: Int) -> Head {
            var head = self
            head.eventCount = count
            return head
        }
    }

    /// How many events of each conversation are on disk, as `save` left them.
    private var written: [UUID: Int] = [:]

    // 启动只走下方 load(readingEvents: false)。搜索索引不能替代会话头、提供排序或决定是否清理草稿。
    // 把已验证的缓存先交给正在搜索的页面，失效的条目再逐批读正文。所有文件读取在存储 actor 外，
    // 不占用前台保存或删除的队列。重建期间产生的正文保存和删除始终优先于后台结果。
    func refreshSearchIndex(
        for ids: [UUID],
        receive: @MainActor @Sendable ([UUID: ChatIndexEntry]) -> Void,
    ) async {
        guard !indexStarted else { return }
        indexStarted = true
        let directory = chatsDirectory
        let cached = await Task.detached(priority: .utility) {
            Self.readIndex(in: directory)
        }.value
        let matches = await Task.detached(priority: .utility) {
            var valid: [UUID: ChatIndexEntry] = [:]
            var missing: [UUID] = []
            for id in ids {
                guard let stamp = Self.eventStamp(id, in: directory) else { continue }
                if let entry = cached[id.uuidString], entry.id == id,
                   entry.eventsMtime == stamp.mtime, entry.eventsSize == stamp.size {
                    valid[id] = entry
                } else {
                    missing.append(id)
                }
            }
            return (valid, missing)
        }.value
        let hits = mergePreviews(matches.0)
        if !hits.isEmpty { await receive(hits) }
        let missing = matches.1
        let batchSize = 12
        for start in stride(from: 0, to: missing.count, by: batchSize) {
            let batch = missing[start ..< min(start + batchSize, missing.count)]
            let generated = await Task.detached(priority: .utility) {
                var entries: [UUID: ChatIndexEntry] = [:]
                for id in batch {
                    entries[id] = Self.makePreview(id, in: directory)
                }
                return entries
            }.value
            let accepted = mergePreviews(generated)
            if !accepted.isEmpty { await receive(accepted) }
        }
        indexLoaded = true
        changedWhileIndexing.removeAll()
        if indexCache != cached { persistIndex() }
    }

    private func mergePreviews(_ entries: [UUID: ChatIndexEntry]) -> [UUID: ChatIndexEntry] {
        var accepted: [UUID: ChatIndexEntry] = [:]
        for (id, entry) in entries where revisions[id] != Int.max && !changedWhileIndexing.contains(id) {
            indexCache[id.uuidString] = entry
            accepted[id] = entry
        }
        return accepted
    }

    private static func eventStamp(_ id: UUID, in directory: URL) -> (mtime: TimeInterval, size: Int64)? {
        let url = ChatEventsFile.url(for: id, in: directory)
        guard let path = CanonicalPath.resolve(url.path), path == url.path,
              let stamp = fileStamp(at: path), stamp.size > 0 else { return nil }
        return stamp
    }

    private static func makePreview(_ id: UUID, in directory: URL) -> ChatIndexEntry? {
        guard let stamp = eventStamp(id, in: directory) else { return nil }
        let sample: [TaskEvent]?
        if stamp.size <= 2 * 1024 * 1024 {
            sample = try? ChatEventsFile.read(id, in: directory, parallelism: 1)
        } else {
            sample = try? ChatEventsFile.readPreview(id, in: directory)
        }
        guard let sample, let current = eventStamp(id, in: directory), current == stamp else { return nil }
        return ChatIndexEntry(id: id, stamp: stamp, events: sample)
    }

    private static func fileStamp(at path: String) -> (mtime: TimeInterval, size: Int64)? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return (mtime, Int64(info.st_size))
    }

    private static func readIndex(in folder: URL) -> [String: ChatIndexEntry] {
        let indexURL = folder.appendingPathComponent("index.json")
        // persisted-read: 缓存损坏只重建搜索预览，不接触真实会话或历史。
        guard let directory = CanonicalPath.resolve(folder.path),
              directory == folder.path,
              let path = CanonicalPath.resolve(indexURL.path),
              path == directory + "/index.json",
              let stamp = Self.fileStamp(at: path), stamp.size <= 32 * 1024 * 1024,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let file = try? JSONDecoder().decode(IndexFile.self, from: data),
              file.version == ChatIndexEntry.currentVersion
        else { return [:] }
        return file.entries
    }

    private func persistIndex() {
        guard let directory = CanonicalPath.resolve(chatsDirectory.path),
              directory == chatsDirectory.path,
              let data = try? JSONEncoder().encode(IndexFile(version: ChatIndexEntry.currentVersion, entries: indexCache))
        else { return }
        try? data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("index.json"), options: .atomic)
    }

    /// `readingEvents` false is what launching does: it reads each record's
    /// head and how many events sit beside it, and no event at all. The
    /// conversation's events are read later, when it is opened or followed,
    /// with `events(_:in:)`.
    func load(readingEvents: Bool = true, sweepAttachments: Bool = true) throws -> Loaded {
        let directory = folder.root.appendingPathComponent("Chats")
        try folder.makeLevels(to: directory)
        guard let directoryPath = CanonicalPath.resolve(directory.path) else { throw CocoaError(.fileReadNoSuchFile) }
        restoreReadable(in: directory)
        var loaded = Loaded()
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where url.pathExtension == "json"
        {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
            // 非会话 JSON 不影响完整性；已识别但暂不可读的会话保留原件，禁止误建、误清理。
            guard let path = CanonicalPath.resolve(url.path), path == directoryPath + "/" + url.lastPathComponent,
                  Self.fileStamp(at: path) != nil, loaded.eventCounts[id] == nil,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: path))
            else {
                loaded.skippedRecord = true
                continue
            }
            do {
                let (record, count) = try read(id: id, data: data, in: directory, readingEvents: readingEvents)
                loaded.records.append(record)
                loaded.eventCounts[id] = count
            } catch RecordError.wrongIdentity {
                loaded.skippedRecord = true
            } catch {
                loaded.unreadable.append((url.lastPathComponent, error))
                setAside(url, in: directory)
            }
        }
        // 所有会话头都能读时，回收没有被任何草稿引用的附件副本：中断的
        // 复制会在数据文件夹留下一个没有索引的 UUID。
        if sweepAttachments, !loaded.skippedRecord, loaded.unreadable.isEmpty {
            let aside = directory.appendingPathComponent("Unreadable")
            var metadata = stat()
            if lstat(aside.path, &metadata) != 0, errno == ENOENT {
                let storage = directory.appendingPathComponent("AttachmentFiles")
                if CanonicalPath.resolve(storage.path) == directoryPath + "/AttachmentFiles" {
                    let keep = Set(loaded.records.flatMap { ([$0.draft] + ($0.sending ?? [])).flatMap(\.attachments).compactMap(\.storedFile) })
                    for name in (try? FileManager.default.contentsOfDirectory(atPath: storage.path)) ?? [] {
                        if let key = UUID(uuidString: name), !keep.contains(key) {
                            unlink(storage.appendingPathComponent(name).path)
                        }
                    }
                }
            }
        }
        // 会话头是回执：一旦草稿入档，就把分享收件箱里的原文件清掉。
        for record in loaded.records {
            let attachments = ([record.draft] + (record.sending ?? [])).flatMap(\.attachments)
            if attachments.contains(where: { $0.shareBatch != nil }) { ShareInbox.acknowledge(attachments) }
            for batch in record.receivedShares ?? [] { ShareInbox.acknowledgeBatch(batch) }
        }
        return loaded
    }

    /// One conversation: its head and the events beside it, and how many
    /// there are. A record written before the split still carries them
    /// inline, and is moved out here, once. With `readingEvents` false the
    /// events stay on disk and only the count comes back.
    private func read(
        id: UUID,
        data: Data,
        in directory: URL,
        readingEvents: Bool,
    ) throws -> (record: ChatRecord, count: Int) {
        let decoder = JSONDecoder()
        if let head = try? decoder.decode(Head.self, from: data) {
            guard head.summary.id == id else { throw RecordError.wrongIdentity }
            if !readingEvents {
                written[id] = head.eventCount
                return (head.record(events: []), head.eventCount)
            }
            // The event file is the truth about how many there are: a save that
            // appended them and was cut off before it wrote the head leaves
            // more than the head says, and none of them is lost.
            let events = try ChatEventsFile.read(id, in: directory)
            written[id] = events.count
            if events.count != head.eventCount {
                try write(head.counting(events.count), into: directory)
            }
            return (head.record(events: events), events.count)
        }
        // No `version`: a record from before the split, events included.
        let record = try decoder.decode(ChatRecord.self, from: data)
        guard record.summary.id == id else { throw RecordError.wrongIdentity }
        try migrate(record, into: directory)
        written[id] = record.events.count
        guard readingEvents else {
            return (Head(record).record(events: []), record.events.count)
        }
        return (record, record.events.count)
    }

    /// Writes a legacy record's events to their own file and then the record
    /// without them. The order is what makes it safe: a launch cut off between
    /// the two finds the old record still whole and migrates again.
    private func migrate(_ record: ChatRecord, into directory: URL) throws {
        try ChatEventsFile.write(record.events, for: record.summary.id, in: directory)
        try write(Head(record), into: directory)
    }

    /// Puts back a conversation set aside earlier that decodes now — one a
    /// newer version wrote, back after an upgrade — unless its place has
    /// been taken since.
    private func restoreReadable(in directory: URL) {
        let aside = directory.appendingPathComponent("Unreadable", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: aside.path) else { return }
        for name in names where name.hasSuffix(".json") {
            guard let id = UUID(uuidString: String(name.prefix(36))) else { continue }
            let source = aside.appendingPathComponent(name)
            let destination = directory.appendingPathComponent(id.uuidString + ".json")
            guard !FileManager.default.fileExists(atPath: destination.path),
                  let data = try? Data(contentsOf: source)
            else { continue }
            // A record without its events would open the conversation with no
            // history: that one stays where it is.
            let readable: Bool
            if let head = try? JSONDecoder().decode(Head.self, from: data) {
                readable = head.eventCount == 0
                    || FileManager.default.fileExists(atPath: ChatEventsFile.url(for: id, in: directory).path)
            } else {
                readable = (try? JSONDecoder().decode(ChatRecord.self, from: data)) != nil
            }
            guard readable else { continue }
            rename(source.path, destination.path)
        }
    }

    /// Moves an unreadable conversation out of the way, under a name no
    /// other file there has. When that fails it stays, and is read past
    /// again next time.
    private func setAside(_ url: URL, in directory: URL) {
        let aside = directory.appendingPathComponent("Unreadable", isDirectory: true)
        guard (try? folder.makeLevels(to: aside)) != nil else { return }
        let stem = url.deletingPathExtension().lastPathComponent + "-\(Int(Date().timeIntervalSince1970))"
        var destination = aside.appendingPathComponent(stem + ".json")
        var attempt = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            attempt += 1
            destination = aside.appendingPathComponent("\(stem)-\(attempt).json")
        }
        rename(url.path, destination.path)
    }

    /// `writesEvents` false is a conversation whose events were not read: only
    /// its head is written, and `eventCount` — how many its file holds — keeps
    /// the count the next launch prunes and pages by, so a chat whose events
    /// are merely unread is never mistaken for an empty one.
    func save(
        _ record: ChatRecord,
        revision: Int,
        writesEvents: Bool = true,
        eventCount: Int? = nil,
    ) throws {
        let id = record.summary.id
        guard revision > (revisions[id] ?? -1) else { return }
        let directory = folder.root.appendingPathComponent("Chats")
        try folder.makeLevels(to: directory)
        // The events first and the head after, so a launch cut off between the
        // two reads more events than the head names and keeps them (`read`).
        // A conversation that went backwards — a compaction, a rewind, an edit
        // — is written out whole; anything else only appends what it gained,
        // which is what a streamed turn costs now.
        if writesEvents {
            let onDisk = written[id] ?? 0
            // The remembered count is only a cursor while the file really ends
            // with the event before it. A save cut off before it wrote the head
            // leaves the count behind the file, and appending from it wrote
            // lines the file already held — a history grown to several copies
            // of itself, which no longer decodes and left the conversation
            // unopenable. A `seq` cannot tell, since a reopened task replays
            // the history under numbering of its own.
            if ChatEventsFile.holds(record.events, count: onDisk, for: id, in: directory) {
                if record.events.count > onDisk {
                    try ChatEventsFile.append(Array(record.events[onDisk...]), for: id, in: directory)
                }
            } else {
                try ChatEventsFile.write(record.events, for: id, in: directory)
            }
        }
        let head = Head(record)
        try write(eventCount.map(head.counting) ?? head, into: directory)
        ShareInbox.acknowledge(record.draft.attachments + (record.sending ?? []).flatMap(\.attachments))
        for batch in record.receivedShares ?? [] { ShareInbox.acknowledgeBatch(batch) }
        if writesEvents { written[id] = record.events.count }
        revisions[id] = revision
        // 改草稿、标题、已读状态只涉及会话头；不能拿空正文覆盖预览。
        guard writesEvents else { return }
        if !indexLoaded { changedWhileIndexing.insert(id) }
        let key = id.uuidString
        let next: ChatIndexEntry? = Self.eventStamp(id, in: directory).map { stamp in
            ChatIndexEntry(id: id, stamp: stamp, events: record.events)
        }
        guard indexCache[key] != next else { return }
        indexCache[key] = next
        if indexLoaded { persistIndex() }
    }

    /// What a read of a conversation's events found on disk, after a launch
    /// that only counted them.
    func note(eventsOnDisk id: UUID, count: Int) {
        written[id] = count
    }

    /// The conversation's record without its events, replaced atomically.
    private func write(_ head: Head, into directory: URL) throws {
        try JSONEncoder().encode(head).write(
            to: directory.appendingPathComponent(head.summary.id.uuidString + ".json"),
            options: .atomic,
        )
    }

    func remove(_ id: UUID) throws {
        let directory = folder.root.appendingPathComponent("Chats")
        do {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(id.uuidString + ".json"))
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Deleting before the first queued save is also a successful delete.
        }
        ChatEventsFile.remove(id, in: directory)
        written[id] = 0
        revisions[id] = Int.max
        if indexCache.removeValue(forKey: id.uuidString) != nil, indexLoaded {
            persistIndex()
        }
    }
}
