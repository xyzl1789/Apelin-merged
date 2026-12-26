import ApelinCore
import ApelinProtocol
import Darwin
import Foundation
import UIKit
import UniformTypeIdentifiers

/// Owns chat history, drafts and live sessions independently of the selected page.
@MainActor
final class ChatRuntime {
    /// The window's runtime, which names a conversation's journal in
    /// Settings ▸ Logs however Settings was opened.
    weak static var active: ChatRuntime?

    @objc dynamic var onChange: (() -> Void)?

    /// 事件和按需读入的历史只作会话内更新；标题、会话树等跨会话变化走 onChange。
    struct EventChange {
        let id: UUID
        var summaryChanged = false
        var filesMayHaveChanged = false
    }

    var onEventsChanged: ((EventChange) -> Void)?
    /// 附件就绪只更新显示，不触发事件发布或侧栏刷新。
    var onDisplayFilesChanged: ((UUID) -> Void)?
    /// The saved conversations could not be read.
    @objc dynamic var onError: ((Error) -> Void)?
    /// A conversation could not be written; it goes on in memory and is
    /// written again with the next save that gets through.
    @objc dynamic var onSaveFailure: ((Error) -> Void)?
    /// A save got through after one had failed.
    @objc dynamic var onSaveRecovered: (() -> Void)?
    /// A conversation's draft was put back from outside the composer.
    @objc dynamic var onDraftRestored: ((UUID) -> Void)?
    /// Queued messages a stopped run never took went back to a
    /// conversation's composer, which the reader has yet to be told.
    var onUnsentReturned: ((UUID, DroppedMessages.Returned) -> Void)?
    /// Builds an agent ran completed, counted once each from the events a
    /// conversation had not read before (`CompletedBuilds`).
    @objc dynamic var onBuildsCompleted: ((Int) -> Void)?
    var onSignal: ((ChatSignal) -> Void)?
    private var signalStream = ChatSignalStream()
    @objc dynamic private(set) var isLoaded = false
    private(set) var isChatListComplete = false
    /// 仅用于搜索和小组件；列表、选择与草稿一律来自真实会话头。
    static let searchPreviewsChanged = Notification.Name("wiki.qaq.apelin.searchPreviewsChanged")
    /// The saved conversations have been checked against the host's live
    /// sessions once: what says working is working.
    @objc dynamic private(set) var isReconciled = false
    private(set) var records: [UUID: ChatRecord] = [:]
    let activityIcons = ChatActivityIndex()
    private let store = ChatStore(folder: .app)
    @objc dynamic private var revision = 0
    private var indexEntries: [UUID: ChatIndexEntry] = [:]
    private var previewCache: [UUID: (eventCount: Int, text: String)] = [:]
    private var widgetCache: [UUID: (eventCount: Int, failed: Bool, waitingTool: String?)] = [:]
    private var readers: [UUID: Task<Void, Never>] = [:]
    private var readerTasks: [UUID: TaskHandle] = [:]
    // 工作进程的明确失效回执可能先于事件流到达，按任务临时隔离该卡。
    private var expiredCards: [UUID: (task: TaskHandle, ids: Set<String>)] = [:]
    private var readerTokens: [UUID: UUID] = [:]
    /// The loop that asks the host which sessions are live, while the app is
    /// in front (`watchHostRuns`).
    private var runReconcile: Task<Void, Never>?
    private var opening: [UUID: Task<AgentOpenResponse, Error>] = [:]
    private var noticeTitleUpdates: [UUID: Task<Void, Never>] = [:]
    /// 只缓存已经确认的会话／任务／标题；本地标题仍由原 ChatStore 持久化。
    private var noticeTitlesConfirmed: [UUID: NoticeTitleTarget] = [:]
    private var permissionObserver: NSObjectProtocol?
    private var policySyncTask: Task<Void, Never>?
    private var policySyncDirty = false

    private struct NoticeTitleTarget: Equatable {
        var sessionID: String
        var task: TaskHandle?
        var title: String
    }

    init() {
        permissionObserver = NotificationCenter.default.addObserver(
            forName: .agentPermissionsChanged,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.syncPolicyToLiveSessions()
            }
        }
    }

    deinit {
        if let permissionObserver {
            NotificationCenter.default.removeObserver(permissionObserver)
        }
    }

    /// 提交后、host 回执前仍在途的发送；Stop 可先撤回草稿，不必等网络请求返回。
    private var pendingSends: [PendingSend] = []
    /// 手动压缩期间本地收下的草稿按提交顺序交给宿主，尾部只属于这一条会话。
    private var delayedDeliveries: [UUID: (draft: UUID, task: Task<Void, Never>)] = [:]
    /// 由草稿触发、仍在进行的会话预热。它不创建第二个打开请求，
    /// 用户点击发送时会等待同一次打开完成。
    private var prewarming: Set<UUID> = []
    /// A newer Stop or Rewind supersedes an earlier Stop's queue continuation.
    @objc dynamic private var stopContinuations: [UUID: UUID] = [:]

    /// 只向输入栏交付宿主事件之间的本地状态；不修改摘要、活动发布或请求流程。
    var onComposerTransition: ((UUID, ChatTaskProgress.Phase?) -> Void)?
    private(set) var composerTransitions: [UUID: (token: UUID, phase: ChatTaskProgress.Phase)] = [:]

    @discardableResult
    private func showTransition(
        _ phase: ChatTaskProgress.Phase?, in id: UUID, token: UUID = UUID(), result: ChatTaskProgress.Phase? = nil
    ) -> UUID {
        if let phase {
            composerTransitions[id] = (token, phase)
        } else {
            guard composerTransitions[id]?.token == token else { return token }
            composerTransitions[id] = nil
        }
        onComposerTransition?(id, result)
        return token
    }
    /// 本轮消息已经自动恢复过的会话。一次 submit 到下一次 submit 之间，
    /// 一个会话只自动切换模型或重试一次：重发后再次失败、或同一批里多个
    /// error，都不会把它变成循环（用集合是为了只关心“本轮是否恢复过”）。
    private var autoRecovered: Set<UUID> = []
    /// A message's attachment, read from its file once and kept while it is
    /// among the most recently asked for. A conversation's pictures are what a
    /// long history's memory was made of, and each is re-readable from its
    /// file, so only so many stay read at once.
    private var attachmentCache: [String: ComposerAttachment] = [:]
    /// The paths in `attachmentCache`, least recently asked for first.
    private var attachmentOrder: [String] = []
    private var attachmentBytes = 0
    /// How many attachment bytes stay read at once.
    private static let attachmentCacheBytes = 48 * 1024 * 1024
    /// 实时与历史各保留一个显示窗口，避免大文件挤出缓存后无限重读。
    private struct FileRequest: Hashable, Sendable {
        let item: AgentAttachment
        let inline: Bool
    }

    @MainActor
    private final class DisplayFiles {
        var chat: UUID?
        var files: [FileRequest: ComposerAttachment] = [:]
        var failedAt: [FileRequest: Int] = [:]
        var links: [UUID: (text: String, references: [(range: NSRange, path: String)])] = [:]
        var task: Task<Void, Never>?
        var requested: Set<FileRequest> = []
        var token = UUID()

        func reset() {
            task?.cancel()
            task = nil
            token = UUID()
            chat = nil
            files.removeAll()
            failedAt.removeAll()
            links.removeAll()
            requested.removeAll()
        }
    }
    private let liveFiles = DisplayFiles()
    private let earlierFiles = DisplayFiles()
    private var transcripts = ChatTranscriptCache()
    /// 桌宠独立只读投影；不触碰 UI transcript 缓存、通知或实时活动。
    var petHUDMirrorProjection = PetHUDMirrorProjection()
    private(set) var petHUDHostCheckedAt: TimeInterval?
    /// Conversations whose events are not in memory. A launch reads each
    /// record's head and how many events sit beside it, and the events
    /// themselves are read when the conversation is opened or followed.
    private var unloadedEvents: Set<UUID> = []
    /// How many events each conversation has on disk. That is what a chat's
    /// history is known by while its events are unread, so a chat that has
    /// one is never taken for an empty one (`isUntouched`).
    private var eventCounts: [UUID: Int] = [:]
    /// The events that opened another conversation, as read from the file of a
    /// chat whose history is not in memory. Restoring lineage needs them and
    /// nothing else, so a launch scans the files instead of keeping every
    /// history resident (`scanLineage`).
    private var lineageOpened: [UUID: [TaskEvent]] = [:]
    /// Conversations whose latest state is in memory only.
    @objc dynamic private var unsaved: Set<UUID> = []
    /// Conversations being written, and those changed again meanwhile. A
    /// conversation is written once at a time and then once more with what
    /// it holds by then, so one that streams faster than it can be written
    /// queues no save, nor a copy of its whole history, per batch.
    @objc dynamic private var saving: Set<UUID> = []
    @objc dynamic private var savesPending: Set<UUID> = []
    /// Pending saves that go as soon as the write under way ends: a turn
    /// began or ended, or the reader changed something.
    @objc dynamic private var savesUrgent: Set<UUID> = []
    /// When each conversation's last write ended. A streamed or typed
    /// change waits until `saveInterval` after it, so a long history is
    /// written at most once in that time, and a write that took longer
    /// pushes the next one back as far.
    private var savedAt: [UUID: ContinuousClock.Instant] = [:]
    /// Saves waiting for their interval, by conversation.
    private var savesDeferred: [UUID: Task<Void, Never>] = [:]
    /// Called once no conversation is being written (`saveNow`).
    private var savesDrained: [() -> Void] = []
    private static let saveInterval: Duration = .seconds(3)
    /// 保存防重标记期间的自动压缩请求；停止可使其失效，不能在停止后补启动。
    private var automaticCompactionRequests: [UUID: UUID] = [:]
    // 任务归会话持有，页面只观察状态，切换页面不取消压缩。
    var manualCompactions: [UUID: ManualCompaction] = [:]
    /// Who waits for a conversation's compaction to end, by conversation.
    private var compactions: [UUID: CheckedContinuation<AgentCompactionResult, Error>] = [:]

    var summaries: [ChatSummary] {
        ChatLineage.projected(records.values.map(\.summary))
    }

    /// Only the presentation changes; each branch keeps its creation-time
    /// title on disk in case its direct parent is later deleted.
    func summary(_ id: UUID) -> ChatSummary? {
        summaries.first { $0.id == id }
    }

    private func restoreLineage(sessions: [AgentSessionSummary] = []) {
        // The scan looks through a conversation's events for the ones that
        // opened another, so it needs the events of the chats that could be a
        // parent — not every chat the app has. With no session from the host
        // to narrow that by, every chat is scanned, from what `scanLineage`
        // read of its file while the chat's history stayed on disk.
        let parents = Set(sessions.compactMap(\.parentSessionID))
        let named = Set(records.values.compactMap(\.summary.parentChatID))
        var opened: [UUID: [TaskEvent]] = [:]
        for record in records.values {
            guard sessions.isEmpty
                || record.sessionID.map(parents.contains) == true
                || named.contains(record.summary.id)
            else { continue }
            if unloadedEvents.contains(record.summary.id) {
                opened[record.summary.id] = lineageOpened[record.summary.id] ?? []
            }
        }
        for id in ChatAdoption.restoreLineage(in: &records, sessions: sessions, opened: opened) {
            persist(id, urgent: true)
        }
    }

    /// Reads from disk, off the main queue, the events that opened another
    /// conversation in every chat whose history is not in memory. A launch
    /// restores the edges between chats from these few events; the histories
    /// themselves stay on disk until a chat is opened (`loadEvents`).
    private func scanLineage() async {
        let ids = unloadedEvents
        guard !ids.isEmpty else { return }
        let folder = DataFolder.app.root.appendingPathComponent("Chats")
        let found = await Task.detached(priority: .utility) { () -> [UUID: [TaskEvent]] in
            var opened: [UUID: [TaskEvent]] = [:]
            for id in ids {
                guard let result = try? ChatEventsFile.cachedScan(AgentConversations.openedEventKind, for: id, in: folder),
                      !result.events.isEmpty
                else { continue }
                opened[id] = result.events
            }
            return opened
        }.value
        lineageOpened.merge(found) { _, new in new }
    }

    /// The conversation the reader is looking at, nil while they look at
    /// none (`RootInterfaceController.syncViewedChat`). A reply that comes
    /// while another is looked at, or none, leaves it unread; looking at
    /// one reads it (`ChatUnread`).
    @objc dynamic var viewedChat: UUID? {
        didSet {
            guard let viewedChat, viewedChat != oldValue, records[viewedChat]?.summary.markRead() == true else { return }
            changed(viewedChat)
        }
    }

    /// 将权限设置变更同步到当前所有正在跟随的会话；新变更在前一批完成后再发送。
    func syncPolicyToLiveSessions() async {
        policySyncDirty = true
        if let existing = policySyncTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { policySyncTask = nil }
            while policySyncDirty {
                policySyncDirty = false
                let mode = AgentPermissions.mode
                let asksBeforeScreen = AgentPermissions.asksBeforeScreen
                let allowsUnlock = AgentPermissions.allowsUnlock
                let sessions = records.values.compactMap { record -> String? in
                    guard let sessionID = record.sessionID, readers[record.summary.id] != nil else { return nil }
                    return sessionID
                }
                guard !sessions.isEmpty else { continue }
                await withTaskGroup(of: Void.self) { group in
                    for sessionID in sessions {
                        group.addTask {
                            _ = try? await ApelinService.app.agentUpdatePolicy(
                                sessionID: sessionID,
                                approvalMode: mode,
                                asksBeforeScreen: asksBeforeScreen,
                                allowsUnlock: allowsUnlock,
                            )
                        }
                    }
                }
            }
        }
        policySyncTask = task
        await task.value
    }

    private var startedSearchIndex = false

    /// 根界面已经出现且首份会话列表已提交，才开始派生索引。任何页面都不等待它。
    func startSearchIndexIfNeeded() {
        guard isLoaded, !startedSearchIndex else { return }
        startedSearchIndex = true
        let ids = Array(records.keys)
        Task(priority: .utility) { [weak self, store] in
            await store.refreshSearchIndex(for: ids) { [weak self] entries in
                guard let self else { return }
                var changed = false
                for (id, entry) in entries where self.records[id] != nil && self.unloadedEvents.contains(id) {
                    self.indexEntries[id] = entry
                    changed = true
                }
                if changed { NotificationCenter.default.post(name: Self.searchPreviewsChanged, object: self) }
            }
            guard let self, !self.indexEntries.isEmpty else { return }
            self.onSearchIndexReady?()
        }
    }

    var onSearchIndexReady: (() -> Void)?

    func searchPreview(for id: UUID) -> String {
        if unloadedEvents.contains(id) { return indexEntries[id]?.previewText ?? "" }
        guard let record = records[id] else { return "" }
        if let cached = previewCache[id], cached.eventCount == record.events.count { return cached.text }
        let text = ChatIndexEntry.previewText(of: record)
        previewCache[id] = (record.events.count, text)
        return text
    }

    func widgetState(for id: UUID) -> (hasActivity: Bool, failed: Bool, waitingTool: String?) {
        guard let record = records[id] else { return (false, false, nil) }
        let hasActivity = (eventCounts[id] ?? record.events.count) > 0 || record.sending != nil
        guard hasActivity else { return (false, false, nil) }
        if unloadedEvents.contains(id) {
            let preview = indexEntries[id]
            return (true, preview?.widgetFailed ?? false, preview?.widgetWaitingTool)
        }
        if let cached = widgetCache[id], cached.eventCount == record.events.count {
            return (true, cached.failed, cached.waitingTool)
        }
        let computed = ChatIndexEntry.widgetSummary(of: record.events)
        widgetCache[id] = (record.events.count, computed.failed, computed.waitingTool)
        return (true, computed.failed, computed.waitingTool)
    }

    func widgetFocus(for id: UUID) -> ChatActivityFocus? {
        guard let record = records[id], record.summary.isWorking else { return nil }
        if unloadedEvents.contains(id) {
            return ChatActivityFocus(
                id: id,
                lastInteraction: record.summary.lastInteraction,
                approvalID: nil,
                isStopping: record.run == .stopping,
            )
        }
        return record.widgetFocus
    }

    // 视图和工具栏仍在构造时就开始唯一一次读头。只预读数据，不提前恢复选择或启动会话。
    private var launchHeads: Task<ChatStore.Loaded, Error>?

    @discardableResult
    func prefetchHeads() -> Task<ChatStore.Loaded, Error> {
        if let launchHeads { return launchHeads }
        let task = Task.detached(priority: .userInitiated) { [store] in
            try await store.load(readingEvents: false, sweepAttachments: false)
        }
        launchHeads = task
        return task
    }

    /// 读取已保存的会话。未触碰的空会话只保留全局选中项和各项目最后打开项。
    /// 目录异常时仍允许用户主动新建，但绝不自动补建（#33）。
    func load(keeping selected: UUID?) async {
        do {
            defer { launchHeads = nil }
            let loaded = try await prefetchHeads().value
            isChatListComplete = loaded.unreadable.isEmpty && !loaded.skippedRecord
            loaded.unreadable.forEach(ConversationJournal.unreadable)
            for record in loaded.records {
                let id = record.summary.id
                eventCounts[id] = loaded.eventCounts[id] ?? record.events.count
                unloadedEvents.insert(id)
                records[id] = record
                if record.sending != nil {
                    // A pending send is never hidden behind an index row: its echo must be reconciled before the composer opens.
                    do {
                        try await prepareEvents(id)
                        records[id]?.reclaimUnsent(folder: .app)
                        persist(id, urgent: true)
                    } catch {
                        onError?(error)
                    }
                }
            }
        } catch {
            onError?(error)
        }
        // 各项目最后打开的空会话也必须保留，不能仅保留全局最后一条。
        let remembered = WorkspaceChatSelection().rememberedIDs
        for record in records.values where isUntouched(record) && record.summary.id != selected
            && !remembered.contains(record.summary.id) {
            try? await removeRecord(record.summary.id)
            if record.summary.projectName == nil {
                // the folder the menu's Open Terminal or Browse Files made,
                // if it was left empty; rmdir takes nothing else
                rmdir(DataFolder.app.root.appendingPathComponent("Temporary/" + record.summary.id.uuidString).path)
            }
        }
        // a project deleted while the app was away
        let currentSummaries = summaries
        let gone = await Task.detached(priority: .utility) {
            DeletedProjects.gone(from: currentSummaries, in: .app)
        }.value
        await forget(gone)
        restoreLineage()
        isLoaded = true
        onChange?()
        // The events that opened another conversation are read from the files
        // on a background pass, not here: the list comes up from the heads
        // alone, and an edge a record lost is restored a moment later.
        Task { [weak self] in
            guard let self else { return }
            await self.scanLineage()
            self.restoreLineage()
        }
        // 启动时连接失败不是空列表。让已有实时活动等到第一次有效对账，
        // 不要把仍然运行的会话当成结束；轮询和回前台时都会重试。
        await reconcileRuns()
        watchHostRuns()
        warmRecentEvents()
    }

    private func finishInitialReconciliation(with live: [AgentSessionSummary]) {
        // What agents opened while the app was not following their openers.
        // Resolve parents before children without relying on the host's order.
        var remaining = live
        while !remaining.isEmpty {
            let count = records.count
            remaining.removeAll { session in
                // A chat an agent opened, or one a phone holds: neither is
                // the app's, and both are listed here.
                guard let record = ChatAdoption.record(session: session, records: Array(records.values))
                    ?? ChatAdoption.record(channel: session, records: Array(records.values))
                else { return false }
                adopt(record, initialModelGroupID: session.initialModelGroupID)
                return true
            }
            if records.count == count { break }
        }
        restoreLineage(sessions: live)
        isReconciled = true
        onChange?()
    }

    /// Puts every saved row in step with what the host reports now: a run it
    /// serves is followed, and one nothing is left to follow ends — a task
    /// that ended while the app was away, a session the host no longer has.
    /// Run whenever the app comes back in front, so a row that lost its run
    /// stops saying it is without a relaunch.
    ///
    /// A host that does not answer is not the same as one that has nothing:
    /// only an answer may end a row's run. Treating a miss as an empty list
    /// cleared every row's spinner while its turn was still going.
    func reconcileRuns() async {
        guard isLoaded else { return }
        let epoch = UUID()
        reconciliationEpoch = epoch
        let starting = records.mapValues { ($0.sessionID, $0.task) }
        do {
            let answer = try await ApelinService.app.agentList()
            guard reconciliationEpoch == epoch else { return }
            petHUDHostCheckedAt = ProcessInfo.processInfo.systemUptime
            await reconcile(with: answer.sessions, starting: starting, epoch: epoch)
            guard reconciliationEpoch == epoch else { return }
            if !isReconciled { finishInitialReconciliation(with: answer.sessions) }
            synchronizeNoticeTitles()
        } catch let error as ApelinError where error.code == .backendUnavailable && !isReconciled {
            guard reconciliationEpoch == epoch else { return }
            // 客户端宽限期已过，允许无特权模式正常使用；短暂断线或超时则继续等。
            await reconcile(with: [], starting: starting, epoch: epoch)
            guard reconciliationEpoch == epoch, !isReconciled else { return }
            finishInitialReconciliation(with: [])
        } catch {
            // 不把连接中断或超时解释成会话全部结束。
        }
    }

    /// Every few seconds, while the app is in front, the host's live sessions
    /// are asked for again. A run that ended with no page following it — a
    /// failure, a Stop, the host restarting — otherwise leaves its row
    /// spinning with nothing left to stop, and only the host can say it is
    /// over. The chat page used to be the only place that asked, so every
    /// other row kept its spinner until the next launch.
    private func watchHostRuns() {
        guard runReconcile == nil else { return }
        runReconcile = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { return }
                // 后台仍有进行中的会话时继续同步，不因断言尚在申请或被拒绝就跳过。
                // 这里只决定进程获准运行时是否同步，不能阻止系统挂起应用。
                guard UIApplication.shared.applicationState != .background ||
                    self.records.values.contains(where: { $0.summary.isWorking }) else { continue }

                await self.reconcileRuns()
            }
        }
    }

    /// 预热最近几条对话的事件：冷启动后第一次打开原本要等整份历史读完、
    /// 解码完才显示，而读者最先点的几乎总是最近那几条。以较低的优先级读，
    /// 读完就装进内存，打开时 `prepareEvents` 便不必再等。
    private func warmRecentEvents(limit: Int = 1) {
        let recent = records.values
            .filter { unloadedEvents.contains($0.summary.id) }
            .sorted { $0.summary.lastInteraction > $1.summary.lastInteraction }
            .prefix(limit)
            .map(\.summary.id)
        guard !recent.isEmpty else { return }
        Task(priority: .utility) { [weak self] in
            for id in recent {
                guard let self, !Task.isCancelled else { return }
                _ = try? await self.prepareEvents(id, priority: .background)
            }
        }
    }

    private var reconciliationEpoch = UUID()

    private func reconcile(with live: [AgentSessionSummary], starting: [UUID: (String?, TaskHandle?)], epoch: UUID) async {
        var changedIDs = Set<UUID>()
        for record in records.values {
            if reconciliationEpoch != epoch { break }
            guard let start = starting[record.summary.id], start.0 == record.sessionID, start.1 == record.task,
                  opening[record.summary.id] == nil else { continue }
            // 前一条会话读盘时，其它会话也可能已打开或换过任务。
            guard let current = records[record.summary.id],
                  current.task == record.task,
                  current.sessionID == record.sessionID else { continue }
            if let session = live.first(where: { $0.sessionID == record.sessionID }) {
                // 切换任务前必须读完旧历史；否则空数组会跳过回放初始化，
                // 随后装入的旧游标便会过滤新任务的全部事件。
                let taskChanged = record.task != session.task
                if taskChanged {
                    do {
                        try await prepareEvents(record.summary.id)
                    } catch {
                        onError?(error)
                        continue
                    }
                    // 读盘期间允许其它操作继续；结果不再属于这次对账就不覆盖。
                    guard reconciliationEpoch == epoch, opening[record.summary.id] == nil,
                          let current = records[record.summary.id],
                          current.task == record.task,
                          current.sessionID == session.sessionID else { continue }
                    records[record.summary.id]?.reopen(as: session.task, ended: session.state.isTerminal)
                    changedIDs.insert(record.summary.id)
                }
                // A task the host reports ended is read to its end too: the
                // reply, and the run's own end, are in the events after this
                // row's cursor when the app was killed in the middle of the turn.
                follow(record.summary.id, task: session.task)
                let wasWorking = records[record.summary.id]?.summary.isWorking
                let wasRun = records[record.summary.id]?.run
                records[record.summary.id]?.reconcileRun(
                    isActive: taskChanged ? true : nil, taskEnded: session.state.isTerminal,
                )
                if records[record.summary.id]?.summary.isWorking != wasWorking
                    || records[record.summary.id]?.run != wasRun
                {
                    changedIDs.insert(record.summary.id)
                }
            } else {
                // 打开请求失败或 session 消失时，仍在途的发送保留忙碌标记。
                let wasWorking = records[record.summary.id]?.summary.isWorking
                let wasRun = records[record.summary.id]?.run
                records[record.summary.id]?.reconcileRun(isActive: false, taskEnded: true)
                if records[record.summary.id]?.summary.isWorking != wasWorking
                    || records[record.summary.id]?.run != wasRun
                {
                    changedIDs.insert(record.summary.id)
                }
            }
        }
        guard !changedIDs.isEmpty else { return }
        for id in changedIDs { persist(id, urgent: true) }
        if isReconciled { onChange?() }
    }

    /// Lists and follows a conversation an agent opened, leaving the
    /// selection where it is.
    private func adopt(_ record: ChatRecord?, initialModelGroupID: String?) {
        guard let record, let task = record.task else { return }
        ModelGroupStore.seed(initialModelGroupID, for: record.summary.id)
        records[record.summary.id] = record
        // A delegated chat starts on the model Settings ▸ Default Models
        // gives it, the one its opener's session was opened with; the
        // composer must show the model that turn ran on.
        if record.summary.relationship == .derived {
            ComposerModelSelection.seedDelegated(for: record.summary.id)
        }
        restoreLineage()
        changed(record.summary.id)
        follow(record.summary.id, task: task)
    }

    /// Whether any conversation is working right now: a turn running, a
    /// message sending, a session opening. What removes the sessions a turn
    /// depends on asks first.
    var hasWorkingConversations: Bool {
        if records.values.contains(where: { $0.summary.isWorking || $0.sending != nil }) {
            return true
        }
        return !opening.isEmpty
    }

    /// Lists and follows a session an `apelin://` link named that had no
    /// row (`ChatLinkTarget`), and returns its row.
    func adoptLinked(_ record: ChatRecord, initialModelGroupID: String?) -> ChatSummary? {
        guard !records.values.contains(where: { $0.sessionID == record.sessionID }) else { return nil }
        adopt(record, initialModelGroupID: initialModelGroupID)
        return records[record.summary.id]?.summary
    }

    /// A conversation to start in `project`: its untouched one, `current`
    /// first, brought to now, or else a new one.
    func newChat(project: String?, preferring current: UUID?) -> ChatSummary {
        let untouched = records.values.filter { $0.summary.projectName == project && isUntouched($0) }
        let reused = untouched.first { $0.summary.id == current }
            ?? untouched.max { $0.summary.lastInteraction < $1.summary.lastInteraction }
        let summary = reused?.summary ?? ChatSummary.untitled(lastInteraction: Date(), projectName: project)
        // A row that was shown and left empty starts as a new chat again: on
        // the model the reader last picked, not the one it was shown with.
        if let reused {
            ModelGroupStore.forget(reused.summary.id)
            WorkflowSettings.forget(reused.summary.id)
            ComposerModelSelection.forget(reused.summary.id)
            AutoAssistantPolicy.forget(reused.summary.id)
        }
        if reused == nil {
            records[summary.id] = ChatRecord(summary: summary)
        }
        records[summary.id]?.summary.lastInteraction = Date()
        changed(summary.id)
        return records[summary.id]?.summary ?? summary
    }

    private(set) var deliveringShares: Set<UUID> = []
    private var deletingShareTargets: Set<UUID> = []

    enum ShareDelivery {
        case delivered(UUID)
        case needsDestination, draftFull, unavailable
    }

    /// 批次在主线程上认领。复制期间设置页不能修改或删除这个批次。
    func deliverShare(_ batch: UUID, retarget: UUID? = nil, chooseTarget: Bool = false) async -> ShareDelivery {
        guard isLoaded, deliveringShares.insert(batch).inserted else { return .unavailable }
        defer { deliveringShares.remove(batch) }
        if let id = retryShareReceipt(batch) {
            await withCheckedContinuation { continuation in saveNow { continuation.resume() } }
            return ShareInbox.pendingDirectory(batch) == nil ? .delivered(id) : .unavailable
        }
        guard let directory = ShareInbox.pendingDirectory(batch), var manifest = try? ShareTransfer.batch(at: directory) else {
            return .unavailable
        }
        if chooseTarget {
            if let retarget, records[retarget] == nil { return .needsDestination }
            manifest.target = retarget
            do { try ShareTransfer.write(manifest, to: directory) }
            catch { return .unavailable }
        }
        let target = manifest.target
        if let target {
            guard shareDestinationExists(target) else { return .needsDestination }
            guard canReceiveShare(target, count: manifest.files.count) else { return .draftFull }
        }
        let pending = ShareInbox.Pending(id: batch, directory: directory, batch: manifest)
        var installedDraft = false
        defer {
            if !installedDraft { discardUnreferencedShareCopies(manifest.files) }
        }
        do {
            let attachments = try await Task.detached { try Self.copyShareAttachments(pending) }.value
            if let target {
                guard shareDestinationExists(target) else { return .needsDestination }
                guard canReceiveShare(target, count: attachments.count) else { return .draftFull }
            }
            guard receiveShare(pending, target: target, attachments: attachments) else { return .unavailable }
            installedDraft = true
            await withCheckedContinuation { continuation in saveNow { continuation.resume() } }
            return ShareInbox.pendingDirectory(batch) == nil ? .delivered(target ?? batch) : .unavailable
        } catch { return .unavailable }
    }

    nonisolated private static func copyShareAttachments(_ pending: ShareInbox.Pending) throws -> [ComposerAttachment] {
        var remaining = Int64(ShareTransfer.bytesLimit)
        return try pending.batch.files.map { file in
            let url = pending.directory.appendingPathComponent(file.id.uuidString)
            guard let size = ShareTransfer.size(of: url), size <= remaining else {
                throw CocoaError(.fileReadCorruptFile)
            }
            remaining -= size
            let name = (file.name as NSString).lastPathComponent
            var attachment = try ComposerAttachmentImport.readAttachment(
                at: url, name: name.isEmpty ? "分享附件" : name,
                origin: .shareInbox(file.id), mimeType: file.mimeType,
            )
            attachment.shareBatch = pending.id
            return attachment
        }
    }

    private func retryShareReceipt(_ batch: UUID) -> UUID? {
        guard let previous = records.first(where: { $0.value.receivedShares?.contains(batch) == true }) else { return nil }
        persist(previous.key, urgent: true)
        return previous.key
    }

    private func shareDestinationExists(_ id: UUID) -> Bool {
        guard !deletingShareTargets.contains(id), let record = records[id] else { return false }
        guard let name = record.summary.projectName else { return true }
        guard let project = DataFolder.app.project(named: name) else { return false }
        return ShareTransfer.isDirectory(project)
    }

    private func canReceiveShare(_ id: UUID, count: Int) -> Bool {
        guard let draft = records[id]?.draft else { return false }
        return draft.attachments.count + count <= ShareTransfer.fileLimit
    }

    private func receiveShare(_ pending: ShareInbox.Pending, target: UUID?, attachments: [ComposerAttachment]) -> Bool {
        guard isLoaded else { return false }
        let batch = pending.id
        let id = target ?? batch
        // 草稿和收据写进同一个会话头，失败重试不会重复追加文字。
        if retryShareReceipt(batch) != nil { return true }
        guard target == nil ? records[id] == nil : records[id] != nil else { return false }
        var draft = records[id]?.draft ?? ComposerDraft()
        guard draft.appendShare(text: pending.batch.text, files: attachments, limit: ShareTransfer.fileLimit) else { return false }
        if records[id] == nil {
            var summary = ChatSummary.untitled(lastInteraction: Date(), projectName: nil)
            summary.id = id
            records[id] = ChatRecord(summary: summary)
        }
        guard var record = records[id] else { return false }
        record.draft = draft
        var receipts = record.receivedShares ?? []
        receipts.insert(batch)
        record.receivedShares = receipts
        records[id] = record
        changed(id)
        onDraftRestored?(id)
        return true
    }

    enum ShareCopy: Hashable {
        case draft(UUID)
        case history(UUID, UUID)
    }

    struct ShareFileEntry {
        let copy: ShareCopy
        let name: String
        let owners: [String]
        let bytes: Int64
        let protected: Bool
    }

    func shareFiles() -> [ShareFileEntry] {
        let canClearHistory = isReconciled && !hasWorkingConversations
        var owners: [UUID: Set<String>] = [:]
        var names: [UUID: String] = [:]
        var sending: Set<UUID> = []
        var history: [ShareFileEntry] = []
        for record in records.values {
            let id = record.summary.id
            let title = record.summary.displayTitle
            for file in record.draft.attachments + (record.sending ?? []).flatMap(\.attachments) {
                guard file.shareBatch != nil, let key = file.storedFile else { continue }
                owners[key, default: []].insert(title)
                names[key] = file.name
            }
            sending.formUnion((record.sending ?? []).flatMap(\.attachments).compactMap(\.storedFile))
            for file in record.sharedFiles ?? [] {
                guard let url = shareHistoryURL(file, in: id), let size = ShareTransfer.size(of: url) else { continue }
                history.append(.init(copy: .history(id, file.id), name: file.name, owners: [title], bytes: size,
                                     protected: !canClearHistory || (historyIsReady(id) && shareHistoryQueued(file, in: id))))
            }
        }
        let drafts = names.compactMap { key, name -> ShareFileEntry? in
            guard let url = shareDraftURL(key), let size = ShareTransfer.size(of: url) else { return nil }
            return .init(copy: .draft(key), name: name, owners: (owners[key] ?? []).sorted(), bytes: size,
                         protected: sending.contains(key))
        }
        return (drafts + history).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func shareDraftURL(_ key: UUID) -> URL? {
        let folder = DataFolder.app
        let storage = ComposerAttachment.storage
        let chats = storage.deletingLastPathComponent()
        let url = storage.appendingPathComponent(key.uuidString)
        guard ShareTransfer.isDirectory(chats), ShareTransfer.isDirectory(storage),
              let dataRoot = CanonicalPath.resolve(folder.root.path),
              CanonicalPath.resolve(storage.path) == dataRoot + "/Chats/AttachmentFiles",
              CanonicalPath.resolve(url.path) == dataRoot + "/Chats/AttachmentFiles/" + key.uuidString,
              ShareTransfer.size(of: url) != nil else { return nil }
        return url
    }

    private func shareHistoryURL(_ file: SharedHistoryFile, in id: UUID) -> URL? {
        guard let summary = records[id]?.summary else { return nil }
        return file.localURL(in: summary, folder: .app)
    }

    private func shareHistoryQueued(_ file: SharedHistoryFile, in id: UUID) -> Bool {
        guard historyIsReady(id), let events = records[id]?.events else { return true }
        guard let queue = events.last(where: { $0.kind == "pendingQueue" }) else { return false }
        guard case let .array(messages)? = queue.payload?["messages"] else { return true }
        return messages.contains { message in
            guard let value = message["attachments"] else { return false }
            guard case let .array(items) = value else { return true }
            return items.contains { item in
                guard let path = item["path"]?.stringValue else { return true }
                return path == file.path
            }
        }
    }

    func deletePendingShare(_ id: UUID) throws {
        guard !deliveringShares.contains(id),
              !records.values.contains(where: { $0.receivedShares?.contains(id) == true }) else {
            throw ApelinError(.badRequest, "这批分享正在投递或保存。")
        }
        guard let directory = ShareInbox.pendingDirectory(id) else { return }
        let manifest = try? ShareTransfer.batch(at: directory)
        try ShareInbox.removeBatch(id)
        if let manifest { discardUnreferencedShareCopies(manifest.files) }
    }

    private func discardUnreferencedShareCopies(_ files: [ShareTransfer.File]) {
        for file in files where !records.values.contains(where: {
            ([$0.draft] + ($0.sending ?? [])).flatMap(\.attachments).contains { $0.storedFile == file.id }
        }) {
            if let copy = shareDraftURL(file.id) { try? FileManager.default.removeItem(at: copy) }
        }
    }

    func deleteShareCopy(_ copy: ShareCopy) async throws {
        switch copy {
        case let .draft(key):
            guard let url = shareDraftURL(key) else { return }
            let owners = records.keys.filter { id in
                records[id]?.draft.attachments.contains { $0.storedFile == key && $0.shareBatch != nil } == true
            }
            guard !owners.isEmpty else { return }
            guard !records.values.contains(where: {
                ($0.sending ?? []).flatMap(\.attachments).contains { $0.storedFile == key }
            }) else { throw ApelinError(.badRequest, "附件正在发送。") }
            var removed: [UUID: [ComposerAttachment]] = [:]
            for id in owners {
                removed[id] = records[id]?.draft.attachments.filter { $0.storedFile == key }
                records[id]?.draft.attachments.removeAll { $0.storedFile == key }
                changed(id)
                onDraftRestored?(id)
            }
            await withCheckedContinuation { continuation in saveNow { continuation.resume() } }
            guard owners.allSatisfy({ !unsaved.contains($0) }) else {
                for (id, attachments) in removed where unsaved.contains(id) {
                    guard var draft = records[id]?.draft, !draft.attachments.contains(where: { $0.storedFile == key }) else { continue }
                    draft.attachments += attachments
                    records[id]?.draft = draft
                    changed(id)
                    onDraftRestored?(id)
                }
                throw ApelinError(.badRequest, "草稿未能保存；磁盘上的附件副本未删除。")
            }
            // 回调可能在等待保存时恢复了同一个附件；有任何引用就保留。
            guard !records.values.contains(where: {
                ([$0.draft] + ($0.sending ?? [])).flatMap(\.attachments).contains { $0.storedFile == key }
            }) else { throw ApelinError(.badRequest, "附件仍被草稿或待发送消息使用。") }
            if shareDraftURL(key) == url { try FileManager.default.removeItem(at: url) }
        case let .history(id, key):
            try await prepareEvents(id, priority: .background)
            guard let file = records[id]?.sharedFiles?.first(where: { $0.id == key }),
                  let url = shareHistoryURL(file, in: id), let path = CanonicalPath.resolve(url.path) else { return }
            guard isReconciled, !hasWorkingConversations, !shareHistoryQueued(file, in: id) else {
                throw ApelinError(.badRequest, "正在运行、排队或尚未读取的会话不能清理历史附件。")
            }
            try FileManager.default.removeItem(at: url)
            var cachedKeys = Set<UUID>([file.draftFile])
            if let cached = attachmentCache.removeValue(forKey: path) {
                attachmentBytes -= cached.byteCount
                if let key = cached.storedFile { cachedKeys.insert(key) }
            }
            attachmentOrder.removeAll { $0 == path }
            resetDisplayFiles()
            transcripts = ChatTranscriptCache()
            records[id]?.sharedFiles?.removeAll { $0.id == key }
            changed(id)
            for cached in cachedKeys where !records.values.contains(where: {
                ([$0.draft] + ($0.sending ?? [])).flatMap(\.attachments).contains { $0.storedFile == cached }
            }) {
                if let local = shareDraftURL(cached) { try? FileManager.default.removeItem(at: local) }
            }
        }
    }

    private var publishedShareDestinations: [ShareTransfer.Destination]?

    func publishShareDestinations() {
        let list = summaries.filter { !deletingShareTargets.contains($0.id) }
            .sorted { $0.lastInteraction > $1.lastInteraction }
            .map {
                ShareTransfer.Destination(id: $0.id, title: String($0.displayTitle.prefix(160)),
                                          project: $0.projectName.map { String($0.prefix(160)) })
            }
        guard list != publishedShareDestinations else { return }
        do {
            try ShareTransfer.writeDestinations(list)
            publishedShareDestinations = list
        } catch {
            // 不缓存失败的发布；下次前台仍会尝试更新快照。
        }
    }

    /// Nothing sent, typed or attached, no session opening, not pinned and
    /// not named: a row that holds nothing but its place.
    private func isUntouched(_ record: ChatRecord) -> Bool {
        // A chat with a history is never untouched, whether its events are in
        // memory or still on disk: the count is known before the events load.
        return (eventCounts[record.summary.id] ?? record.events.count) == 0 &&
            record.sessionID == nil && record.task == nil && opening[record.summary.id] == nil &&
            record.sending == nil && record.draft.text.isEmpty && record.draft.attachments.isEmpty &&
            !record.summary.isPinned && record.summary.isNamedByReader != true
    }

    func saveDraft(_ draft: ComposerDraft, for id: UUID) {
        records[id]?.draft = draft
        persist(id)
    }

    @objc dynamic func togglePin(_ id: UUID) {
        records[id]?.summary.isPinned.toggle()
        changed(id)
    }

    /// `name` as the conversation's title from now on: the agent's titles
    /// no longer replace it (`ChatSummary.rename(to:)`).
    @objc dynamic func rename(_ id: UUID, to name: String) {
        if let chat = records[id]?.summary, chat.relationship == .branch,
           let parentID = chat.parentChatID, let parent = records[parentID]?.summary,
           parent.projectName == chat.projectName { return }
        guard records[id]?.summary.rename(to: name) == true else { return }
        changed(id)
        synchronizeNoticeTitles()
    }

    /// 分支仅投影标题，不改其落盘的创建时名称或继承关系。
    private func noticeTitleTargets() -> [UUID: NoticeTitleTarget] {
        var result: [UUID: NoticeTitleTarget] = [:]
        for summary in summaries where summary.isNamedByReader == true || summary.relationship == .branch {
            guard let record = records[summary.id], let sessionID = record.sessionID,
                  !summary.isUntitled else { continue }
            result[summary.id] = NoticeTitleTarget(sessionID: sessionID, task: record.task, title: summary.title)
        }
        return result
    }

    /// 仅发送封闭展示操作。失败不清除期望，下次前台／正常轮询会从持久化摘要重试。
    @objc dynamic private func synchronizeNoticeTitles() {
        for (id, target) in noticeTitleTargets() {
            guard noticeTitleUpdates[id] == nil, noticeTitlesConfirmed[id] != target else { continue }
            // 新意图一旦在途，旧确认就不再可靠：B 请求失联后又改回 A，
            // 不能拿曾经确认过 A 的缓存跳过屏障，否则迟到的 B 仍可能生效。
            noticeTitlesConfirmed[id] = nil
            noticeTitleUpdates[id] = Task { [weak self] in
                guard let self else { return }
                defer { self.noticeTitleUpdates[id] = nil }
                do {
                    let title = try await ChatNoticeTitleSync.synchronize(sessionID: target.sessionID, desired: { [weak self] in
                        guard let current = self?.noticeTitleTargets()[id],
                              current.sessionID == target.sessionID, current.task == target.task else { return nil }
                        return current.title
                    }, send: { try await ApelinService.app.agentSetTitle($0) })
                    if let title, let current = self.noticeTitleTargets()[id],
                       current.sessionID == target.sessionID, current.task == target.task, current.title == title {
                        self.noticeTitlesConfirmed[id] = current
                    }
                } catch {
                    // 不重开、不重发 prompt，也不把失联当作成功。
                }
            }
        }
    }

    func delete(_ id: UUID) async throws {
        guard deletingShareTargets.insert(id).inserted else { throw ApelinError(.conflict, "会话正在删除。") }
        defer { deletingShareTargets.remove(id) }
        let session = records[id]?.sessionID
        try await closeSession(id)
        let isTemporary = records[id].map { $0.summary.projectName == nil } ?? false
        try await removeRecord(id)
        onChange?()
        // its banners would open a conversation that is no longer there
        ConversationNotices.shared.withdraw(session: session)
        // a temporary conversation's working folder, its files with it, once
        // the row is gone: a file it cannot remove leaves the folder behind,
        // never a row Delete can no longer take away
        if isTemporary {
            let folder = DataFolder.app
            try? await Task.detached { try folder.removeTemporaryFolder(of: id) }.value
        }
    }

    func deleteProject(_ name: String) async throws {
        let ids = records.values.filter { $0.summary.projectName == name }.map(\.summary.id)
        guard deletingShareTargets.isDisjoint(with: ids) else { throw ApelinError(.conflict, "会话正在删除。") }
        deletingShareTargets.formUnion(ids)
        defer { deletingShareTargets.subtract(ids) }
        for id in ids {
            ConversationNotices.shared.withdraw(session: records[id]?.sessionID)
            try await closeSession(id)
        }
        let folder = DataFolder.app
        try await Task.detached { try folder.removeProject(named: name) }.value
        // The project's own instructions go with it.
        Preferences.PromptInjection.removeProjectText(name)
        defer { onChange?() }
        for id in ids {
            try await removeRecord(id)
        }
    }

    /// Takes away the conversations of every project whose folder has gone
    /// from `Projects/` (`DeletedProjects`), as `deleteProject` takes them
    /// once it has removed the folder itself. Answers the projects gone.
    @discardableResult
    func forgetDeletedProjects() async -> Set<String> {
        guard isLoaded else { return [] }
        let currentSummaries = summaries
        let gone = await Task.detached(priority: .utility) {
            DeletedProjects.gone(from: currentSummaries, in: .app)
        }.value
        guard !gone.conversations.isEmpty else { return [] }
        for name in gone.projects {
            Preferences.PromptInjection.removeProjectText(name)
        }
        await forget(gone)
        onChange?()
        return gone.projects
    }

    /// Their banners withdrawn, any session the host left open closed —
    /// an agent's deletion closed its own, so nothing waits on the host
    /// here —, and their histories removed; a history that cannot be
    /// removed is tried again with the next change.
    private func forget(_ gone: DeletedProjects.Gone) async {
        for id in gone.conversations {
            let session = records[id]?.sessionID
            ConversationNotices.shared.withdraw(session: session)
            if let session {
                Task { try? await ApelinService.app.agentClose(sessionID: session, deleted: true) }
            }
            try? await removeRecord(id)
        }
    }

    private func closeSession(_ id: UUID) async throws {
        stopContinuations[id] = nil
        // A send may still be opening the session when Delete is tapped.
        var sessionID = records[id]?.sessionID
        if let pending = opening[id], let opened = try? await pending.value {
            sessionID = opened.sessionID
        }
        guard let sessionID else { return }
        do { try await ApelinService.app.agentClose(sessionID: sessionID, deleted: true) }
        catch let error as ApelinError where error.code == .notFound {
            // A finished session or one lost with the host is already closed.
        }
    }

    private func removeRecord(_ id: UUID) async throws {
        // Keep the in-memory row on disk failure, so Delete can be retried.
        eventLoads[id]?.task.cancel()
        eventLoads[id] = nil
        try await store.remove(id)
        // its agent's journal goes with its history, as its banners do
        if let session = records[id]?.sessionID {
            let journals = AppJournal.agentDirectory
            Task.detached { JournalFiles.removeConversation(session, in: journals) }
        }
        readerTasks[id] = nil
        readerTokens[id] = nil
        readers.removeValue(forKey: id)?.cancel()
        manualCompactions.removeValue(forKey: id)?.task?.cancel()
        composerTransitions[id] = nil
        endCompaction(id, with: .failure(CancellationError()))
        noticeTitleUpdates.removeValue(forKey: id)?.cancel()
        noticeTitlesConfirmed[id] = nil
        savesDeferred.removeValue(forKey: id)?.cancel()
        savedAt[id] = nil
        unloadedEvents.remove(id)
        eventCounts.removeValue(forKey: id)
        indexEntries.removeValue(forKey: id)
        previewCache.removeValue(forKey: id)
        widgetCache.removeValue(forKey: id)
        expiredCards[id] = nil
        ModelGroupStore.forget(id)
        WorkflowSettings.forget(id)
        records.removeValue(forKey: id)
        transcripts.remove(id)
        historyIndices[id] = nil
        if liveFiles.chat == id { liveFiles.reset() }
        if earlierFiles.chat == id || readingPage?.chat == id { releaseHistoryPage() }
        autoRecovered.remove(id)
    }

    /// 当前页面可以抢占同会话的预读；只有仍持有令牌的读取结果才会安装。
    /// 页面取消只结束等待，不取消独立读取；高优先级页面会显式取消预读并以新令牌重启。
    private enum EventLoadPriority: Sendable, Equatable {
        case background
        case interactive

        var taskPriority: TaskPriority {
            switch self {
            case .background: .utility
            case .interactive: .userInitiated
            }
        }
    }

    private struct EventLoad {
        let token: UUID
        let priority: EventLoadPriority
        let task: Task<[TaskEvent], Error>
    }

    /// 同一会话的显示与后台跟随共享一次磁盘读取；交互读取可替换低优先级预读。
    private var eventLoads: [UUID: EventLoad] = [:]

    private func prepareEvents(_ id: UUID, priority: EventLoadPriority = .interactive) async throws {
        guard records[id] != nil else { throw CocoaError(.fileReadNoSuchFile) }
        guard unloadedEvents.contains(id) else { return }
        let load: EventLoad
        if let existing = eventLoads[id] {
            if priority == .background || existing.priority == .interactive {
                load = existing
            } else {
                existing.task.cancel()
                load = startEventLoad(id, priority: .interactive)
            }
        } else {
            load = startEventLoad(id, priority: priority)
        }
        _ = try await load.task.value
    }

    /// Page cancellation only stops its waiter; the independent load continues
    /// and installs its result. A higher-priority page explicitly cancels a
    /// speculative read and starts one replacement under a new token.
    private func startEventLoad(_ id: UUID, priority: EventLoadPriority = .interactive) -> EventLoad {
        let folder = DataFolder.app.root.appendingPathComponent("Chats")
        let token = UUID()
        let taskPriority = priority.taskPriority
        let decodeParallelism = priority == .interactive ? 2 : 1
        // 只捕获头部，避免后台读取期间持有所有会话的事件和草稿。
        let head = records[id].map { ChatRecord(summary: $0.summary, run: $0.run) }
        let senders = records.values.map { ($0.sessionID, $0.summary) }
        let task = Task { [weak self] () throws -> [TaskEvent] in
            defer {
                if self?.eventLoads[id]?.token == token { self?.eventLoads[id] = nil }
            }
            let reader = Task.detached(priority: taskPriority) {
                let events = try ChatEventsFile.read(id, in: folder, parallelism: decodeParallelism)
                var index = ChatHistory.Index()
                index.extend(events)
                try Task.checkCancellation()
                var prepared = ChatTranscriptCache()
                if var record = head, !events.isEmpty {
                    record.events = events
                    // 协作消息才需要投影标题。主线程接管时仍会检查改名与运行状态。
                    var titles: [String: String]?
                    _ = prepared.transcript(
                        of: record, from: index.offsets(for: index.latest()).lowerBound,
                        history: index, now: Date(), isFollowed: { _ in false },
                        conversationTitle: { session in
                            if titles == nil { titles = ChatRuntime.senderTitles(senders) }
                            return titles?[session]
                        }, attachment: { _ in nil }
                    )
                }
                try Task.checkCancellation()
                return (events, index, prepared)
            }
            let (events, index, prepared) = try await withTaskCancellationHandler {
                try await reader.value
            } onCancel: {
                reader.cancel()
            }
            try Task.checkCancellation()
            await self?.installEvents(events, index: index, prepared: prepared, for: id, token: token)
            return events
        }
        let load = EventLoad(token: token, priority: priority, task: task)
        eventLoads[id] = load
        return load
    }

    /// 把读到的事件装进 `id`：内存里的记录、条数，以及磁盘上真实的条数。
    /// 只接受仍持有当前加载令牌的结果，旧的已取消预读不能覆盖新读取。
    private func installEvents(_ events: [TaskEvent], index: ChatHistory.Index, prepared: ChatTranscriptCache,
                               for id: UUID, token: UUID) async {
        guard eventLoads[id]?.token == token else { return }
        let installing = unloadedEvents.contains(id) && records[id] != nil
        if installing {
            transcripts.stage(prepared, for: id)
            historyIndices[id] = index
            records[id]?.events = events
            eventCounts[id] = events.count
            unloadedEvents.remove(id)
        }
        // 文件里到底有多少条，只有读过的这一处知道：启动时用的是头里记的
        // 数，头落后于文件时下一次保存就会从头里那个数往后追加，把文件里
        // 已有的行再写一遍（这正是历史长成好几份的原因）。
        await store.note(eventsOnDisk: id, count: events.count)
        // 启动时那次预读（`sending != nil` 的会话）还在装载列表，页面无从重画。
        if installing, isLoaded { onChange?() }
    }

    /// 尚未准备好的页面不在绘制回调里同步读取历史；加载由 loadHistory/follow 完成。
    func historyIsReady(_ id: UUID) -> Bool { !unloadedEvents.contains(id) }

    /// The conversation's events, read from disk the first time something needs
    /// them: opening it, following it, or paging through its history. A chat
    /// whose events cannot be read stays unloaded and keeps the count its head
    /// gave, so nothing takes it for a chat with no history.
    @discardableResult
    func loadEvents(_ id: UUID) -> [TaskEvent] {
        guard unloadedEvents.contains(id) else { return records[id]?.events ?? [] }
        let folder = DataFolder.app.root.appendingPathComponent("Chats")
        guard let events = try? ChatEventsFile.read(id, in: folder) else {
            return records[id]?.events ?? []
        }
        records[id]?.events = events
        var index = ChatHistory.Index()
        index.extend(events)
        historyIndices[id] = index
        eventCounts[id] = events.count
        unloadedEvents.remove(id)
        // 同上：真读到了多少条，就告诉存储多少条，别让头里的旧数决定下一次
        // 从哪里往后追加。
        Task { [store] in await store.note(eventsOnDisk: id, count: events.count) }
        return events
    }

    /// The conversation's rows, brought up to date only when its events, the
    /// messages it is sending, a sender's title or the turn's quiet changed
    /// (`ChatTranscriptCache`).
    func transcript(_ id: UUID) -> ChatTranscript {
        guard records[id] != nil, historyIsReady(id) else {
            return ChatTranscript(events: []) { _ in nil }
        }
        var record = records[id]!
        let waiting = manualCompactions[id]?.task == nil ? nil : record.sending
        if waiting != nil { record.sending = nil }
        let history = historyIndex(id)
        var result = transcripts.transcript(
            of: record,
            from: history.offsets(for: history.latest()).lowerBound,
            history: history,
            now: Date(),
            isFollowed: { readers[$0] != nil },
            conversationTitle: { title(ofSession: $0) },
        ) { _ in nil }
        if let expired = expiredCards[id], expired.task == record.task {
            let ids = result.approvalIDs
            result.messages.removeAll { row in
                row.role.needsApproval && ids[row.id].map { expired.ids.contains($0) } == true
            }
        }
        if let waiting { result.appendSending(waiting, queuedOnly: true) }
        return result
    }

    func resetDisplayFiles() {
        liveFiles.reset()
        releaseHistoryPage()
    }

    func releaseHistoryPage() {
        earlierFiles.reset()
        readingPage = nil
    }

    /// 只有实际展示列表时才加载附件。状态检查、静默计时、审批均用原始转录。
    func displayTranscript(_ id: UUID) -> ChatTranscript {
        var result = transcript(id)
        guard historyIsReady(id), records[id] != nil else { return result }
        if result.pendingMessages.isEmpty {
            result.messages = displayRows(result.messages, in: id, page: liveFiles)
            return result
        }
        let rows = result.messages + result.pendingMessages
        let display = displayRows(rows, in: id, page: liveFiles)
        result.pendingMessages = Array(display.dropFirst(result.messages.count))
        result.messages = Array(display.prefix(result.messages.count))
        return result
    }

    private func displayRows(_ rows: [ChatMessage], in id: UUID, page: DisplayFiles) -> [ChatMessage] {
        if page.chat != id {
            page.reset()
            page.chat = id
        }
        let count = records[id]?.events.count ?? 0
        var requested: Set<FileRequest> = []
        var links: Set<UUID> = []
        var result = rows
        var deliveredByReply: [UUID: Set<String>] = [:]
        for delivery in rows where delivery.isGeneratedFiles {
            let loaded = Set(delivery.historyFiles.compactMap { item in
                page.files[FileRequest(item: item, inline: false)] == nil ? nil : item.path
            })
            for reply in delivery.deliveryReplyIDs { deliveredByReply[reply, default: []].formUnion(loaded) }
        }
        for (index, row) in rows.enumerated() {
            if !row.historyFiles.isEmpty {
                var loadedParts = 0
                let files = ComposerAttachment.merging(row.historyFiles) { item -> ComposerAttachment? in
                    let request = FileRequest(item: item, inline: false)
                    requested.insert(request)
                    guard let file = page.files[request] else { return nil }
                    loadedParts += 1
                    result[index].previewPaths[file.id] = item.path
                    return file
                }
                let existing = Set(result[index].attachments.map(\.id))
                result[index].attachments += files.filter { !existing.contains($0.id) }
                if loadedParts == row.historyFiles.count { result[index].historyFiles = [] }
            }
            guard row.isReply, !row.text.isEmpty else { continue }
            links.insert(row.id)
            if page.links[row.id]?.text != row.text {
                let references = row.text.contains("](") ? ChatInlineFiles.imageReferences(in: row.text) : []
                page.links[row.id] = (row.text, references)
            }
            guard let references = page.links[row.id]?.references, !references.isEmpty else { continue }
            // 交付区出现且文件读取成功才收起对应正文链接；运行中不回落到内联附件。
            let delivered = deliveredByReply[row.id] ?? []
            let taken = references.filter { delivered.contains($0.path) }.map(\.range)
            if !taken.isEmpty {
                result[index].originalReply = row.text
                result[index].text = ChatInlineFiles.removingImageReferences(row.text, ranges: taken)
            }
        }
        page.links = page.links.filter { links.contains($0.key) }
        if requested != page.requested {
            page.requested = requested
            page.files = page.files.filter { requested.contains($0.key) }
            page.failedAt = page.failedAt.filter { requested.contains($0.key) }
        }
        guard page.task == nil else { return result }
        let missing = requested.filter { page.files[$0] == nil && page.failedAt[$0] != count }
        if !missing.isEmpty { loadDisplayFiles(missing, in: id, count: count, page: page) }
        return result
    }

    /// 每个窗口只排一个任务。切换会话后旧任务既不写缓存，也不刷新列表。
    private func loadDisplayFiles(_ requests: Set<FileRequest>, in id: UUID, count: Int, page: DisplayFiles) {
        let root = attachmentRoot(id)
        let token = page.token
        let cached = attachmentCache
        let budget = 50 * 1024 * 1024 - page.files.reduce(0) { total, entry in
            total + (entry.key.inline ? entry.value.byteCount : 0)
        }
        let reader = Task.detached(priority: .userInitiated) { () -> [FileRequest: (String, ComposerAttachment)] in
            var loaded: [FileRequest: (String, ComposerAttachment)] = [:]
            var remaining = budget
            for request in requests {
                guard !Task.isCancelled else { break }
                let item = request.item
                guard let path = ChatRuntime.verifiedPath(item, root: root) else { continue }
                let url = URL(fileURLWithPath: path)
                if item.video?.time != nil {
                    if let frame = cached[path] ?? ChatRuntime.videoFrame(item, at: url) { loaded[request] = (path, frame) }
                } else if request.inline {
                    let limit = min(50 * 1024 * 1024, remaining)
                    guard limit > 0, let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                          values.isRegularFile == true, let size = values.fileSize, size <= limit,
                          let handle = try? FileHandle(forReadingFrom: url) else { continue }
                    defer { try? handle.close() }
                    guard let data = try? handle.read(upToCount: limit + 1), data.count == size else { continue }
                    remaining -= data.count
                    loaded[request] = (path, ComposerAttachment(name: item.name, data: data,
                        isImage: ChatInlineFiles.isImagePath(item.path)))
                } else if let file = cached[path] ?? (try? ComposerAttachmentImport.readAttachment(
                    at: url, name: item.name, origin: .history, mimeType: item.mimeType
                )) {
                    loaded[request] = (path, file)
                }
            }
            return loaded
        }
        page.task = Task { [weak self, weak page] in
            let loaded = await withTaskCancellationHandler {
                await reader.value
            } onCancel: {
                reader.cancel()
            }
            guard !Task.isCancelled, let self, let page, page.token == token,
                  page.chat == id, records[id] != nil else { return }
            page.task = nil
            for request in requests where page.requested.contains(request) {
                guard let (path, file) = loaded[request] else {
                    page.failedAt[request] = count
                    continue
                }
                page.files[request] = request.inline ? file : keepAttachment(attachmentCache[path] ?? file, at: path)
            }
            if !loaded.isEmpty || page.requested.contains(where: { page.files[$0] == nil && page.failedAt[$0] != records[id]?.events.count }) {
                onDisplayFilesChanged?(id)
            }
        }
    }

    private var historyIndices: [UUID: ChatHistory.Index] = [:]

    /// 新建会话、补回的终止事件也走同一入口。只有增量部分需要重新扫描。
    func historyIndex(_ id: UUID) -> ChatHistory.Index {
        guard historyIsReady(id), let events = records[id]?.events else { return .init() }
        if historyIndices[id]?.count != events.count {
            historyIndices[id, default: .init()].extend(events)
        }
        return historyIndices[id] ?? .init()
    }

    /// 后台首屏和滑轨远跳共用同一种协作标题快照，只在遇到协作消息时生成。
    nonisolated private static func senderTitles(_ senders: [(String?, ChatSummary)]) -> [String: String] {
        let summaries = ChatLineage.projected(senders.map { $0.1 })
        var names: [String: String] = [:]
        for (sender, summary) in zip(senders, summaries) {
            if let key = sender.0, names[key] == nil { names[key] = summary.displayTitle }
        }
        return names
    }

    private struct ReadingPage: Sendable {
        let chat: UUID
        let range: Range<Int>
        let revision: Int
        let titles: [String: String?]
        let messages: [ChatMessage]
    }
    private var readingPage: ReadingPage?

    nonisolated private static func foldPage(_ id: UUID, window: Range<Int>, index: ChatHistory.Index,
                                            events: [TaskEvent], title: (String) -> String?) -> ReadingPage {
        var titles: [String: String?] = [:]
        let rows = index.page(window, in: events, conversationTitle: { session in
            let value = title(session)
            titles.updateValue(value, forKey: session)
            return value
        }, attachment: { _ in nil })
        return ReadingPage(chat: id, range: index.offsets(for: window), revision: index.revision,
                           titles: titles, messages: rows)
    }

    /// 与首屏共享完整历史的读取，不使用预览的临时行号，也不为搜索读取任何附件。
    func searchHistory(_ id: UUID, query: String, reusing previous: ChatSearchResults?) async throws -> ChatSearchResults? {
        try await prepareEvents(id)
        try Task.checkCancellation()
        guard historyIsReady(id), let events = records[id]?.events else { return nil }
        let index = historyIndex(id)
        let live = transcript(id).messages
        let worker = Task.detached(priority: .userInitiated) { () -> ChatSearchResults? in
            guard !Task.isCancelled else { return nil }
            if let previous, previous.revision == index.revision, previous.turnCount == index.turnCount,
               previous.eventCount <= index.count {
                return previous.replacingTail(live, index: index, query: query)
            }
            return ChatSearchResults.scan(query, index: index, events: events, live: live)
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        return result
    }

    /// 松手才计算未显示的旧页。期间实时尾页可以追加，编辑或回退则按原消息 ID 重新定位。
    func prepareRulerJump(in id: UUID, to target: UUID) async -> Bool {
        // 连续发生回退或改名时最多重算一次，避免反复占满后台队列。
        for _ in 0 ..< 2 {
            guard !Task.isCancelled else { return false }
            let index = historyIndex(id)
            guard let window = index.window(around: target), let events = records[id]?.events else { return false }
            if window == index.latest() { return true }
            let senders = records.values.map { ($0.sessionID, $0.summary) }
            let worker = Task.detached(priority: .userInitiated) { () -> ReadingPage? in
                guard !Task.isCancelled else { return nil }
                var names: [String: String]?
                return ChatRuntime.foldPage(id, window: window, index: index, events: events) { session in
                    if names == nil { names = ChatRuntime.senderTitles(senders) }
                    return names?[session]
                }
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let page = result else { return false }
            let current = historyIndex(id)
            guard current.window(around: target) == window,
                  current.revision == page.revision, current.offsets(for: window) == page.range,
                  page.titles.allSatisfy({ title(ofSession: $0.key) == $0.value }) else { continue }
            earlierFiles.reset()
            readingPage = page
            return true
        }
        return false
    }

    /// 只保存一个独立的历史页。实时事件继续追加到原转录，旧页仅在范围、
    /// 编辑、回退或发送者标题变化时重折叠。
    func historyRows(_ id: UUID, window: Range<Int>) -> [ChatMessage] {
        let index = historyIndex(id)
        guard let record = records[id], !window.isEmpty, window.lowerBound >= 0,
              window.upperBound <= index.turnCount else { return [] }
        let range = index.offsets(for: window)
        if let page = readingPage, page.chat == id, page.range == range, page.revision == index.revision,
           page.titles.allSatisfy({ title(ofSession: $0.key) == $0.value }) {
            return displayRows(page.messages, in: id, page: earlierFiles)
        }
        if readingPage?.chat != id || readingPage?.range != range { earlierFiles.reset() }
        let page = Self.foldPage(id, window: window, index: index, events: record.events) { title(ofSession: $0) }
        readingPage = page
        return displayRows(page.messages, in: id, page: earlierFiles)
    }

    /// The title of the conversation `sessionID` is, which names a message
    /// its agent sent, and its journal in Settings ▸ Logs.
    @objc dynamic func title(ofSession sessionID: String) -> String? {
        guard let id = records.values.first(where: { $0.sessionID == sessionID })?.summary.id else { return nil }
        return summary(id)?.displayTitle
    }

    // 只读上限内的 JPEG 帧；视频文件本身沿用文件缓存与硬链接。
    nonisolated private static func videoFrame(_ item: AgentAttachment, at url: URL) -> ComposerAttachment? {
        let limit = 4 * 1024 * 1024
        guard item.mimeType.hasPrefix("image/"), let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else { return nil }
        return ComposerAttachment(name: item.name, data: data, isImage: true)
    }

    /// A message's attachment, read from its file once and kept. One that
    /// cannot be read is tried again with the conversation's next change.
    private func attachment(_ item: AgentAttachment, in id: UUID) -> ComposerAttachment? {
        guard let path = attachmentPath(item, in: id) else { return nil }
        if let cached = attachmentCache[path] {
            touchAttachment(path)
            return cached
        }
        if item.video?.time != nil {
            return Self.videoFrame(item, at: URL(fileURLWithPath: path)).map { keepAttachment($0, at: path) }
        }
        guard let file = try? ComposerAttachmentImport.readAttachment(
            at: URL(fileURLWithPath: path),
            name: item.name,
            origin: .history,
            mimeType: item.mimeType,
        ) else { return nil }
        return keepAttachment(file, at: path)
    }

    /// Keeps `file` as the attachment at `path`, the most recently asked for,
    /// letting the oldest ones go once their bytes pass the cap. The one just
    /// asked for stays even if it alone is over it.
    private func keepAttachment(_ file: ComposerAttachment, at path: String) -> ComposerAttachment {
        let previous = attachmentCache.updateValue(file, forKey: path)
        attachmentBytes += file.byteCount - (previous?.byteCount ?? 0)
        touchAttachment(path)
        while (attachmentBytes > Self.attachmentCacheBytes && attachmentOrder.count > 1) || attachmentOrder.count > 256 {
            let oldest = attachmentOrder.removeFirst()
            if let dropped = attachmentCache.removeValue(forKey: oldest) {
                attachmentBytes -= dropped.byteCount
            }
        }
        return file
    }

    private func touchAttachment(_ path: String) {
        guard attachmentOrder.last != path else { return }
        attachmentOrder.removeAll { $0 == path }
        attachmentOrder.append(path)
    }

    /// Where a message's attachment is: by its canonical path, inside the
    /// conversation's project or temporary folder.
    private func attachmentPath(_ item: AgentAttachment, in id: UUID) -> String? {
        Self.verifiedPath(item, root: attachmentRoot(id))
    }

    private func attachmentRoot(_ id: UUID) -> URL {
        if let name = records[id]?.summary.projectName, let project = DataFolder.app.project(named: name) {
            return project
        }
        return DataFolder.app.root.appendingPathComponent("Temporary/" + id.uuidString)
    }

    nonisolated private static func verifiedPath(_ item: AgentAttachment, root: URL) -> String? {
        guard !CanonicalPath.containsNUL(item.path) else { return nil }
        let url = root.appendingPathComponent(item.path)
        guard let rootPath = CanonicalPath.resolve(root.path),
              let path = CanonicalPath.resolve(url.path), CanonicalPath.isCanonical(path, inside: rootPath)
        else { return nil }
        return path
    }

    /// Shows `draft` at once as `id`'s next message, under the draft's id,
    /// which the host's `prompt` or `queued` event echoes; that event's row
    /// takes its place. The returned task sends it: when the send fails, the
    /// message is taken out again and the draft put back in an empty
    /// composer before the task throws.
    func workflowStatus(_ id: UUID) -> WorkflowStatus? {
        guard let json = records[id]?.events.last(where: { $0.kind == "workflowStatus" })?.payload?["value"]?.stringValue else { return nil }
        return try? JSONDecoder().decode(WorkflowStatus.self, from: Data(json.utf8))
    }

    func submit(_ draft: ComposerDraft, to id: UUID, workflow action: WorkflowRequest? = nil) -> Task<Void, Error> {
        guard records[id] != nil else { return Task {} }
        func freeze(_ model: WorkflowModel) -> WorkflowModel {
            var member = model
            member.parameters = ModelParameters.values(for: model.provider, storeID: model.accountID, model: model.model).wire
            return member
        }
        // 审批和重试必须沿用原修订中的参数，只有新启动或明确更换模型时才重读。
        let workflow = action.map { request in
            var snapshot = request
            if request.action == .start || request.changeModels == true {
                snapshot.design = freeze(request.design)
                snapshot.implementation = freeze(request.implementation)
                snapshot.review = freeze(request.review)
            }
            return snapshot
        }
        let group = workflow == nil ? ModelGroupStore.snapshot(ModelGroupStore.selected(for: id)) : nil
        let routed = workflow != nil || group != nil
        if routed {
            stallWatchdogs.removeValue(forKey: id)?.cancel()
        }
        // 新的一轮消息：允许这个会话再次自动恢复。
        if composerTransitions[id]?.phase != .stopping { composerTransitions[id] = nil }
        autoRecovered.remove(id)
        autoSwitchAttempts[id] = routed ? Self.maxAutoSwitches : nil
        autoRetriesBeforeSwitch[id] = nil
        let selection = ComposerModelSelection.selection(for: id)
        // 本轮初始模型已随这条消息发出，算「已试过」：它若失败要切走，
        // 就不能在下次选择时被当成新候选切回来（A→B→A 来回切）。
        autoSwitchTried[id] = selection.map { [Self.candidateKey($0)] } ?? []
        records[id]?.submit(draft)
        records[id]?.summary.isWorking = true
        let pending = PendingSend(chat: id, draft: draft.id)
        pendingSends.append(pending)
        changed(id)
        // 手动任务结束后再读取模型，避免“压缩并切换”期间排队的草稿用回旧模型。
        let compaction = manualCompactions[id]?.task
        let predecessor = delayedDeliveries[id]?.task ?? compaction
        // 发送任务独立走到自己的边界；Stop 可立即撤回等待者。
        let delivery = Task {
            defer {
                if delayedDeliveries[id]?.draft == draft.id { delayedDeliveries[id] = nil }
            }
            await predecessor?.value
            guard !pending.isWithdrawn, records[id] != nil else {
                pending.withdraw()
                pendingSends.removeAll { $0 === pending }
                return
            }
            let deliveryModel = compaction == nil ? selection : ComposerModelSelection.selection(for: id)
            do {
                try await send(draft, to: id, selection: deliveryModel, pending: pending, group: group, workflow: workflow)
                if !pending.isWithdrawn, !routed {
                    // 请求已被收下，从这一刻起等对方开口：对端不回话也算一种失败。
                    watchForStall(in: id, draft: draft, selection: deliveryModel)
                }
                pending.end(.success(()))
            } catch {
                if !pending.isWithdrawn {
                    let awaitingEcho = records[id]?.sending?.contains { $0.id == draft.id } == true
                    takeBack(draft, from: id)
                    // 发送本身失败（连不上、被拒、额度不足）：草稿已经退回输入框，
                    // 但仍然值得换一个模型再试一次，否则这条判据等于不存在。
                    if !routed { recoverFromFailure(of: draft, in: id, error: error, selection: deliveryModel) }
                    if awaitingEcho, composerTransitions[id] == nil {
                        onComposerTransition?(id, error is CancellationError ? .stopped : .sendFailed)
                    }
                }
                pending.end(.failure(error))
            }
            pendingSends.removeAll { $0 === pending }
        }
        if predecessor != nil { delayedDeliveries[id] = (draft.id, delivery) }
        return Task { try await pending.value() }
    }

    /// 发送直接抛错时的自动恢复。只对 `switchableReasons` 与超时起作用，且
    /// 与事件里的 `error` 共用每轮的切换额度：两条路径不会各自重发一遍。
    private func recoverFromFailure(of draft: ComposerDraft, in id: UUID, error: Error, selection: ComposerModelSelection?) {
        // 这一条对话自己的设置：它开着的对话（子代理）继承，除非自己另设。
        let policy = AutoAssistantPolicy.current(for: id)
        let canSwitch = policy.switchOnFailure
        let canRetry = policy.retryOnTimeout
        guard canSwitch || canRetry else { return }
        // 分类出的失败才考虑切换/重试；unknown（reason 为 nil）也切换——
        // 供应商的失败话术常常落不进任何一类，余额不足正是最常见的。
        // 离线不触发：换一个账号的模型也发不出去。
        let reason = (error as? ApelinError)?.reason
            ?? (error is URLError ? .network : nil)
        guard reason != .offline else { return }
        // 未知原因（nil）与网络抖动不同：网络抖动换模型没用，走重试兜底；
        // 未知原因换一个模型值得试。
        let shouldSwitch = canSwitch && (reason.map { Self.switchableReasons.contains($0) } ?? true)
        let shouldRetry = canRetry && reason == .timeout
        guard shouldSwitch || shouldRetry else { return }
        let ids: Set<UUID> = [draft.id]
        let transition = showTransition(.retrying, in: id)
        Task { [weak self] in
            guard let self else { return }
            defer {
                let unsent = self.records[id]?.draft.id == draft.id
                self.showTransition(nil, in: id, token: transition, result: unsent ? .sendFailed : nil)
            }
            if shouldSwitch {
                // 失败后先用当前模型立即重试 N 次；0 次表示立即切换。
                let wanted = AutoAssistantPolicy.current(for: id).retriesBeforeSwitch
                let used = self.autoRetriesBeforeSwitch[id, default: 0]
                if used < wanted {
                    self.autoRetriesBeforeSwitch[id] = used + 1
                    await self.resendFromComposer(ids, in: id, selection: selection)
                    return
                }
                let tried = self.autoSwitchTried[id] ?? []
                if let next = await self.firstAvailableModel(around: selection, skipping: tried),
                   self.autoSwitchAttempts[id, default: 0] < Self.maxAutoSwitches
                {
                    self.autoSwitchAttempts[id, default: 0] += 1
                    self.autoRetriesBeforeSwitch[id] = 0
                    self.autoSwitchTried[id, default: []].insert(Self.candidateKey(next))
                    ComposerModelSelection.choose(next, for: id)
                    ComposerModelSelection.rememberSelection(next)
                    if self.composerTransitions[id]?.token == transition {
                        self.showTransition(.switching, in: id, token: transition)
                    }
                    _ = await self.configureModel(id, selection: next)
                    if self.composerTransitions[id]?.token == transition {
                        self.showTransition(.retrying, in: id, token: transition)
                    }
                    // 草稿已经回到输入框，不在 sending 里：按 id 取回来重发。
                    await self.resendFromComposer(ids, in: id, selection: next)
                    return
                }
            }
            if shouldRetry {
                let delay = AutoAssistantPolicy.current(for: id).retryDelaySeconds
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, self.records[id] != nil else { return }
                await self.resendFromComposer(ids, in: id, selection: selection)
            }
        }
    }

    /// 重发退回输入框的草稿。`send` 成功时会从输入框取走，所以只有仍是当前
    /// 草稿的那条才会被再发一次，用户已经改写的不会。
    private func resendFromComposer(_ ids: Set<UUID>, in id: UUID, selection: ComposerModelSelection?) async {
        guard let draft = records[id]?.draft, ids.contains(draft.id) else { return }
        guard !Task.isCancelled, records[id] != nil else { return }
        records[id]?.submit(draft)
        records[id]?.summary.isWorking = true
        let pending = PendingSend(chat: id, draft: draft.id)
        pendingSends.append(pending)
        changed(id)
        do {
            try await send(draft, to: id, selection: selection, pending: pending)
            if !pending.isWithdrawn {
                watchForStall(in: id, draft: draft, selection: selection)
            }
            pending.end(.success(()))
        } catch {
            if !pending.isWithdrawn { takeBack(draft, from: id) }
            pending.end(.failure(error))
        }
        pendingSends.removeAll { $0 === pending }
    }

    /// 等对端开口的看门狗。请求收下后 `follow` 才开始读事件；如果一直没有
    /// 事件、草稿又还在等待，就当作超时走自动恢复。
    private func watchForStall(in id: UUID, draft: ComposerDraft, selection: ComposerModelSelection?) {
        // 这一条对话自己的设置：它开着的对话（子代理）继承，除非自己另设。
        let policy = AutoAssistantPolicy.current(for: id)
        let canSwitch = policy.switchOnFailure
        let canRetry = policy.retryOnTimeout
        guard canSwitch || canRetry else { return }
        lastActivity[id] = .now
        stallWatchdogs[id]?.cancel()
        stallWatchdogs[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.stallSeconds))
            guard let self, !Task.isCancelled, self.records[id] != nil,
                  self.autoSwitchAttempts[id, default: 0] < Self.maxAutoSwitches
            else { return }
            // 已经收到事件、或在等待回答/审批，就不是「没有反应」。
            let quiet = Date.now.timeIntervalSince(self.lastActivity[id] ?? .now)
            guard quiet >= Self.stallSeconds,
                  let waiting = self.records[id]?.sending, waiting.contains(where: { $0.id == draft.id })
            else { return }
            let ids = Set(waiting.map(\.id))
            let transition = self.showTransition(.retrying, in: id)
            defer { self.showTransition(nil, in: id, token: transition) }
            if canSwitch {
                let wanted = AutoAssistantPolicy.current(for: id).retriesBeforeSwitch
                let used = self.autoRetriesBeforeSwitch[id, default: 0]
                if let current = ComposerModelSelection.selection(for: id), used < wanted {
                    self.autoRetriesBeforeSwitch[id] = used + 1
                    await self.resend(ids, in: id, selection: current)
                    return
                }
                let tried = self.autoSwitchTried[id] ?? []
                if let next = await self.firstAvailableModel(around: selection, skipping: tried) {
                    self.autoSwitchAttempts[id, default: 0] += 1
                    self.autoRetriesBeforeSwitch[id] = 0
                    self.autoSwitchTried[id, default: []].insert(Self.candidateKey(next))
                    ComposerModelSelection.choose(next, for: id)
                    ComposerModelSelection.rememberSelection(next)
                    if self.composerTransitions[id]?.token == transition {
                        self.showTransition(.switching, in: id, token: transition)
                    }
                    _ = await self.configureModel(id, selection: next)
                    if self.composerTransitions[id]?.token == transition {
                        self.showTransition(.retrying, in: id, token: transition)
                    }
                    await self.resend(ids, in: id, selection: next)
                    return
                }
            }
            if canRetry {
                await self.resend(ids, in: id, selection: selection)
            }
        }
    }


    /// A send that failed: its row goes, and its draft returns to an empty
    /// composer (`ChatRecord.takeBack`).
    private func takeBack(_ draft: ComposerDraft, from id: UUID) {
        guard records[id] != nil else { return }
        let restored = records[id]?.takeBack(draft) ?? false
        // 先结束工作态读取，再开始 records 的独占写访问。
        let isWorking = works(id)
        records[id]?.summary.isWorking = isWorking
        changed(id)
        if restored {
            onDraftRestored?(id)
        }
    }

    /// 会话是否应显示工作中：发送在途，或当前跟随的任务仍在执行/压缩。
    private func works(_ id: UUID) -> Bool {
        guard let record = records[id] else { return false }
        if record.isSending { return true }
        guard readers[id] != nil else { return false }
        let current = transcript(id)
        return current.isWorking || current.isCompacting
    }

    @objc dynamic func sampleMilestones() {
        guard ChatMotion.enabled(.achievements) else { return }
        let running = Set(records.values.compactMap { record -> UUID? in
            guard record.summary.isWorking, record.replay == nil, record.run != .ended, record.run != .stopping else { return nil }
            return record.summary.id
        })
        let badges = signalStream.checkClock(working: running, now: Date())
        for badge in badges { onSignal?(.milestone(badge)) }
    }

    enum RadarState: Equatable {
        case approval, question, working
    }

    /// 与输入区共用工作流确认的显示条件，不把已关闭的修订重新标红。
    func pendingWorkflowApproval(in id: UUID) -> WorkflowStatus? {
        guard historyIsReady(id), records[id]?.summary.isWorking == false,
              let status = workflowStatus(id), status.phase == "approval",
              UserDefaults.standard.string(forKey: "workflow.dismissed." + id.uuidString) != status.revision.uuidString
        else { return nil }
        return status
    }

    /// 只使用内存中的状态。普通审批和提问都按原卡片判断，包括提示前请求和本地失效记录。
    func radarState(for id: UUID) -> RadarState? {
        guard let record = records[id], record.replay == nil, record.run != .stopping else { return nil }
        if readers[id] != nil, record.run != .ended {
            if let request = pendingApproval(in: id) {
                return request.question == nil ? .approval : .question
            }
            if record.summary.isWorking { return .working }
        }
        if record.isSending { return .working }
        return pendingWorkflowApproval(in: id) == nil ? nil : .approval
    }

    /// 提示前审批尚无模型回合；只向面板交付当前有效请求对应的原卡片。
    func pendingApproval(in id: UUID) -> ChatMessage? {
        guard let record = records[id], let task = record.task, readerTasks[id] == task else { return nil }
        let expired = expiredCards[id]
        let excluded: Set<String> = expired?.task == task ? (expired?.ids ?? []) : []
        guard let approvalID = record.pendingApprovalID(isFollowed: readers[id] != nil, excluding: excluded) else { return nil }
        let current = transcript(id)
        return current.messages.first { $0.role.needsApproval && current.approvalIDs[$0.id] == approvalID }
    }

    /// 此会话是否真的已有运行中的 host turn（与尚未确认的发送区分）。
    func runsTurn(_ id: UUID) -> Bool {
        guard records[id]?.summary.isWorking == true, readers[id] != nil else { return false }
        let current = transcript(id)
        return current.isWorking || current.isCompacting
    }

    private func send(
        _ draft: ComposerDraft,
        to id: UUID,
        selection: ComposerModelSelection?,
        pending: PendingSend,
        group: AgentModelGroup? = nil,
        workflow: WorkflowRequest? = nil,
    ) async throws {
        guard records[id] != nil, !pending.isWithdrawn else { throw CancellationError() }
        let member = workflow?.openingModel(phase: workflowStatus(id)?.phase) ?? group?.members.first
        let routeSelection = member.map {
            ComposerModelSelection(provider: $0.provider, storeID: $0.accountID, model: $0.model, supportedEfforts: [])
        } ?? selection
        // 快速首发只适用于普通对话，不能让工作流控制消息变成普通提示词。
        let (opened, sentWithOpen) = try await open(
            id,
            selection: routeSelection,
            initialPrompt: workflow == nil && group == nil && draft.attachments.isEmpty && !draft.text.isEmpty ? draft.text : nil,
            sender: pending,
            group: group,
            workflowOnly: workflow != nil,
        )
        guard records[id]?.sessionID == opened.sessionID, records[id]?.task == opened.task else {
            throw CancellationError()
        }
        guard !pending.isWithdrawn else {
            // 只有真正携带本条消息的打开请求才需要在撤回后补发停止。
            if sentWithOpen {
                try? await ApelinService.app.agentAbort(sessionID: opened.sessionID, expectedTask: opened.task.taskID)
            }
            throw CancellationError()
        }
        var descriptors: [OwnedDescriptor] = []
        var inputs: [AgentInputAttachment] = []
        // only attachments need the disk: text still goes out when it is full
        let staging = DataFolder.app.root.appendingPathComponent("Chats/Uploads/" + UUID().uuidString)
        if !draft.attachments.isEmpty {
            try DataFolder.app.makeLevels(to: staging)
        }
        defer { try? FileManager.default.removeItem(at: staging) }
        guard draft.attachments.count <= AgentPromptRequest.maximumAttachments else {
            throw ApelinError(.badRequest, String(localized: "Send up to 8 files at a time."))
        }
        for part in ComposerAttachment.wireParts(of: draft.attachments) {
            let file = part.file
            let url = file.fileURL ?? staging.appendingPathComponent(file.id.uuidString)
            if file.fileURL == nil { try file.data.write(to: url, options: .atomic) }
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            inputs.append(AgentInputAttachment(
                descriptor: DescriptorSlot(index: descriptors.count),
                name: file.name,
                mimeType: file.mimeType ?? (file.isImage
                    ? imageMIME(file.data)
                    : (UTType(filenameExtension: (file.name as NSString).pathExtension)?.preferredMIMEType
                        ?? "application/octet-stream")),
                video: part.video,
            ))
            descriptors.append(OwnedDescriptor(adopting: fd))
        }
        let selected = routeSelection ?? ComposerModelSelection.selection(for: id)
        if !sentWithOpen {
            var request = AgentPromptRequest(
                    sessionID: opened.sessionID,
                    text: draft.text,
                    messageID: draft.id,
                    attachments: inputs,
                    provider: selected?.provider,
                    accountID: selected?.storeID,
                    model: selected?.model,
                    modelDefaults: Preferences.DefaultModels.wire,
                    reasoningEffort: selected?.effort,
                    serviceTier: selected?.tier,
                    modelLimits: selected?.limits,
                    continueOnNetworkFailure: AutoAssistantPolicy.current(for: id).continueOnNetworkFailure,
                    approvalMode: AgentPermissions.mode,
                    asksBeforeScreen: AgentPermissions.asksBeforeScreen,
                    allowsUnlock: AgentPermissions.allowsUnlock,
                    runMode: ComposerModeStore.mode(for: id).runMode,
                    promptInjection: Preferences.PromptInjection.forPrompt(
                        model: selected?.model,
                        project: records[id]?.summary.projectName,
                    ),
                    modelParameters: ModelParameters.values(for: selected?.provider, storeID: selected?.storeID, model: selected?.model).wire,
                    expectedTask: opened.task.taskID,
            )
            request.workflow = workflow
            request.modelGroup = group
            if workflow?.action == .approve { request.runMode = .build }
            _ = try await ApelinService.app.send(request, descriptors: descriptors)
            if workflow?.action == .approve { ComposerModeStore.set(.build, for: id) }
        }
        guard !pending.isWithdrawn else {
            // Stop 可能和 host 接收消息竞速；若消息已收下，确保该 turn 也被停掉。
            try? await ApelinService.app.agentAbort(sessionID: opened.sessionID, expectedTask: opened.task.taskID)
            throw CancellationError()
        }
        records[id]?.summary.nameAfterFirstMessage(text: draft.text, attachmentName: draft.attachments.first?.name)
        changed(id)
    }

    /// 这段对话下一段运行采用的模式，告诉一个已经打开的会话：一轮正在运行时，
    /// 排在它后面的那条消息由它触及。没有打开会话的对话不需要它——下一条提示
    /// 自带模式。
    func setRunMode(_ mode: ComposerMode, in id: UUID) async {
        guard let sessionID = records[id]?.sessionID else { return }
        try? await ApelinService.app.agentSetRunMode(sessionID: sessionID, mode: mode.runMode)
    }

    func manageQueue(in id: UUID, action: AgentQueueAction, messageID: UUID? = nil,
                     text: String? = nil, order: [UUID]? = nil) async throws {
        let opened = try await open(id)
        _ = try await ApelinService.app.agentQueue(AgentQueueRequest(
            sessionID: opened.sessionID, action: action, messageID: messageID, text: text, order: order,
            expectedTask: opened.task.taskID
        ))
    }

    /// `ownerVerified`: the reader passed the device owner's check for this
    /// decision, which the host requires to approve a command as root.
    /// `answer`: the reader's answer, with approve, to a question.
    func approve(
        _ messageID: UUID,
        in id: UUID,
        decision: ApprovalDecision,
        ownerVerified: Bool? = nil,
        answer: AgentQuestionAnswer? = nil,
        note: String? = nil,
    ) async throws {
        guard let sessionID = records[id]?.sessionID, let task = records[id]?.task,
              pendingApproval(in: id)?.id == messageID,
              let approvalID = transcript(id).approvalIDs[messageID] else {
            onEventsChanged?(.init(id: id))
            throw ApelinError(.conflict, "原审批已变化，请查看当前会话。")
        }
        let transition = showTransition(.submitting, in: id)
        defer { showTransition(nil, in: id, token: transition) }
        do {
            try await ApelinService.app.agentApprove(
                sessionID: sessionID,
                approvalID: approvalID,
                decision: decision,
                ownerVerified: ownerVerified,
                answer: answer,
                note: note,
                expectedTask: task.taskID,
            )
        } catch let error as ApelinError where error.code == .notFound && error.reason == .approvalNotPending {
            if records[id]?.sessionID == sessionID, records[id]?.task == task,
               transcript(id).approvalIDs[messageID] == approvalID {
                if expiredCards[id]?.task != task { expiredCards[id] = (task, []) }
                expiredCards[id]?.ids.insert(approvalID)
                onEventsChanged?(.init(id: id, summaryChanged: true))
            }
            throw error
        }
    }

    func stop(_ id: UUID, continueQueue: Bool = true) async throws {
        automaticCompactionRequests[id] = nil
        if manualCompactions[id]?.task != nil {
            cancelManualCompaction(id)
            return
        }
        let transition = showTransition(.stopping, in: id)
        defer { showTransition(nil, in: id, token: transition) }
        // 读者主动停止：这不是失败，不能过了一会儿又自动重发。
        stallWatchdogs[id]?.cancel()
        stallWatchdogs[id] = nil
        // 把这一轮的切换额度用满：三条恢复路径（事件错误、发送抛错、看门狗）
        // 都以此判断这一轮还有没有恢复资格。
        autoRecovered.insert(id)
        autoSwitchAttempts[id] = Self.maxAutoSwitches
        autoRetriesBeforeSwitch[id] = nil
        for pending in pendingSends where pending.chat == id && !pending.isWithdrawn {
            if let draft = records[id]?.sending?.first(where: { $0.id == pending.draft }) {
                takeBack(draft, from: id)
            }
            pending.withdraw()
        }
        guard let sessionID = records[id]?.sessionID else {
            // 没有会话且也没有正在提交的打开请求，旧的忙碌标记没有
            // 对应任务。打开仍在进行时则保留状态，等待其确定结果。
            if opening[id] == nil, records[id]?.endRunWithoutSession() == true {
                changed(id, urgent: true)
            }
            return
        }
        let stoppedTask = records[id]?.task
        let continuation = UUID()
        stopContinuations[id] = continuation
        defer {
            if stopContinuations[id] == continuation { stopContinuations[id] = nil }
        }
        do {
            try await ApelinService.app.agentAbort(sessionID: sessionID, expectedTask: stoppedTask?.taskID)
            guard stopContinuations[id] == continuation, records[id]?.task == stoppedTask,
                  records[id]?.sessionID == sessionID else { return }
            // Worker 已确认停止。保留 stopping 栅栏并立即清除忙碌态；新 prompt/steer 到达后才恢复运行。
            if records[id]?.run != .ended {
                let wasWorking = records[id]?.summary.isWorking == true
                records[id]?.run = .stopping
                records[id]?.summary.isWorking = false
                if wasWorking {
                    ConversationJournal.stateChanged(session: sessionID, from: true, to: false)
                }
                changed(id, urgent: true)
            }
            if continueQueue, records[id]?.run != .ended {
                _ = try await ApelinService.app.agentQueue(AgentQueueRequest(
                    sessionID: sessionID, action: .resume, expectedTask: stoppedTask?.taskID
                ))
            }
        } catch let error as ApelinError where error.code == .notFound {
            guard stopContinuations[id] == continuation, records[id]?.task == stoppedTask,
                  records[id]?.sessionID == sessionID else { return }
            readers.removeValue(forKey: id)?.cancel()
            readerTasks[id] = nil
            readerTokens[id] = nil
            endCompaction(id, with: .failure(error))
            records[id]?.reconcileRun(isActive: false, taskEnded: true)
            changed(id, urgent: true)
            return
        } catch {
            guard stopContinuations[id] == continuation else { return }
            // A current request's failure stays visible. A superseded Stop
            // must not report a conflict over the Rewind that replaced it.
            throw error
        }
    }

    // MARK: The history's changes (Checkpoint & Rewind, a message's menu)

    /// Takes message `messageID` back: the run going stops first, and with
    /// `truncate` the message and everything after it leave the
    /// conversation. The session is opened again for it when it has ended.
    func rewind(_ messageID: UUID, in id: UUID, truncate: Bool) async throws {
        stopContinuations[id] = nil
        let opened = try await open(id)
        try await ApelinService.app.agentRewind(
            sessionID: opened.sessionID, messageID: messageID, truncate: truncate, expectedTask: opened.task.taskID
        )
        // 恢复代码也依赖这次停止。旧回执不能让它在新任务运行时继续。
        guard records[id]?.sessionID == opened.sessionID, records[id]?.task == opened.task else {
            throw CancellationError()
        }
    }

    /// Puts the project's code back as it was before message `messageID`'s
    /// run. A run going is stopped first; the conversation stays.
    func restoreCode(before messageID: UUID, in id: UUID) async throws -> GitCheckpointRestoreResponse {
        guard let project = records[id]?.summary.projectName else {
            throw ApelinError(.notFound, String(localized: "No code was saved before this message."))
        }
        if records[id]?.summary.isWorking == true {
            try await rewind(messageID, in: id, truncate: false)
        }
        return try await ApelinService.app.gitCheckpointRestore(projectID: project, messageID: messageID)
    }

    /// Gives message `messageID`, or with `reply` the reply that ends its
    /// turn, the text `text`; `expected` is the reply's text as shown.
    func edit(_ messageID: UUID, in id: UUID, reply: Bool, text: String, expected: String?) async throws {
        let opened = try await open(id)
        try await ApelinService.app.agentEditMessage(
            sessionID: opened.sessionID,
            messageID: messageID,
            reply: reply,
            text: text,
            expected: expected,
        )
    }

    /// Deletes the reply that ends message `messageID`'s turn.
    func deleteReply(of messageID: UUID, in id: UUID, expected: String?) async throws {
        let opened = try await open(id)
        try await ApelinService.app.agentDeleteReply(sessionID: opened.sessionID, messageID: messageID, expected: expected)
    }

    /// A project's conversation can be forked; a temporary one, whose
    /// folder is its own, cannot.
    func canFork(_ id: UUID) -> Bool {
        records[id]?.summary.projectName != nil
    }

    /// A new conversation holding `id`'s model history through the turn of
    /// message `messageID`, named after it and listed first. Its new session
    /// is opened when its page is selected; a failed open leaves the same row to retry.
    func fork(_ id: UUID, through messageID: UUID) async throws -> ChatSummary? {
        guard records[id] != nil, canFork(id) else { return nil }
        let branchGroupID = ModelGroupStore.selected(for: id)?.id
        // The session log is the source of truth for a fork. Its worker
        // replays the sealed model snapshot and marks those events historical;
        // the UI must not copy the source's possibly edited event list.
        let opened = try await open(id)
        guard let number = try await reserveBranchNumber(id), records[id] != nil else { return nil }
        let newSessionID = UUID().uuidString.lowercased()
        try await ApelinService.app.agentFork(sessionID: opened.sessionID, newSessionID: newSessionID, messageID: messageID)
        guard let current = summary(id) else { return nil }
        var summary = ChatSummary.untitled(lastInteraction: Date(), projectName: current.projectName)
        summary.title = current.title
        summary.parentChatID = id
        summary.relationship = .branch
        summary.branchNumber = number
        let newID = summary.id
        records[newID] = ChatRecord(summary: summary, sessionID: newSessionID)
        // A branch goes on with the parent's model, effort and speed: the
        // reader picked them for this conversation, and a branch of it is
        // the same conversation continued, not a new chat with the defaults.
        ModelGroupStore.seed(branchGroupID, for: newID)
        ComposerModelSelection.inherit(from: id, into: newID)
        // 自动助手也跟着：分支是同一条对话的继续。
        AutoAssistantPolicy.inherit(from: id, into: newID)
        // Opening the page starts (or retries) its replay. No model prompt is
        // sent, and failure stays visible instead of leaving a silent blank.
        changed(newID)
        return self.summary(newID)
    }

    /// Durably reserve on the parent before asking the host to fork. A
    /// best-effort child save must not let a deleted branch's number be reused
    /// after a restart. Store revisions prevent an older queued save from
    /// replacing this snapshot; concurrent forks reserve on the main actor
    /// before either suspends. Failed reservations/forks never roll it back.
    private func reserveBranchNumber(_ id: UUID) async throws -> Int? {
        guard var record = records[id],
              let number = ChatLineage.reserveBranchNumber(in: &record.summary, summaries: records.values.map(\.summary))
        else { return nil }
        records[id]?.summary.lastBranchNumber = number
        revision += 1
        let reservationRevision = revision
        do {
            try await store.save(
                record,
                revision: reservationRevision,
                writesEvents: !unloadedEvents.contains(id),
                eventCount: eventCounts[id],
            )
            saved(id)
        } catch {
            unsaved.insert(id)
            onSaveFailure?(error)
            throw error
        }
        guard records[id] != nil else { throw CancellationError() }
        return number
    }

    /// Between runs only: a session to compact, nothing running, waiting
    /// for an approval or on its way to the host.
    @objc dynamic func canCompact(_ id: UUID) -> Bool {
        guard let record = records[id] else { return false }
        return record.sessionID != nil && !record.summary.isWorking && !record.isSending
            && opening[id] == nil && compactions[id] == nil && manualCompactions[id]?.task == nil
    }

    /// 自动压缩从保存尝试快照到收到结束事件期间也占用该会话。
    func canStartManualCompaction(_ id: UUID) -> Bool {
        canCompact(id) && automaticCompactionRequests[id] == nil
    }

    /// 手动尝试也占用当前用量，避免取消或失败后自动压缩立即接手。
    func noteManualCompactionAttempt(_ id: UUID) {
        guard let usage = transcript(id).contextUsage else { return }
        records[id]?.automaticCompactionAttempt = ChatCompactionAttempt(tokens: usage.tokens, window: usage.window)
        persist(id, urgent: true)
    }

    /// 先保存尝试快照，再发起自动压缩；同一占用不随页面重建或进程更新重试。
    func compactAutomatically(_ id: UUID, usage: ChatContextUsage) async throws {
        let attempt = ChatCompactionAttempt(tokens: usage.tokens, window: usage.window)
        guard isReconciled, canCompact(id),
              records[id]?.automaticCompactionAttempt != attempt else { return }
        records[id]?.automaticCompactionAttempt = attempt
        let request = UUID()
        automaticCompactionRequests[id] = request
        defer {
            if automaticCompactionRequests[id] == request { automaticCompactionRequests[id] = nil }
        }
        persist(id, urgent: true)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            saveNow { continuation.resume() }
        }
        guard !Task.isCancelled, !unsaved.contains(id),
              automaticCompactionRequests[id] == request,
              canCompact(id), transcript(id).contextUsage == usage else { return }
        _ = try await compact(id, automaticRequest: request)
    }

    /// Compacts the conversation, and returns how it went once the session
    /// says so. Cancelled, it stops the compaction.
    func compact(_ id: UUID, automaticRequest: UUID? = nil, manual: ManualCompaction? = nil) async throws -> AgentCompactionResult {
        let opened = try await open(id)
        if let manual {
            guard manualCompactions[id] === manual, manual.status == .running,
                  records[id]?.task == opened.task, compactions[id] == nil else { throw CancellationError() }
        }
        if let automaticRequest {
            guard automaticCompactionRequests[id] == automaticRequest, canCompact(id) else {
                throw CancellationError()
            }
        }
        try Task.checkCancellation()
        // what the reader takes from here on, which may answer before the request does
        let seen = records[id]?.events.count ?? 0
        manual?.eventStart = seen
        try await ApelinService.app.agentCompact(
            sessionID: opened.sessionID,
            modelDefaults: Preferences.DefaultModels.wire,
        )
        if let event = records[id]?.events.dropFirst(seen).last(where: { $0.kind == "compactionFinished" }) {
            return Self.compactionResult(event)
        }
        guard records[id]?.task == opened.task, readers[id] != nil else {
            throw ApelinError(.notFound, String(localized: "This chat is no longer running."))
        }
        if let manual {
            guard manualCompactions[id] === manual else { throw CancellationError() }
            manual.accepted = opened
            if manual.status == .cancelling { cancelManualCompaction(id) }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                compactions[id] = continuation
            }
        } onCancel: {
            Task { @MainActor in
                self.endCompaction(id, with: .failure(CancellationError()))
                try? await ApelinService.app.agentAbort(sessionID: opened.sessionID, expectedTask: opened.task.taskID)
            }
        }
    }

    private func endCompaction(_ id: UUID, with result: Result<AgentCompactionResult, Error>) {
        compactions.removeValue(forKey: id)?.resume(with: result)
    }

    private static func compactionResult(_ event: TaskEvent) -> AgentCompactionResult {
        (try? event.payload?.decode(AgentCompactionResult.self)) ?? AgentCompactionResult(outcome: .failed)
    }

    /// Tells the open session which model the next message will use, so the
    /// total the ring draws is that model's before anything is sent. Answers
    /// the figure the session measured, or nil when there is no session to
    /// tell or a run was going — the next prompt carries the choice then.
    @discardableResult
    func configureModel(
        _ id: UUID,
        selection: ComposerModelSelection,
    ) async -> (tokens: Int, window: Int)? {
        guard let sessionID = records[id]?.sessionID else { return nil }
        do {
            let answer = try await ApelinService.app.agentConfigure(AgentConfigureRequest(
                sessionID: sessionID,
                provider: selection.provider,
                accountID: selection.storeID,
                model: selection.model,
                reasoningEffort: selection.effort,
                serviceTier: selection.tier,
                modelParameters: ModelParameters.values(for: selection.provider, storeID: selection.storeID, model: selection.model).wire,
            ))
            guard answer.applied, let tokens = answer.tokens, let window = answer.window else { return nil }
            return (tokens: tokens, window: window)
        } catch {
            return nil
        }
    }

    /// 首屏预览只返回渲染行，不写入会话事件、游标、审批或历史缓存。
    func historyPreview(_ id: UUID) async -> [ChatMessage] {
        guard records[id] != nil, !historyIsReady(id) else { return [] }
        let folder = DataFolder.app.root.appendingPathComponent("Chats")
        let preview = await Task.detached(priority: .userInitiated) { () -> [ChatMessage] in
            guard let events = try? ChatEventsFile.readPreview(id, in: folder), !events.isEmpty else { return [] }
            return ChatTranscript(events: events, runEnded: true) { _ in nil }.messages.filter {
                $0.role == .user || $0.isReply
            }
        }.value
        guard !Task.isCancelled, records[id] != nil, !historyIsReady(id) else { return [] }
        return preview
    }

    /// Follow a saved session when the reader opens its page, without sending
    /// a prompt. In particular an empty fork must retry a failed first open.
    func loadHistory(_ id: UUID) async throws {
        try await prepareEvents(id)
        try Task.checkCancellation()
        guard let record = records[id],
              ChatFork.needsHistoryLoad(record, isFollowed: readers[id] != nil) else { return }
        _ = try await open(id)
    }

    private func open(_ id: UUID) async throws -> AgentOpenResponse {
        let result = try await open(id, selection: nil, initialPrompt: nil, sender: nil,
                                    group: ModelGroupStore.snapshot(ModelGroupStore.selected(for: id)))
        return result.response
    }

    /// 只有创建本次打开请求的发送方才能把消息算作已投递。复用预热的调用仍须单独发送。
    private func open(
        _ id: UUID,
        selection: ComposerModelSelection?,
        initialPrompt: String?,
        sender: PendingSend?,
        group: AgentModelGroup? = nil,
        workflowOnly: Bool = false,
    ) async throws -> (response: AgentOpenResponse, sentWithOpen: Bool) {
        if let pending = opening[id] {
            return (try await pending.value, false)
        }
        // 即使由预热或发送直接打开，也必须先建立旧历史的回放边界。
        try await prepareEvents(id)
        try Task.checkCancellation()
        guard sender?.isWithdrawn != true else { throw CancellationError() }
        if let pending = opening[id] {
            return (try await pending.value, false)
        }
        guard let record = records[id] else { throw CancellationError() }
        if let sessionID = record.sessionID, let task = record.task, record.run != .ended, readerTasks[id] == task {
            return (AgentOpenResponse(sessionID: sessionID, task: task), false)
        }
        let selected = selection ?? ComposerModelSelection.selection(for: id)
        let isFreshSession = record.sessionID == nil
        let prompt = isFreshSession && sender != nil ? initialPrompt : nil
        let mode = AgentPermissions.mode
        var openingRequest = AgentOpenRequest(
            projectName: record.summary.projectName,
            temporaryID: record.summary.projectName == nil ? id.uuidString : nil,
            sessionID: record.sessionID,
            provider: selected?.provider,
            accountID: selected?.storeID,
            model: selected?.model,
            modelDefaults: Preferences.DefaultModels.wire,
            approvalMode: mode,
            asksBeforeScreen: AgentPermissions.asksBeforeScreen,
            allowsUnlock: AgentPermissions.allowsUnlock,
            reasoningEffort: selected?.effort,
            serviceTier: selected?.tier,
            modelParameters: ModelParameters.values(for: selected?.provider, storeID: selected?.storeID, model: selected?.model).wire,
            promptInjection: Preferences.PromptInjection.wire(for: selected?.model, project: record.summary.projectName),
            mcpServers: Preferences.MCPServers.wire,
            modelLimits: selected?.limits,
            continueOnNetworkFailure: AutoAssistantPolicy.current(for: id).continueOnNetworkFailure,
            prompt: prompt,
            runMode: prompt == nil ? nil : ComposerModeStore.mode(for: id).runMode,
            messageID: prompt == nil ? nil : sender?.draft,
            title: !isFreshSession && !record.summary.isUntitled ? record.summary.title : nil,
        )
        openingRequest.modelGroup = group
        openingRequest.workflowOnly = workflowOnly ? true : nil
        let request = openingRequest
        if request.temporaryID != nil {
            try DataFolder.app.makeLevels(to: DataFolder.app.root.appendingPathComponent("Temporary/" + id.uuidString))
        }
        // 等待者醒来时必须已经能看到任务和读者，否则可能把预热的回执误判为已失效。
        let pending = Task<AgentOpenResponse, Error> { [self] in
            let result: AgentOpenResponse
            do {
                result = try await ApelinService.app.agentOpen(request)
            } catch {
                opening[id] = nil
                await reconcileRuns()
                throw error
            }
            opening[id] = nil
            guard records[id] != nil else {
                try? await ApelinService.app.agentClose(sessionID: result.sessionID, deleted: true)
                throw CancellationError()
            }
            records[id]?.sessionID = result.sessionID
            records[id]?.reopen(as: result.task)
            if prompt != nil { records[id]?.summary.isWorking = true }
            synchronizeNoticeTitles()
            follow(id, task: result.task)
            changed(id)
            return result
        }
        opening[id] = pending
        let result = try await pending.value
        // 已保存会话的打开回执只有任务号，尽快向宿主确认它是否已经结束。
        if !isFreshSession { await reconcileRuns() }
        return (result, prompt != nil)
    }

    /// 读者有了真实草稿后就开始准备供应商和会话，但不提交消息，也不显示运行中。
    /// 发送若在准备期间到达，会等待并复用这次打开，然后正常提交提示。
    func prewarm(_ id: UUID) {
        guard records[id] != nil,
              records[id]?.sessionID == nil,
              opening[id] == nil,
              !prewarming.contains(id)
        else { return }
        prewarming.insert(id)
        Task { [weak self] in
            defer { self?.prewarming.remove(id) }
            guard let self else { return }
            _ = try? await self.open(id)
        }
    }

    private func follow(_ id: UUID, task: TaskHandle) {
        guard readerTasks[id] != task else { return }
        if let old = readers.removeValue(forKey: id) {
            old.cancel()
            endCompaction(id, with: .failure(CancellationError()))
        }
        let token = UUID()
        readerTokens[id] = token
        readerTasks[id] = task
        if expiredCards[id]?.task != task { expiredCards[id] = nil }
        readers[id] = Task { [weak self] in
            defer {
                if self?.readerTokens[id] == token {
                    self?.readerTokens[id] = nil
                    self?.readerTasks[id] = nil
                    self?.readers[id] = nil
                    self?.endCompaction(id, with: .failure(ApelinError(
                        .notFound,
                        String(localized: "This chat is no longer running."),
                    )))
                }
            }
            do {
                try await self?.prepareEvents(id)
            } catch {
                guard !Task.isCancelled, self?.readerTokens[id] == token else { return }
                self?.onError?(error)
                return
            }
            guard !Task.isCancelled, self?.readerTokens[id] == token else { return }
            if self?.records[id]?.restoreReplayBoundaries() == true {
                self?.persist(id, urgent: true)
            }
            // 保留两个运行标记，不把整份事件数组持有到下一次等待。
            var activity = ChatRunActivity(events: self?.records[id]?.events ?? [])
            // 冷启动时磁盘游标可能已到末尾，先取一次快照，避免空闲会话多显示一轮等待。
            var needsSnapshot = true
            while !Task.isCancelled {
                // Only the cursor: a copy of the record held over the wait
                // would make the next batch copy every event to add to them.
                guard let self, records[id]?.task == task, let cursor = records[id]?.cursor else { return }
                do {
                    let batch: TaskEventBatch
                    if needsSnapshot {
                        batch = try await ApelinService.app.attach(task, afterSeq: cursor, waitMilliseconds: 0)
                    } else {
                        batch = try await ApelinService.app.attach(task, afterSeq: cursor)
                    }
                    guard !Task.isCancelled, readerTokens[id] == token, records[id]?.task == task,
                          batch.taskID == task.taskID, let previous = records[id]?.summary else { return }
                    let previousRun = records[id]?.run
                    if records[id]?.recoverReplayIfAhead(of: batch) == true {
                        // 越界的空批次不能视为追平，修复后立即从头读取。
                        needsSnapshot = true
                        persist(id, urgent: true)
                        continue
                    }
                    needsSnapshot = false
                    let fresh = records[id]?.take(batch.events) ?? []
                    if !fresh.isEmpty { eventCounts[id] = records[id]?.events.count ?? 0 }
                    for event in fresh { activity.apply(event) }
                    let realtime = fresh.filter { !ChatFork.isHistorical($0) }
                    if expiredCards[id]?.task == task {
                        for event in realtime where event.kind == "approvalResolved" || event.kind == "approvalExpired" {
                            if let key = event.payload?["approvalID"]?.stringValue { expiredCards[id]?.ids.remove(key) }
                        }
                        if expiredCards[id]?.ids.isEmpty == true || batch.finished { expiredCards[id] = nil }
                    }
                    // Stop 的回执可能晚于下一轮消息；新回合一旦真正开始，
                    // 旧的 stopping 只能失效，不能继续覆盖顶部状态。
                    if !activity.isStopped && realtime.contains(where: {
                        $0.kind == "prompt" || $0.kind == "steer"
                    }) {
                        // An old abort may answer after the next prompt. Once
                        // the new turn is recorded, that continuation no longer
                        // owns the row or the live activity.
                        stopContinuations[id] = nil
                        composerTransitions[id] = nil
                        records[id]?.run = .running
                    }
                    // 有事件到达就说明模型还在动：看门狗重新计时。
                    if !realtime.isEmpty {
                        self.lastActivity[id] = .now
                    }
                    // Historical replay belongs in the transcript and cursor,
                    // but must not replay reader-visible side effects.
                    records[id]?.summary.noteReplies(in: realtime, isViewed: id == viewedChat)
                    ConversationJournal.note(realtime, session: records[id]?.sessionID)
                    settleSending(in: id, against: realtime)
                    // 只对本次新到的事件做自动恢复；历史回放不传进来，不会重发文本。
                    handleAutoRecovery(in: id, realtime: realtime)
                    let builds = CompletedBuilds.count(in: realtime)
                    if builds > 0 {
                        onBuildsCompleted?(builds)
                    }
                    for event in realtime where event.kind == AgentConversations.openedEventKind {
                        if let parent = records[id] {
                            adopt(ChatAdoption.record(
                                opened: event.payload,
                                parent: parent,
                                records: Array(records.values),
                            ), initialModelGroupID: event.payload?["initialModelGroupID"]?.stringValue)
                        }
                    }
                    let openedConversation = realtime.contains { $0.kind == AgentConversations.openedEventKind }
                    if openedConversation {
                        // The child may already have been adopted from a link
                        // or agentList, so a duplicate open still supplies an edge.
                        restoreLineage()
                    }
                    if records[id]?.replay == nil, !realtime.isEmpty {
                        let signals = signalStream.consume(realtime, chat: id, task: task.taskID)
                        for signal in signals { onSignal?(signal) }
                    }
                    let dropped = realtime.filter { $0.kind == "queueDropped" }
                        // persisted-read: one event's field, nothing written back from it
                        .flatMap { (try? $0.payload?["ids"]?.decode([UUID].self)) ?? [] }
                    if !dropped.isEmpty {
                        restoreDropped(Set(dropped), in: id)
                    }
                    if let title = realtime.last(where: { $0.kind == "title" })?.payload?["text"]?.stringValue {
                        records[id]?.summary.suggestTitle(title)
                        synchronizeNoticeTitles()
                    }
                    if let proposed = realtime
                        .last(where: { $0.kind == "projectNameSuggested" })?.payload?["name"]?.stringValue,
                       let project = records[id]?.summary.projectName,
                       let name = ProjectDisplayName.candidate(proposed)
                    {
                        Task {
                            if let response = try? await ApelinService.app.projectRename(
                                .init(projectID: project, displayName: name, onlyIfAutomatic: true),
                            ), response.changed {
                                NotificationCenter.default.post(name: .apelinProjectsChanged, object: nil)
                            }
                        }
                    }
                    if let finished = realtime.last(where: { $0.kind == "compactionFinished" }) {
                        endCompaction(id, with: .success(Self.compactionResult(finished)))
                    }
                    let runEnded = records[id]?.run == .ended
                    let runsTurn = activity.isActive(runEnded: runEnded)
                    let finishesRun = batch.finished && (!runEnded || records[id]?.replay != nil)
                    var recoveredEnd = false
                    if batch.finished {
                        if let end = records[id]?.missedEnd(of: batch, isWorking: runsTurn) {
                            recoveredEnd = await takeMissedEnd(at: end, of: task, from: batch, in: id)
                            guard !Task.isCancelled, records[id]?.task == task else { return }
                        }
                    }
                    // 状态更新不改变会话排序；回放无论是否显示都保存新游标。
                    // 批次结束后重新读取发送状态，避免等待期间新消息被清为空闲。
                    records[id]?.reconcileRun(
                        isActive: runsTurn, taskEnded: batch.finished || runEnded,
                    )
                    if batch.finished {
                        records[id]?.dropReplay()
                    }
                    let runChanged = records[id]?.run != previousRun
                    if let current = records[id]?.summary, current.isWorking != previous.isWorking {
                        ConversationJournal.stateChanged(
                            session: records[id]?.sessionID,
                            from: previous.isWorking,
                            to: current.isWorking,
                        )
                    }
                    guard let summary = records[id]?.summary else { return }
                    let approvalChanged = realtime.contains {
                        $0.kind == "approvalRequested" || $0.kind == "approvalResolved" || $0.kind == "approvalExpired" ||
                            ($0.kind == TaskEvent.stateKind && $0.payload?["state"]?.stringValue == TaskState.waitingForApproval.rawValue)
                    }
                    let summaryChanged = summary != previous || approvalChanged
                    let presentationChanged = !fresh.isEmpty || summaryChanged || runChanged || finishesRun || recoveredEnd
                    if !batch.events.isEmpty || presentationChanged {
                        persist(id, urgent: summary.isWorking != previous.isWorking || runChanged || batch.finished)
                    }
                    if presentationChanged {
                        if openedConversation || summary.title != previous.title {
                            // 分支标题、协作消息的发送方和分享目标也可能随之变化。
                            onChange?()
                        } else {
                            let filesMayHaveChanged = finishesRun || recoveredEnd || realtime.contains {
                                $0.kind == "toolResult" || $0.kind == "finished"
                            }
                            onEventsChanged?(.init(id: id, summaryChanged: summaryChanged,
                                                   filesMayHaveChanged: filesMayHaveChanged))
                        }
                    }
                    if batch.finished { return }
                } catch let error as ApelinError where error.code == .notFound {
                    guard !Task.isCancelled, records[id]?.task == task,
                          let previous = records[id]?.summary,
                          previous.isWorking || records[id]?.run != .ended else { return }
                    records[id]?.reconcileRun(isActive: false, taskEnded: true)
                    let working = records[id]?.summary.isWorking == true
                    persist(id, urgent: true)
                    onEventsChanged?(.init(id: id, summaryChanged: previous.isWorking != working, filesMayHaveChanged: true))
                    return
                } catch is CancellationError { return }
                catch {
                    // A lost connection does not discard the cursor or stop a remote turn.
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    /// The end of `task` the conversation read past (`ChatRecord.missedEnd`),
    /// read again from just before it unless `batch` carries it, and taken.
    private func takeMissedEnd(at end: EventSeq, of task: TaskHandle, from batch: TaskEventBatch, in id: UUID) async -> Bool {
        var event = batch.events.last { $0.seq == end }
        if event == nil {
            event = try? await ApelinService.app.attach(task, afterSeq: EventSeq(end.rawValue - 1), waitMilliseconds: 0)
                .events.first
        }
        guard !Task.isCancelled, records[id]?.task == task else { return false }
        return records[id]?.takeMissedEnd(event, at: end) == true
    }

    /// Sent messages whose echo arrived leave `sending`, in the same
    /// update that adds the event, so the row never blinks out or doubles.
    /// Each echoed attachment is cached as the very one the local row
    /// showed, so its preview does not fade in again.
    private func settleSending(in id: UUID, against events: [TaskEvent]) {
        guard let draftID = records[id]?.draft.id,
              let echoed = records[id]?.takeEchoed(by: events, folder: .app) else { return }
        for (draft, event) in echoed {
            // persisted-read: one event's field, nothing written back from it
            let saved = (try? event.payload?["attachments"]?.decode([AgentAttachment].self)) ?? []
            let sent = ComposerAttachment.wireParts(of: draft.attachments)
            guard saved.count == sent.count else { continue }
            for (item, part) in zip(saved, sent) {
                let local = part.file
                // 分享文件的草稿副本可单独清理，历史预览必须从历史文件读。
                if local.shareBatch == nil, let path = attachmentPath(item, in: id) {
                    _ = keepAttachment(local, at: path)
                }
            }
        }
        if records[id]?.draft.id != draftID {
            onDraftRestored?(id)
        }
    }

    /// What a stopped run never took goes back to the composer, ahead of
    /// what was typed since (`DroppedMessages`).
    @objc dynamic private func restoreDropped(_ messages: Set<UUID>, in id: UUID) {
        loadEvents(id)
        guard let events = records[id]?.events, let draft = records[id]?.draft else { return }
        // queueDropped结束的是本轮内存队列；主机可能已在前面的 pendingQueue
        // 快照中把同一消息重新放回持久队列。只恢复不再留在队列里的 ID。
        let stillQueued: Set<UUID>
        if let snapshot = events.last(where: { $0.kind == "pendingQueue" }),
           case let .array(items)? = snapshot.payload?["messages"] {
            stillQueued = Set(items.compactMap { $0["id"]?.stringValue.flatMap(UUID.init(uuidString:)) })
        } else {
            stillQueued = []
        }
        guard let returned = DroppedMessages.returning(
            messages,
            stillQueued: stillQueued,
            from: events,
            to: draft,
            attachment: { attachment($0, in: id) },
        ) else { return }
        records[id]?.draft = returned.draft
        onDraftRestored?(id)
        onUnsentReturned?(id, returned)
    }

    /// `urgent`: written at once rather than after the interval; see `persist`.
    @objc dynamic private func changed(_ id: UUID, urgent: Bool = true) {
        persist(id, urgent: urgent); onChange?()
    }

    /// Writes `id`, atomically and off the main thread (`ChatStore`). An
    /// `urgent` save goes now, or as soon as the write under way ends; any
    /// other waits until `saveInterval` after the last write ended.
    @objc dynamic private func persist(_ id: UUID, urgent: Bool = false) {
        guard records[id] != nil else {
            unsaved.remove(id)
            savesDeferred.removeValue(forKey: id)?.cancel()
            return
        }
        if saving.contains(id) {
            savesPending.insert(id)
            if urgent {
                savesUrgent.insert(id)
            }
            return
        }
        let due = savedAt[id].map { $0 + Self.saveInterval } ?? .now
        if urgent || due <= .now {
            savesDeferred.removeValue(forKey: id)?.cancel()
            write(id)
        } else if savesDeferred[id] == nil {
            savesDeferred[id] = Task { [weak self] in
                try? await Task.sleep(until: due)
                guard !Task.isCancelled, let self else { return }
                savesDeferred[id] = nil
                write(id)
            }
        }
    }

    /// Writes every conversation whose save is waiting for its interval,
    /// before the app is suspended; `drained` is called once none is being
    /// written.
    @objc dynamic func saveNow(drained: @escaping () -> Void) {
        for id in Set(savesDeferred.keys).union(savesPending) {
            persist(id, urgent: true)
        }
        savesDrained.append(drained)
        drainSaves()
    }

    @objc dynamic private func drainSaves() {
        guard saving.isEmpty else { return }
        let drained = savesDrained
        savesDrained = []
        drained.forEach { $0() }
    }

    @objc dynamic private func write(_ id: UUID) {
        guard records[id] != nil else {
            unsaved.remove(id)
            return
        }
        saving.insert(id)
        revision += 1
        let revision = revision
        Task { [store, weak self] in
            guard let self else { return }
            guard let record = records[id] else {
                saving.remove(id)
                drainSaves()
                return
            }
            // A conversation whose events were never read is saved as its head
            // alone, with the count its file holds; writing an empty event list
            // would be writing the history away.
            let writesEvents = !unloadedEvents.contains(id)
            if writesEvents { eventCounts[id] = record.events.count }
            let eventCount = eventCounts[id]
            do {
                try await store.save(
                    record,
                    revision: revision,
                    writesEvents: writesEvents,
                    eventCount: eventCount,
                )
                saved(id)
            } catch {
                unsaved.insert(id)
                onSaveFailure?(error)
            }
            saveEnded(id)
        }
    }

    /// Writes what changed while `id` was being written.
    @objc dynamic private func saveEnded(_ id: UUID) {
        saving.remove(id)
        savedAt[id] = .now
        if savesPending.remove(id) != nil {
            persist(id, urgent: savesUrgent.remove(id) != nil)
        }
        drainSaves()
    }

    /// Writes again every conversation a failed save left in memory only.
    @objc dynamic func retryUnsaved() {
        for id in unsaved {
            persist(id, urgent: true)
        }
    }

    @objc dynamic private func saved(_ id: UUID) {
        guard unsaved.remove(id) != nil else { return }
        onSaveRecovered?()
        retryUnsaved()
    }

    // MARK: - 发送失败自动恢复

    /// 哪些原因会触发自动切换。只有模型真正用不了的情况才切：账号无效、
    /// 余额不足、被限流、服务商故障、上下文放不下。`offline`（没有网络）
    /// 从不切换：换一个账号的模型也发不出去。普通超时和网络抖动也不切——
    /// 模型本身可用，换一个纯属白折腾；开「超时重试」的由重试兜底。
    private static let switchableReasons: Set<ApelinError.Reason> = [
        .authentication, ApelinError.Reason(rawValue: "accessDenied"), .quota, .rateLimit, .server, .contextOverflow,
    ]

    /// 一个候选的去重键：同一轮里已经试过、又失败的模型不再试。
    private static func candidateKey(_ selection: ComposerModelSelection) -> String {
        AccountPreferences.storageKey(provider: selection.provider, storeID: selection.storeID) + "/" + selection.model
    }

    /// 一轮里自动切换的上限：候选逐个试，全失败才停下等读者。没有余额的
    /// 账号常不止一个，只切一次会落在另一个同样没余额的模型上。
    private static let maxAutoSwitches = 3
    /// 每轮自动切换已试的次数，随新一轮消息清零。
    private var autoSwitchAttempts: [UUID: Int] = [:]
    /// 每轮当前模型已用掉的“切换前即时重试”次数，切到下一个模型时清零。
    private var autoRetriesBeforeSwitch: [UUID: Int] = [:]
    /// 每轮自动切换已经试过又失败的模型，`candidateKey` 的集合。
    private var autoSwitchTried: [UUID: Set<String>] = [:]

    /// 一轮里最后一次收到事件的时间，看门狗据此判断「没有反应」。
    private var lastActivity: [UUID: Date] = [:]
    /// 每个会话正在跑的看门狗，新一轮开始或被停止时取消旧的。
    private var stallWatchdogs: [UUID: Task<Void, Never>] = [:]
    /// 每轮没反应多久算失败。请求已经发出、对端却什么都不回时，运行时不报错，
    /// 只沉默——没有这条判据，自动切换永远不会被触发。
    private static let stallSeconds: TimeInterval = 60

    /// `follow` 读到本轮新事件里的 `error` 时调用。按原因与两个自动开关决定
    /// 切换模型还是超时重试；只处理新到的 error，历史回放不传进来，也不会
    /// 让旧失败重发文本。同一轮的自动切换有次数上限：候选逐个试，试过的
    /// 不再试，全失败才停下——只切一次会落在另一个同样没余额的模型上。
    private func handleAutoRecovery(in id: UUID, realtime: [TaskEvent]) {
        // 每轮恢复的额度现在按「试过的次数」计，而不是一次性的开关。
        let attempts = autoSwitchAttempts[id] ?? 0
        guard attempts < Self.maxAutoSwitches else { return }
        // 这一条对话自己的设置：它开着的对话（子代理）继承，除非自己另设。
        let policy = AutoAssistantPolicy.current(for: id)
        let canSwitch = policy.switchOnFailure
        let canRetry = policy.retryOnTimeout
        guard canSwitch || canRetry else { return }
        // 分类不出的失败（reason 为 nil）也触发切换：提供商的话术常常
        // 落不进任何一类，余额不足正是最常见的。离线仍不触发：换模型没用。
        // 网络抖动（.network）不切——换模型没用，由重试兜底。请求本身
        // 被拒（.invalidRequest，如模型名写错、参数不合法）也不切：换个
        // 模型大概率照样被拒，白白消耗一轮切换额度。
        // 压缩期间 sending 全是尚未投递的草稿，不能把它们当成失败消息重发。
        guard manualCompactions[id]?.task == nil, delayedDeliveries[id] == nil,
              let failure = realtime.last(where: { $0.kind == "error" }) else { return }
        let reason = failure.payload?["reason"]?.stringValue.map(ApelinError.Reason.init(rawValue:))
        guard reason != .offline, reason != .invalidRequest else { return }
        // 只有仍留在 sending 里的草稿才还没被主机收下，才谈得上重发。
        // 流式输出中途才失败的消息已被主机收下并从 sending 移走，此时的
        // 恢复对象是本轮最后一条用户消息：切换后把它重新问一遍。
        let drafts = records[id]?.sending ?? []
        var midRunDraft: ComposerDraft?
        if drafts.isEmpty {
            // 流式输出中途才失败的消息已被主机收下并从 sending 移走。此时的
            // 恢复对象是本轮最后一条用户消息：切换后把它重新问一遍。找不回
            // 原文（事件缺失、已被清理等）就什么都不发——自动编一句「继续」
            // 既会重复入列，任务还没开始时模型也不认识它，只会再失败一轮。
            if let messageID = lastUserMessageID(before: failure, in: id),
               let text = records[id]?.events
                   .last(where: { ChatTranscript.userMessageID(of: $0) == messageID })?
                   .payload?["text"]?.stringValue,
               !text.isEmpty
            {
                midRunDraft = ComposerDraft(id: messageID, text: text)
            }
        }
        let draftIDs = Set(drafts.map(\.id))
        // 未知原因（nil）与明确的「模型用不了」都切换；.network 不切。
        let shouldSwitch = canSwitch && (reason.map(Self.switchableReasons.contains) ?? true)
        let shouldRetry = canRetry && reason == .timeout
        guard shouldSwitch || shouldRetry else { return }

        let transition = showTransition(.retrying, in: id)
        Task { [weak self] in
            guard let self else { return }
            defer { self.showTransition(nil, in: id, token: transition) }
            if shouldSwitch {
                // 事件路径同样先即时重试当前模型，次数用尽后才切换模型。
                let wanted = AutoAssistantPolicy.current(for: id).retriesBeforeSwitch
                let used = self.autoRetriesBeforeSwitch[id, default: 0]
                if let current = ComposerModelSelection.selection(for: id), used < wanted {
                    self.autoRetriesBeforeSwitch[id] = used + 1
                    if let midRunDraft {
                        await self.sendAgain(midRunDraft, to: id, selection: current)
                    } else {
                        await self.resend(draftIDs, in: id, selection: current)
                    }
                    return
                }
                let tried = self.autoSwitchTried[id] ?? []
                var current = ComposerModelSelection.selection(for: id)
                while self.autoSwitchAttempts[id, default: 0] < Self.maxAutoSwitches {
                    guard let next = await self.firstAvailableModel(around: current, skipping: tried)
                    else { return }
                    current = next
                    self.autoSwitchAttempts[id, default: 0] += 1
                    self.autoRetriesBeforeSwitch[id] = 0
                    self.autoSwitchTried[id, default: []].insert(Self.candidateKey(next))
                    ComposerModelSelection.choose(next, for: id)
                    ComposerModelSelection.rememberSelection(next)
                    if self.composerTransitions[id]?.token == transition {
                        self.showTransition(.switching, in: id, token: transition)
                    }
                    _ = await self.configureModel(id, selection: next)
                    if self.composerTransitions[id]?.token == transition {
                        self.showTransition(.retrying, in: id, token: transition)
                    }
                    if let midRunDraft {
                        // 消息已被主机收下，不能走 resend；保留原 id 重新
                        // prompt，主机对同一条消息再答一遍，不会重复入列。
                        await self.sendAgain(midRunDraft, to: id, selection: next)
                    } else {
                        await self.resend(draftIDs, in: id, selection: next)
                    }
                    // 重发成败由下一轮事件与错误驱动：成功就结束，又失败
                    // 会带着更新过的 attempt 计数再进这里，换下一个候选。
                    return
                }
                return
            }
            // 没有可切换的候选，且是超时并开启了重试：等设置的秒数再用原模型重发。
            if shouldRetry {
                let delay = AutoAssistantPolicy.current(for: id).retryDelaySeconds
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, self.records[id] != nil else { return }
                await self.resend(draftIDs, in: id, selection: ComposerModelSelection.selection(for: id))
            }
        }
    }

    /// 只重发 `ids` 中此刻仍在 `sending` 里的草稿：等待的 10 秒里用户可能
    /// 停止或撤回，那些不再算待发。
    private func resend(_ ids: Set<UUID>, in id: UUID, selection: ComposerModelSelection?) async {
        let pending = records[id]?.sending?.filter { ids.contains($0.id) } ?? []
        for draft in pending {
            guard !Task.isCancelled, records[id] != nil else { return }
            await sendAgain(draft, to: id, selection: selection)
        }
    }

    /// 自动恢复仍属于独立的在途发送；Stop 能撤销它，迟到回执沿用 send 的取消检查。
    /// 不重新 submit 已被接收的消息，也不在失败时重复恢复已入历史的草稿。
    private func sendAgain(_ draft: ComposerDraft, to id: UUID, selection: ComposerModelSelection?) async {
        guard !Task.isCancelled, records[id] != nil else { return }
        let pending = PendingSend(chat: id, draft: draft.id)
        pendingSends.append(pending)
        defer { pendingSends.removeAll { $0 === pending } }
        do {
            try await send(draft, to: id, selection: selection, pending: pending)
            pending.end(.success(()))
        } catch {
            pending.end(.failure(error))
        }
    }

    /// 流式输出中途失败时，本轮最后一条用户消息的 id：自动恢复用它找到
    /// 要重新问的原文。只在失败事件之前（含同 seq）的 prompt / steer /
    /// queued 里找，避免把失败之后用户又发的新消息卷进来。
    private func lastUserMessageID(before failure: TaskEvent, in id: UUID) -> UUID? {
        guard let events = records[id]?.events else { return nil }
        return events
            .filter { $0.seq <= failure.seq }
            .compactMap(ChatTranscript.userMessageID(of:))
            .last
    }

    // 只从上次测速成功的模型里选，按快到慢；失败模型即使留在结果页
    // 也不会进候选，免得切到一个同样用不了的模型。`skipping` 是本轮
    // 已经试过又失败的键，随新一轮清零——失败记忆只限本轮。
    // 没有测速结果时（从没测过、结果被清、重启后失效）退到目录里
    // 登录账号的模型：否则自动切换在这种设备上永远静默失效。
    private func firstAvailableModel(
        around current: ComposerModelSelection?,
        skipping tried: Set<String> = [],
    ) async -> ComposerModelSelection? {
        guard !Task.isCancelled else { return nil }
        for result in MeasurementStore.load().results where result.success {
            let selection = result.selection
            guard !ModelExclusions.isModelExcluded(selection.provider, model: selection.model) else { continue }
            if let current, Self.candidateKey(current) == Self.candidateKey(selection) { continue }
            guard !tried.contains(Self.candidateKey(selection)) else { continue }
            return selection
        }
        return await catalogFallback(around: current, skipping: tried)
    }

    /// 测速结果缺失时的候选：目录里已登录账号的模型，排除隐藏、排除与
    /// 当前相同的那个，按账号顺序逐个给。
    private func catalogFallback(
        around current: ComposerModelSelection?,
        skipping tried: Set<String>,
    ) async -> ComposerModelSelection? {
        guard let listed = try? await ApelinService.app.agentAccountsWithKnownModels() else { return nil }
        for account in listed {
            guard account.signedIn else { continue }
            for model in account.models ?? [] {
                guard !EnabledModels.hiddenIDs(for: account.provider, storeID: account.storeID).contains(model),
                      !ModelExclusions.isModelExcluded(account.provider, model: model)
                else { continue }
                let selection = ComposerModelSelection(
                    provider: account.provider,
                    storeID: account.storeID,
                    model: model,
                    supportedEfforts: account.reasoningEfforts?[model] ?? [],
                    supportedTiers: account.serviceTiers?[model],
                )
                if let current, Self.candidateKey(current) == Self.candidateKey(selection) { continue }
                guard !tried.contains(Self.candidateKey(selection)) else { continue }
                return selection
            }
        }
        return nil
    }

    private func imageMIME(_ data: Data) -> String {
        data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
    }
}

private extension DataFolder {
    /// Removes a temporary conversation's one real directory directly inside
    /// `Temporary/`, as `removeProject` does a project's: links inside it are
    /// removed, never followed.
    func removeTemporaryFolder(of id: UUID) throws {
        let folder = root.appendingPathComponent("Temporary/" + id.uuidString)
        var metadata = stat()
        if lstat(folder.path, &metadata) != 0 {
            if errno == ENOENT {
                return
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_mode & S_IFMT == S_IFDIR,
              let rootPath = CanonicalPath.resolve(root.path),
              CanonicalPath.resolve(folder.path) == rootPath + "/Temporary/" + id.uuidString
        else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try FileManager.default.removeItem(at: folder)
    }
}
