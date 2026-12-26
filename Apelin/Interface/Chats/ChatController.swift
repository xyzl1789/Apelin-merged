import ApelinCore
import ApelinProtocol
import ListViewKit
import SnapKit
import SPIndicator
import UIKit
import notify
import os

/// 同一流式批次安装完毕后再布局一次，保留列表原有的逐行失效机制。
private final class ChatMessageList: ListView<ChatMessage> {
    @objc dynamic private var defersLayout = false
    @objc dynamic var onContentLayout: (() -> Void)?

    @objc dynamic var hasActiveReaderScroll: Bool {
        isTracking || isDragging || isDecelerating
    }

    func updateRows(_ rows: [ChatMessage], at indices: [Int]) {
        guard let first = indices.first else { return }
        if indices.count == 1 {
            update(rows[first])
            return
        }
        let wasDeferring = defersLayout
        defersLayout = true
        defer {
            defersLayout = wasDeferring
            if !wasDeferring {
                setNeedsLayout()
                layoutIfNeeded()
            }
        }
        for index in indices { update(rows[index]) }
    }

    override func layoutContent() {
        guard !defersLayout else { return }
        super.layoutContent()
        onContentLayout?()
    }

    override func enqueueReusableRowView(_ view: ListRowView, forRegistrationAt index: Int) {
        (view as? ChatMessageRow)?.discardEstimatedHeight()
        super.enqueueReusableRowView(view, forRegistrationAt: index)
    }
}

/// The conversation page, the detail column's root while one is picked.
/// There is one, made once: picking another conversation hands it that
/// conversation (`use(_:)`), which rolls the title on the bar to the new
/// name, replaces the message list and restores that conversation’s draft.
/// Each conversation gets a fresh list and its own scrolling state.
///
/// The messages fill the page across its safe area; the composer sits at
/// its foot, on the keyboard when it is up, no wider than 750 pt and centred
/// in the safe area, and the list scrolls clear of it. Each side keeps its
/// own inset: a vertical bar (iPhone Duo) takes one side and not the other.
final class ChatController: UIViewController {
    /// The conversation shown, nil until the first is picked.
    private(set) var chat: ChatSummary?

    /// 文件读取与流式输出都可能触发列表更新，手势期间使用同一判断。
    private var readerIsMoving: Bool {
        messageList.isDragging || messageList.isDecelerating || messageRuler.isScrubbing
    }

    var runtime: ChatRuntime! {
        didSet {
            runtime?.onComposerTransition = { [weak self] id, result in
                guard let self else { return }
                self.runtime.activityIcons.update(self.runtime, ids: [id])
                guard chat?.id == id else { return }
                self.refreshTaskStatus(for: id, transcript: self.runtime.transcript(id),
                                       request: self.runtime.pendingApproval(in: id), localResult: result)
                self.refreshStatusOnly()
            }
            runtime?.onSignal = { [weak self] signal in self?.playChatSignal(signal) }
            runtime?.onDisplayFilesChanged = { [weak self] id in
                guard let self, chat?.id == id else { return }
                needsFileRefresh = true
                guard !readerIsMoving else { return }
                refreshRuntime()
            }
        }
    }
    /// Delete Conversation… in the `…` menu: the sidebar asks and deletes,
    /// as its own Delete does.
    var onDelete: ((UUID) -> Void)?
    var onSelectHistoryChat: ((ChatSummary) -> Void)?
    /// A conversation to show instead, picked as the sidebar picks one: a
    /// fork Fork from Here made.
    var onOpenChat: ((ChatSummary) -> Void)?
    var onOpenGit: (() -> Void)?
    var onNewChat: (() -> Void)?
    private let titleView = ChatTitleView()
    @objc dynamic private weak var conversationSheet: ChatHistorySheetController?
    private var radarStates: [UUID: ChatRuntime.RadarState] = [:]
    private var messageList = ChatMessageList(frame: .zero)
    @objc dynamic private var openingQueueEditor = false
    private let flight = ChatFlight()
    private let medal = ChatMedalBanner()
    private let composer = ComposerView()
    private var taskDisplay = ChatTaskDisplay()
    private var taskDisplayCache: [UUID: ChatTaskDisplay] = [:]
    private var projectedTask: ChatTaskDisplay.Snapshot?
    private var visibleTask: ChatTaskDisplay.Snapshot? {
        guard historyPreviewRows.isEmpty else { return nil }
        if let historyWindow, historyWindow.upperBound != displayedTail?.upperBound { return nil }
        return taskDisplay.snapshot
    }
    /// 装饰动作不能抢读者的滚动，也不能把历史回放当成正在跟随的输出。
    @objc dynamic private var allowsTaskEffects: Bool {
        guard let chat, viewIfLoaded?.window != nil, ConversationNotices.shared.visibleChat === self,
              UIApplication.shared.applicationState == .active, ForegroundBackground.isActuallyVisible,
              !UIAccessibility.isReduceMotionEnabled, !isSwitchingChat, !isResizingProcess,
              !isReadingPanel, visiblePausedThought == nil, !readerIsMoving, !messageList.hasActiveReaderScroll,
              !searchBarTopShown, presentedViewController == nil, historyPreviewRows.isEmpty,
              runtime.records[chat.id]?.replay == nil, runtime.historyIsReady(chat.id) else { return false }
        return historyWindow == nil || historyWindow?.upperBound == displayedTail?.upperBound
    }

    @objc dynamic private var taskEffectsSince = Date()
    @objc dynamic private weak var streamingRow: ChatMessageRow?
    @objc dynamic private weak var finishingTask: ChatTaskStatusRow?
    @objc dynamic private weak var finishingReply: ChatMessageRow?

    @objc dynamic private func checkMotionVisibility() {
        if !ForegroundBackground.isActuallyVisible { resetTaskEffects() }
    }

    @objc dynamic private func resetTaskEffects() {
        taskEffectsSince = Date()
        medal.cancelBadge()
        flight.cancelFlight()
        streamingRow?.endStreamAccents(animated: false)
        streamingRow = nil
        finishingTask?.stopTurnCelebration()
        finishingReply?.stopReplyCelebration()
        finishingTask = nil
        finishingReply = nil
        if let turn = projectedTask?.turn, projectedTask?.phase.terminal == false {
            let id = ChatTranscript.rowID(forTask: turn)
            (messageList.rowView(for: id) as? ChatTaskStatusRow)?.suspendEffects()
        }
    }

    private func finishTaskEffects(_ cue: (turn: UUID, status: UUID, reply: UUID?)) {
        guard ChatMotion.allows(.finish), allowsTaskEffects, !needsInitialScroll, historyWindow == nil,
              holdsLatestMessage || distanceFromLatestMessage <= 2,
              (messageList.rowView(for: cue.status) as? ChatTaskStatusRow)?.window != nil else { return }
        let list = messageList
        let since = taskEffectsSince
        // 等列表把新帧交给已上屏的行。不请求滚动，也不为未显示的行排队。
        DispatchQueue.main.async { [weak self, weak list] in
            guard let self, let list, self.messageList === list, self.taskEffectsSince == since,
                  self.allowsTaskEffects, self.historyWindow == nil,
                  let row = list.rowView(for: cue.status) as? ChatTaskStatusRow, row.window != nil,
                  list.bounds.inset(by: list.adjustedContentInset).intersects(list.rectForRow(with: cue.status)) else { return }
            self.finishingTask = row
            row.celebrateTurn(cue.turn)
            if let id = cue.reply, let reply = list.rowView(for: id) as? ChatMessageRow,
               list.bounds.inset(by: list.adjustedContentInset).intersects(list.rectForRow(with: id)) {
                self.finishingReply = reply
                reply.celebrateReply(id)
            }
        }
    }

    private weak var displayedManualJob: ManualCompaction?
    private let topBlur = ChatTopBlurView()
    private let pluginBannerView = PluginGlobalBannerView()
    private let pinControl = ChatPinButton(frame: CGRect(x: 0, y: 0, width: 34, height: 44))
    @objc dynamic private lazy var liveActivityPinButton = UIBarButtonItem(customView: pinControl)
    private let radar = ChatRadarView(frame: CGRect(x: 0, y: 0, width: 36, height: 44))
    @objc dynamic private(set) lazy var radarBarButtonItem = UIBarButtonItem(customView: radar)
    /// 没有消息的对话开场时，在输入框上方空白区中央显示的那行字。
    private let welcome = ChatWelcomeView()
    /// 在所有内容之下：读者选的纸或图片，画在消息列表和输入框下面，
    /// 这两者在可以透明的地方保持透明。
    private let chatBackground = ChatBackgroundView()
    /// A tap on the page, anywhere the composer is not, puts the keyboard
    /// away; the tap still reaches what it landed on.
    private let keyboardDismissTap = UITapGestureRecognizer()
    private let latestMessageButton = UIButton(type: .system)
    @objc dynamic private weak var pausedThought: ChatThoughtRow?
    @objc dynamic private var latestButtonTargetsThought = false
    /// One tick per message the reader sent, at the list's trailing edge
    /// while it scrolls: dragged, it moves the list between them.
    private let messageRuler = ChatMessageRuler()
    /// Over the page while the rail is dragged: the transcript softens a
    /// little and the card beside the finger is the one thing left sharp.
    /// Decoration only, so it takes no touch and says nothing to VoiceOver.
    /// The lightest material: the page must stay readable under it, since the
    /// reader is still looking for the message they are dragging to.
    private let rulerVeil = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private func showTimeline(_ timeline: TurnTimeline?) {
        guard let timeline, !timeline.steps.isEmpty, presentedViewController == nil else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let page = UINavigationController(rootViewController: TurnTimelineController(timeline))
        page.modalPresentationStyle = .pageSheet
        page.sheetPresentationController?.detents = [.medium(), .large()]
        page.sheetPresentationController?.prefersGrabberVisible = true
        present(page, animated: true)
    }

    private weak var tracePage: TraceController?
    /// Builds the rows again once a running turn has gone quiet.
    private let quietWatch = ChatQuietWatch()
    /// While the page is up, asks the host whether this conversation is running
    /// again: a report delivered after the last run ended starts a new task the
    /// app never attached to, so the row said finished while the agent worked
    /// and the reply only arrived on the next open. Only while visible.
    private var runReconcile: Task<Void, Never>?

    /// The shown conversation's rows as last applied.
    private var messages: [ChatMessage] = []
    /// 列表最后收到的可见投影，用来定位流式批次只改了哪些行。
    private var shownRows: [ChatMessage] = []
    /// The message the shown conversation's latest turn started with; a
    /// different one starts a new turn.
    private var turnMessage: UUID?
    /// The turn whose output the list follows. A reader who scrolls away
    /// clears it; returning to the latest message can resume it.
    private var followedTurn: UUID?
    /// 自动压缩请求仍在等待；防重快照保存在会话记录，不随页面销毁丢失。
    private var autoCompacting: Set<UUID> = []
    private var autoCompactAttempt: [UUID: UUID] = [:]
    /// 文件检查、读取与解码都交给后台 actor；主线程仅持有当前会话的显示值。
    private lazy var todoReader = ChatTodoReader(root: DataFolder.app.root)
    private var todoLoadTask: Task<Void, Never>?
    private var todoLoadGeneration = UUID()
    private var todoSessionID: String?
    private var todoList = TodoList()
    @objc dynamic private var todoRefreshPending = false
    /// The request the composer shows in place of the input, and the
    /// conversation its Stop stops. Each change to either lays the whole
    /// window out on the composer's spring, so the composer is told only of
    /// a change, never again on every streamed batch.
    private var shownApproval: ChatMessage?
    /// A root request whose owner check is on screen: a second tap on
    /// Approve does not ask again.
    private var checkingOwner: UUID?
    private var stoppableChat: UUID?
    /// Last composer working state written to the conversation journal; avoids
    /// one diagnostic line for every streamed event refresh.
    private var loggedComposerWorkingState: String?
    private var historyLoadTask: Task<Void, Never>?
    private var rulerJumpTask: Task<Void, Never>?
    private var historyPreviewRows: [ChatMessage] = []
    private var needsFileRefresh = false
    private var historyLoadGeneration = UUID()
    private var pendingOpeningChat: UUID?
    private var openingPresentationReady = false
    /// While `use(_:)` swaps another conversation in: nothing animates, and
    /// the list's opening scroll waits for its rows.
    private var isSwitchingChat = false
    /// The keyboard waits for the page to be on screen (`beginTyping`).
    private var typesOnAppear = false
    /// Conversations whose queued messages went back to the composer, said
    /// once the reader sees them (`sayUnsent`).
    private var unsent: [UUID: (messages: Int, attachmentsLeftOut: Int)] = [:]
    private var needsInitialScroll = false
    /// Keeps the latest message above the composer as rows are measured
    /// during streaming, opening, and width changes, until the reader leaves.
    private var holdsLatestMessage = false
    @objc dynamic private var isHoldingLatestMessage = false
    @objc dynamic private var latestMessageHoldScheduled = false
    @objc dynamic private var latestMessageDisplayLink: CADisplayLink?
    /// 只在读者点“回到底部”时采集这一段的布局测量统计。
    private var latestScrollDiagnosticStarted: CFTimeInterval?
    private var latestScrollDiagnosticLayoutPasses = 0
    private var latestScrollDiagnosticArmed = false
    private var latestScrollDiagnosticTimeout: DispatchWorkItem?

    @MainActor
    private final class LatestMessageFrameTarget: NSObject {
        @objc dynamic weak var controller: ChatController?

        @objc dynamic func advanceLatestMessage(_ link: CADisplayLink) {
            guard let controller else {
                link.invalidate()
                return
            }
            controller.advanceLatestMessage(link)
        }
    }
    /// A process disclosure owns the viewport until its new height settles.
    @objc dynamic private var isResizingProcess = false
    /// Where a reader elsewhere in the conversation was when the page last
    /// changed width: the row at the top of what they saw, under the bar,
    /// and how far into it. The rows wrap again, and a long reply grows or
    /// shrinks around the line the reader was on, so the list is put back
    /// at the same point in that row rather than at the same offset.
    private var readingPlace: (row: ChatMessage.ID, fraction: CGFloat)?
    private var lastLayoutWidth: CGFloat = 0
    /// nil 表示列表正在显示实时尾页。历史页位置是按交付轮次计的半开区间。
    private var historyWindow: Range<Int>?
    private var displayedTail: Range<Int>?
    private var isPagingHistory = false
    private var holdsHistoryTop = false
    private var holdsHistoryBottom = false
    /// The rail's entries whose messages the list is showing, in order: what
    /// the top of the page can be read against.
    private var loadedRulerIndices: [Int] = []
    private var modelLoader: Task<Void, Never>?
    private let modelAccounts = SharedModelLoad<[String: [String]], [AgentAccount]>()
    @objc private dynamic weak var modelSheet: ComposerChoiceSheet?
    private static let modelLogger = Logger(subsystem: "wiki.qaq.apelin", category: "ModelPicker")
    private var selectionCheck: Task<Void, Never>?
    private var attachmentImport: ComposerAttachmentImport?
    private var importingShareIDs = Set<UUID>()
    private var skillsLoaded = false
    private var skillsLoading = false
    private var checkingWorkflow = false
    /// The rewrite in flight, so a second tap stops it rather than racing it.
    private var rewriteTask: Task<Void, Never>?

    private var attachmentHeightLimit: CGFloat {
        (view.window?.bounds.height ?? view.bounds.height) * 0.3
    }

    /// The scale a message row measures and lays out its images at.
    private var displayScale: CGFloat {
        (view.window ?? view).traitCollection.displayScale
    }

    init() {
        super.init(nibName: nil, bundle: nil)
        navigationItem.titleView = titleView
        navigationItem.largeTitleDisplayMode = .never
        let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: nil)
        more.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self, weak more] completion in
            guard let self, let more, let chat else { completion([]); return }
            ChatActions.menu(
                for: chat,
                runtime: runtime,
                from: self,
                anchor: more,
                onOpenGit: { [weak self] in self?.onOpenGit?() },
                onNewChat: { [weak self] in self?.onNewChat?() },
                onShowTeam: { [weak self] in self?.showTeam() },
                onPrepareDistribution: { [weak self] prompt in self?.sendPrompt(prompt) },
                onDelete: { [weak self] id in self?.onDelete?(id) },
                completion: { [weak self] items in
                    var items = items
                    var payload: [String: JSONValue] = [:]
                    payload["chatID"] = .string(chat.id.uuidString)
                    if let project = chat.projectName { payload["project"] = .string(project) }
                    items = LurosPluginUISlotManager.shared.applyMenuMutations(
                        slot: "chat.more", to: items, from: self, contextPayload: payload
                    )
                    if let self {
                        items.insert(self.workflowMenu(chat.id, project: chat.projectName), at: 0)
                        items.insert(self.modelGroupAction(), at: 1)
                    }
                    completion(items)
                },
            )
        }])
        more.accessibilityLabel = String(localized: "More")
        pinControl.addTarget(self, action: #selector(toggleLiveActivityPin), for: .touchUpInside)
        navigationItem.rightBarButtonItems = [more, radarBarButtonItem, liveActivityPinButton]
        updateLiveActivityPinButton()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        ChatMotion.observePower()
        NotificationCenter.default.addObserver(self, selector: #selector(checkMotionVisibility), name: ForegroundBackground.changed, object: nil)
        for name in [ChatMotion.changed, UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification,
                     ForegroundBackground.becameVisible, UIAccessibility.reduceMotionStatusDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(resetTaskEffects), name: name, object: nil)
        }
        view.backgroundColor = .pageBackground
        // iOS 26 之前导航栏自己的底色会盖住滚到它下面的消息，形成黑白
        // 不透明的一截。聊天页的 topBlur 就是这里的底，让页面延伸到栏下。
        if #unavailable(iOS 26) {
            let clear = UINavigationBarAppearance()
            clear.configureWithTransparentBackground()
            clear.shadowColor = .clear
            navigationItem.standardAppearance = clear
            navigationItem.scrollEdgeAppearance = clear
            navigationItem.compactAppearance = clear
        }
        chatBackground.frame = view.bounds
        chatBackground.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(chatBackground)
        reloadBackground()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(reloadBackground),
            name: ChatBackground.changed,
            object: nil,
        )

        // The keyboard goes when the page is tapped anywhere but on the
        // composer. `cancelsTouchesInView` stays false, so the tap still
        // does what it was aimed at — a row, a button, a link.
        keyboardDismissTap.cancelsTouchesInView = false
        keyboardDismissTap.delegate = self
        keyboardDismissTap.addTarget(self, action: #selector(dismissKeyboardOnTap))
        view.addGestureRecognizer(keyboardDismissTap)

        replaceMessageList()
        view.addSubview(topBlur)

        composer.delegate = self
        titleView.onTap = { [weak self] in self?.presentConversationHistory() }
        radar.onRadar = { [weak self] in self?.presentConversationCenter(.radar) }
        radar.onGalaxy = { [weak self] in self?.presentConversationCenter(.galaxy) }
        composer.queuePanel.onSteer = { [weak self] message in self?.changeQueue(.steer, messageID: message.id) }
        composer.queuePanel.onRemove = { [weak self] message in self?.changeQueue(.delete, messageID: message.id) }
        composer.queuePanel.onEdit = { [weak self] message in self?.editPendingMessage(message) }
        composer.queuePanel.onReorder = { [weak self] order in self?.changeQueue(.reorder, order: order) }
        composer.queuePanel.onResume = { [weak self] in self?.changeQueue(.resume) }
        composer.approvalSection.onDecision = { [weak self] request, decision, note in
            guard let self, let chat else { return }
            Task { await self.decide(request, decision, note: note, in: chat.id) }
        }
        composer.approvalSection.onAnswer = { [weak self] request, answer in
            guard let self, let chat else { return }
            Task { await self.answer(request, answer, in: chat.id) }
        }
        composer.approvalSection.onAnswerOther = { [weak self] request, chosen in
            guard let self, let chat else { return }
            askForOwnAnswer(to: request, chosen: chosen, in: chat.id)
        }
        composer.modelBar.onEffortTapped = { [weak self] in self?.presentEffortSheet() }
        composer.modelBar.onTierTapped = { [weak self] in self?.presentTierSheet() }
        composer.modelBar.onBalanceTapped = { [weak self] in self?.presentBalanceSheet() }

        composer.onModeChanged = { [weak self] mode in
            // The store is what the next prompt reads, and it is this
            // conversation's own entry, never the app's: the pill has already
            // taken its own colour, and this writes what it took where the run
            // that leaves from this page will find it.
            guard let self else { return }
            ComposerModeStore.set(mode, for: self.chat?.id)
            // 正在运行的一轮不受打扰，但排在它后面的消息以这个模式开始：
            // 队列的下一轮没有提示可携带模式，所以现在告知会话。
            guard let id = self.chat?.id else { return }
            let runtime = self.runtime
            Task { await runtime?.setRunMode(mode, in: id) }
        }
        composer.onCompactContext = { [weak self] in
            guard let self, let chat else { return }
            switch runtime.manualCompactions[chat.id]?.status {
            case .running?: runtime.cancelManualCompaction(chat.id)
            case .cancelling?, .switching?: break
            case .failed?: runtime.retryManualCompaction(chat.id)
            default: ChatActions.askToCompact(for: chat.id, runtime: runtime, from: self)
            }
        }
        composer.todoPanel.onHide = { [weak self] in self?.confirmHideTodoList() }
        composer.onRunCommand = { [weak self] command, arguments in
            guard let self else { return }
            command.run(arguments: arguments, in: self)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateModelSelection),
            name: .composerModelSelectionChanged,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(accountNamesChanged),
            name: .accountNamesChanged,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(enabledModelsChanged),
            name: .enabledModelsChanged,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(balanceChanged),
            name: .providerBalancesChanged,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(refreshBalancesWhenStale),
            name: UIApplication.didBecomeActiveNotification,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(withdrawNotifications),
            name: ForegroundBackground.becameVisible,
            object: nil,
        )
        NotificationCenter.default.addObserver(self, selector: #selector(accountNamesChanged), name: .modelParametersChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(modelListingChanged(_:)), name: .modelListingChanged, object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sayUnsent),
            name: UIApplication.didBecomeActiveNotification,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applyTransparencyPreferences),
            name: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil,
        )
        updateModelSelection()
        view.addSubview(composer)
        pluginBannerView.isHidden = true
        pluginBannerView.onAction = { [weak self] item in
            Task { @MainActor in
                await LurosPluginUISlotManager.shared.performSlotAction(
                    pluginID: item.pluginID,
                    surface: "banner",
                    targetID: item.bannerID,
                    from: self
                )
            }
        }
        view.addSubview(pluginBannerView)
        pluginBannerView.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide).offset(8)
            make.centerX.equalTo(view.safeAreaLayoutGuide)
            make.width.lessThanOrEqualTo(750)
            make.leading.greaterThanOrEqualTo(view.safeAreaLayoutGuide).offset(16)
            make.trailing.lessThanOrEqualTo(view.safeAreaLayoutGuide).offset(-16)
            make.width.equalTo(view.safeAreaLayoutGuide).offset(-32).priority(.low)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(refreshPluginBanners), name: .apelinPluginUISlotsDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshCommandRows), name: .apelinPluginUISlotsDidChange, object: nil)
        refreshPluginBanners()
        composer.snp.makeConstraints { make in
            if #available(iOS 17.0, *) {
                // Above a keyboard, the gap the bands keep between
                // themselves; without one, the safe area's own edge.
                view.keyboardLayoutGuide.usesBottomSafeArea = false
                make.bottom.lessThanOrEqualTo(view.keyboardLayoutGuide.snp.top).offset(-composer.spacing)
                make.bottom.lessThanOrEqualTo(view.safeAreaLayoutGuide).offset(16)
                make.bottom.equalTo(view.safeAreaLayoutGuide).offset(16).priority(.high)
            } else {
                make.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
            }
            // A floating card, not a band welded to the page's edge: the
            // messages scroll under it on both sides, so the card keeps a
            // margin of its own on each side and sits above the safe area.
            make.centerX.equalTo(view.safeAreaLayoutGuide)
            make.width.lessThanOrEqualTo(750)
            make.leading.greaterThanOrEqualTo(view.safeAreaLayoutGuide).offset(16)
            make.trailing.lessThanOrEqualTo(view.safeAreaLayoutGuide).offset(-16)
            make.width.equalTo(view.safeAreaLayoutGuide).offset(-32).priority(.low)
        }
        addWelcome()

        latestMessageButton.configuration = Self.latestButtonConfiguration(
            reduceTransparency: UIAccessibility.isReduceTransparencyEnabled
        )
        latestMessageButton.accessibilityLabel = String(localized: "Scroll to latest message")
        latestMessageButton.isHidden = true
        latestMessageButton.alpha = 0
        latestMessageButton.addAction(UIAction { [weak self] _ in
            self?.revealLatestFromButton()
        }, for: .touchUpInside)
        let collapsePress = UILongPressGestureRecognizer(
            target: self,
            action: #selector(collapseLatestMessagePressed(_:)),
        )
        collapsePress.cancelsTouchesInView = true
        latestMessageButton.addGestureRecognizer(collapsePress)
        latestMessageButton.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: String(localized: "Collapse all and scroll to latest message")) { [weak self] _ in
                guard let self, self.chat != nil else { return false }
                self.collapseAndRevealLatestMessage()
                return true
            },
        ]
        view.addSubview(latestMessageButton)
        latestMessageButton.snp.makeConstraints { make in
            make.centerX.equalTo(view.safeAreaLayoutGuide)
            make.bottom.equalTo(composer.snp.top).offset(-8)
            make.size.equalTo(44)
        }

        // Under the composer, which the preview card never covers.
        view.insertSubview(messageRuler, belowSubview: composer)
        messageRuler.onScrubBegan = { [weak self] in self?.beginRulerScrub() }
        messageRuler.onScrubCancelled = { [weak self] in
            guard let self else { return }
            setComposerFaded(false)
            setRulerVeil(false)
            messageRuler.setCurrent(rulerIndexAtTop())
            refreshRuntime()
        }
        messageRuler.onSelect = { [weak self] index, settled in
            guard let self else { return }
            // Lifting the finger ends the scrub whether or not the entry it
            // was on is still in the list: the composer and the page come
            // back either way.
            guard settled else { return }
            setComposerFaded(false)
            setRulerVeil(false)
            settleRuler(at: index)
            // 同步手势期间积压的附件与实时状态，后台远跳完成后再变更窗口。
            refreshRuntime()
        }
        // The rail and its card stay above the veil, which is why the rail is
        // brought forward of the composer here: the two never overlap.
        rulerVeil.isUserInteractionEnabled = false
        rulerVeil.isAccessibilityElement = false
        rulerVeil.accessibilityElementsHidden = true
        rulerVeil.alpha = 0
        rulerVeil.isHidden = true
        view.addSubview(rulerVeil)
        view.bringSubviewToFront(messageRuler)
        view.accessibilityCustomRotors = [yourMessagesRotor()]
        applyTransparencyPreferences()
    }

    private static func latestButtonConfiguration(reduceTransparency: Bool) -> UIButton.Configuration {
        var configuration: UIButton.Configuration
        if reduceTransparency {
            configuration = .filled()
            configuration.baseBackgroundColor = .secondarySystemGroupedBackground
        } else if #available(iOS 26, *) {
            configuration = .glass()
        } else {
            configuration = .plain()
            configuration.background.customView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        }
        configuration.image = UIImage(systemName: "chevron.down")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        configuration.baseForegroundColor = .label
        configuration.cornerStyle = .capsule
        return configuration
    }

    @objc private dynamic func applyTransparencyPreferences() {
        let reduced = UIAccessibility.isReduceTransparencyEnabled
        latestMessageButton.configuration = Self.latestButtonConfiguration(reduceTransparency: reduced)
        rulerVeil.effect = reduced ? nil : UIBlurEffect(style: .systemUltraThinMaterial)
        rulerVeil.backgroundColor = reduced ? UIColor.pageBackground.withAlphaComponent(0.92) : .clear
    }

    private func shareBuildArtifact(_ artifactID: String) {
        do {
            let file = try DistributionPackages.artifactFile(id: artifactID)
            let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = view
            sheet.popoverPresentationController?.sourceRect = CGRect(
                x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0,
            )
            present(sheet, animated: true)
        } catch {
            presentNotice(
                title: "Unavailable",
                message: "The package is no longer available. Build it again.",
            )
        }
    }

    private func replaceMessageList() {
        resetTaskEffects()
        projectedTask = nil
        stopLatestMessageMotion()
        // 新列表没有旧投影，不能把首批行当作单行更新。
        shownRows = []
        let contentInset = messageList.contentInset
        let indicatorInset = messageList.verticalScrollIndicatorInsets
        messageList.delegate = nil
        messageList.layer.mask = nil
        messageList.removeFromSuperview()
        messageList = ChatMessageList(frame: .zero)
        messageList.frame = messageListFrame
        messageList.contentInset = contentInset
        messageList.verticalScrollIndicatorInsets = indicatorInset
        messageList.backgroundColor = .clear
        messageList.keyboardDismissMode = .interactive
        messageList.delegate = self
        let list = messageList
        list.onContentLayout = { [weak self, weak list] in
            guard let self, let list, messageList === list else { return }
            recordLatestScrollDiagnosticLayout()
            scheduleLatestMessageHold()
            flight.targetDidLayout()
        }
        messageList.rows {
            ListRow(ChatTaskStatusRow.self)
                .estimatedHeight(ChatTaskStatusRow.height)
                .when { $0.role == .taskStatus }
                .height { _, _ in ChatTaskStatusRow.height }
                .configure { [weak self] row, message, _ in
                    row.allowsEffects = { [weak self] in self?.allowsTaskEffects == true }
                    row.show(message.taskSummary)
                    row.onTimeline = { [weak self] in self?.showTimeline(message.taskSummary?.timeline) }
                }
            ListRow(ChatTurnHeaderRow.self)
                .estimatedHeight(44)
                .when { message in
                    if case .turn = message.role { return true }
                    return false
                }
                .height { message, context in ChatTurnHeaderRow.height(for: message, width: context.width) }
                .configure { [weak self] row, message, _ in
                    row.show(message)
                    // The header opens and folds the turn's process: the
                    // rows are put in or taken out, and the list redraws.
                    row.onToggle = { [weak self] in
                        guard let self else { return }
                        self.resizeProcess(anchoredAt: message.id) {
                            self.showTranscript(self.messages, animated: false)
                        }
                        self.refreshExpandedProcess()
                    }
                }
            ListRow(ChatActivityRow.self)
                .estimatedHeight(60)
                .when { $0.role.isActivity }
                .height { message, context in ChatActivityRow.height(for: message, width: context.width) }
                .configure { [weak self] row, message, _ in
                    row.onThoughtScrollChange = { [weak self] thought in self?.thoughtScrollFollowingChanged(thought) }
                    row.show(message)
                    // The steps were folded or unfolded: the row is measured
                    // again, and what is under it moves, without the list
                    // being rebuilt.
                    row.onToggle = { [weak self] in
                        guard let self else { return }
                        self.resizeProcess(anchoredAt: message.id) {
                            // 点按的视图已经应用展开状态，只失效测量，避免重配打断手势。
                            self.messageList.invalidateLayout(forRowWith: message.id)
                        }
                        self.refreshExpandedProcess()
                    }
                    row.onOpenPage = { [weak self] in
                        guard let self else { return }
                        let page = TraceController(message: message)
                        self.tracePage = page
                        self.presentPageAsFormSheet(page)
                    }
                }
            ListRow(ChatCompactionRow.self)
                .estimatedHeight(64)
                .when { $0.role == .compaction }
                .height { message, context in ChatCompactionRow.height(for: message, width: context.width) }
                .configure { [weak self] row, message, _ in
                    row.show(message)
                    row.onOpen = { [weak self] in
                        self?.presentPageAsFormSheet(ChatCompactionController(summary: message.text))
                    }
                }
            ListRow(ChatCooperationRow.self)
                .estimatedHeight(44)
                .when { $0.isCooperating }
                .height { message, context in ChatCooperationRow.height(for: message, width: context.width) }
                .configure { [weak self] row, message, _ in
                    row.show(message)
                    row.onOpen = { [weak self] in
                        self?.presentPageAsFormSheet(
                            ChatCooperationController(sender: message.sender, text: message.text)
                        )
                    }
                }
            ListRow(ChatPluginCardRow.self)
                .estimatedHeight(220)
                .when { $0.pluginCard != nil }
                .height { message, context in ChatPluginCardRow.height(for: message, width: context.width) }
                .configure { [weak self] row, message, _ in
                    row.show(message)
                    row.onOpenPanel = { [weak self] pluginID in
                        guard let self, let record = PluginStore.shared.pluginRecord(id: pluginID),
                              record.enabled, record.manifest.ui != nil else { return }
                        LurosPluginWebPanelController.present(record: record, from: self) { prompt in
                            NotificationCenter.default.post(name: .apelinOpenPluginCreatorPrompt, object: prompt)
                        }
                    }
                }
            ListRow(ChatMessageRow.self)
                .estimatedHeight(120)
                .height { [weak self] message, context in
                    let list = self?.messageList
                    let isReading = list?.isTracking == true || list?.isDragging == true
                        || list?.isDecelerating == true || self?.isReadingPanel == true
                    return ChatMessageRow.height(
                        for: message,
                        width: context.width,
                        maximumAttachmentHeight: self?.attachmentHeightLimit ?? 0,
                        displayScale: self?.displayScale ?? 0,
                        commandNameRange: message.role == .user ? self?.composer.commands.leading(in: message.text)?.nameRange : nil,
                        mountedRow: isReading ? list?.rowView(for: message.id) as? ChatMessageRow : nil,
                    )
                }
                .configure { [weak self] row, message, _ in
                    let chatID = self?.chat?.id
                    row.attachmentHeightLimit = self?.attachmentHeightLimit ?? 0
                    row.displayScale = self?.displayScale ?? 0
                    let streaming = self?.chat?.isWorking == true && self?.projectedTask?.phase == .replying
                        && self?.projectedTask?.turn == message.turnMessageID && message.turnMessageID != nil
                        && self?.allowsTaskEffects == true
                    if streaming, message.isReply, self?.streamingRow !== row {
                        self?.streamingRow?.endStreamAccents(animated: false)
                        self?.streamingRow = row
                    }
                    row.show(message, isStreaming: streaming,
                             commandNameRange: message.role == .user ? self?.composer.commands.leading(in: message.text)?.nameRange : nil)
                    row.onAttachmentLayoutChanged = { [weak self] in
                        guard let self, chat?.id == chatID else { return }
                        messageList.reconfigureRow(with: message.id)
                        messageList.invalidateLayout(forRowWith: message.id)
                    }
                    // 文档应用或行回收都可能在布局中回调，下一轮只校正原列表。
                    let list = self?.messageList
                    row.onDocumentHeightChange = { [weak self, weak list] in
                        DispatchQueue.main.async { [weak self, weak list] in
                            guard let self, let list, chat?.id == chatID, messageList === list else { return }
                            list.invalidateLayout(forRowWith: message.id)
                        }
                    }
                    row.onPreview = { [weak self] item in
                        self?.previewAttachment(item, companions: message.attachments, paths: message.previewPaths)
                    }
                    row.onCopy = { [weak self, weak row] in
                        self?.copyText(of: message)
                        row?.showCopied()
                    }
                    row.onRetry = { [weak self] in self?.retryFailedTurn(at: message.id) }
                    row.onRewind = { [weak self] in self?.presentRewind(for: message.id) }
                    row.onMore = { [weak self] in self?.presentMessageMenu(for: message.id) }
                    row.onTimeline = { [weak self] in self?.showTimeline(message.turnStats?.timeline) }
                    row.onPreviewImages = { [weak self] images, selectedID in
                        guard let self else { return }
                        if let selected = images.first(where: { $0.id == selectedID }),
                           selected.video != nil || AttachmentWebPreviewController.supports(selected) {
                            previewAttachment(selected, companions: message.attachments, paths: message.previewPaths)
                            return
                        }
                        do {
                            try present(
                                ComposerAttachmentPreview(attachments: images, selectedID: selectedID),
                                animated: true,
                            )
                        } catch {
                            presentNotice(title: "Unable to Preview Attachment", message: error.readableMessage)
                        }
                    }
                    row.onOpenArtifact = { [weak self] artifactID in
                        self?.shareBuildArtifact(artifactID)
                    }
                    row.onOpenDelivery = { [weak self] location in
                        guard let self, chat?.id == chatID else { return }
                        showDeliveredFiles(location)
                    }
                }
        }
        // 在页面自身背景之上、别的东西之下：背景视图留在最底，列表叠在它上面。
        view.insertSubview(messageList, aboveSubview: chatBackground)
        // The composer is another overlay; explicitly identify the list
        // whose scroll position drives the navigation bar's edge treatment.
        setContentScrollView(messageList, for: .top)
        if #available(iOS 26, *) {
            messageList.topEdgeEffect.isHidden = true
        }
        // Top to bottom of the page, so it scrolls under the bar and the
        // composer, but side to side only across the safe area: a row lays
        // itself out across the list's whole width, and a vertical bar's
        // strip is the bar's. The margins inside it still scroll.
        messageList.snp.makeConstraints { make in
            make.top.bottom.equalToSuperview()
            make.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }
    }

    /// Where the constraints put the list: the page, less the safe area's
    /// sides.
    private var messageListFrame: CGRect {
        let insets = view.safeAreaInsets
        return view.bounds.inset(by: UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right))
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        taskEffectsSince = Date()
        refreshPluginBanners()
        ChatPerformance.start()
        ConversationNotices.shared.visibleChat = self
        radar.shown = true
        titleView.setPulseVisible(true)
        withdrawNotifications()
        if typesOnAppear {
            typesOnAppear = false
            composer.beginEditing()
        }
        sayUnsent()
        refreshRuntime()
        refreshConversationCenter(animated: false)
        refreshBalances()
        startBalanceTimer()
        watchRuns()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        radar.shown = false
        titleView.setPulseVisible(false)
        searchLens.cancelLens()
        resetTaskEffects()
        if latestScrollDiagnosticStarted != nil {
            finishLatestScrollDiagnostic(outcome: "离开聊天页面")
        }
        cancelRulerJump()
        if ConversationNotices.shared.visibleChat === self {
            ConversationNotices.shared.visibleChat = nil
        }
        stopBalanceTimer()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopLatestMessageMotion()
        ChatPerformance.stop()
        runReconcile?.cancel()
        runReconcile = nil
    }

    /// 支持查余额的供应商停留在当前对话时，按自动间隔轮询一次；离开页面
    /// 即停。间隔由 ProviderBalanceStore 的 autoInterval 决定。
    private var balanceTimer: Timer?

    private func startBalanceTimer() {
        stopBalanceTimer()
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.viewIfLoaded?.window != nil else { return }
                // 只有当前选中的供应商报过余额，才值得为它轮询。
                let selection = self.chat.flatMap { ComposerModelSelection.selection(for: $0.id) }
                guard let provider = selection?.provider,
                      ProviderBalanceStore.shared.current(for: provider, accountID: selection?.storeID) != nil,
                      ProviderBalanceStore.shared.stale()
                else { return }
                self.refreshBalances()
            }
        }
        RunLoop.main.add(timer, forMode: .default)
        balanceTimer = timer
    }

    private func stopBalanceTimer() {
        balanceTimer?.invalidate()
        balanceTimer = nil
    }

    /// One host question every few seconds while the page is up, so a run a
    /// delivered report started becomes visible: the chat row stops saying it
    /// finished and its events are read from the task the host names now.
    private func watchRuns() {
        guard runReconcile == nil else { return }
        runReconcile = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await runtime.reconcileRuns()
                if !Task.isCancelled, ChatBarMotion.visible { runtime.sampleMilestones() }
            }
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        ChatRowHeights.forget()
        ChatMarkdownView.forgetDocuments()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        guard isViewLoaded,
              previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory
        else { return }
        // 字号变化不是消息变化，列表不会经由增量 diff 主动重新配置它们。
        ChatRowHeights.forget()
        ChatMarkdownView.forgetDocuments()
        for message in shownRows {
            messageList.reconfigureRow(with: message.id)
            messageList.invalidateLayout(forRowWith: message.id)
        }
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        // read before the list takes the new width
        let width = messageListFrame.width
        guard width != lastLayoutWidth else { return }
        if lastLayoutWidth > 0, !needsInitialScroll {
            if historyWindow == nil, distanceFromLatestMessage <= 2 {
                holdsLatestMessage = true
            } else if !holdsLatestMessage, readingPlace == nil {
                readingPlace = currentReadingPlace()
            }
        }
        lastLayoutWidth = width
    }

    /// The row the line under the bar crosses, and the fraction of its
    /// height above that line.
    private func currentReadingPlace() -> (row: ChatMessage.ID, fraction: CGFloat)? {
        let line = messageList.contentOffset.y + messageList.adjustedContentInset.top
        for index in messageList.indicesForVisibleRows.sorted() {
            guard messageList.content.indices.contains(index) else { continue }
            let frame = messageList.rectForRow(at: index)
            guard frame.height > 0, frame.maxY > line else { continue }
            let fraction = min(max((line - frame.minY) / frame.height, 0), 1)
            return (messageList.content[index].id, fraction)
        }
        return nil
    }

    /// 按所属轮次、原文匹配。预览切片的临时事件行号不能与全量历史混用。
    private func previewPlace(in full: [ChatMessage]) -> (row: UUID, fraction: CGFloat)? {
        guard !holdsLatestMessage, let place = currentReadingPlace(),
              let old = historyPreviewRows.first(where: { $0.id == place.row }) else { return nil }
        let exact = full.last { row in
            guard row.role == old.role, row.turnMessageID == old.turnMessageID,
                  (row.originalReply ?? row.text) == old.text else { return false }
            return old.turnMessageID != nil || row.sentAt == old.sentAt
        }
        if let exact { return (exact.id, place.fraction) }
        guard let turn = old.turnMessageID else { return nil }
        let match = full.last { $0.turnMessageID == turn && $0.role == old.role }
        return match.map { ($0.id, place.fraction) }
    }

    private func finishPreviewIfReady() {
        guard let chat, runtime.historyIsReady(chat.id), needsFileRefresh || !historyPreviewRows.isEmpty else { return }
        refreshRuntime()
    }

    // 仅改变读者看到的窗口。换页不启动跟随动画，也不让布局回调连续触发翻页。
    private func installReadingRows(_ rows: [ChatMessage], at place: (row: UUID, fraction: CGFloat)?) {
        let wasLoading = isPagingHistory
        isPagingHistory = true
        defer { isPagingHistory = wasLoading }
        stopLatestMessageMotion()
        holdsLatestMessage = false
        needsInitialScroll = false
        followedTurn = nil
        readingPlace = nil
        messages = rows
        turnMessage = TurnFollowing.turnMessage(in: rows)
        showTranscript(rows, animated: false)
        if let place, shownRows.contains(where: { $0.id == place.row }) {
            readingPlace = place
            restoreReadingPlace()
        }
        updateWelcome()
        updateLatestMessageButton()
    }

    private func restoreReadingPlace() {
        guard let place = readingPlace else { return }
        readingPlace = nil
        guard !isReadingPanel, isPagingHistory || !messageList.hasActiveReaderScroll else { return }
        messageList.layoutIfNeeded()
        let frame = messageList.rectForRow(with: place.row)
        guard frame.height > 0 else { return }
        let line = frame.minY + place.fraction * frame.height
        let target = min(
            max(line - messageList.adjustedContentInset.top, messageList.minimumContentOffset.y),
            messageList.maximumContentOffset.y,
        )
        guard abs(target - messageList.contentOffset.y) > 0.5 else { return }
        // inside the sidebar's animation the list rides it, as the latest
        // message does (`holdLatestMessage`)
        messageList.contentOffset = CGPoint(x: messageList.contentOffset.x, y: target)
    }

    /// The list measures newly visible rows during layout. Advance a few
    /// bounded passes so the offset jumped to is the real end, not where the
    /// estimated heights first put it: each pass measures another screenful,
    /// and a long conversation needs one per screen back. Returns whether the
    /// reader reached the newest message. A clamp or an asynchronous
    /// attachment that keeps more passes on the main thread leaves it false
    /// for the next real layout.
    @discardableResult
    private func settleAtLatestMessage() -> Bool {
        for _ in 0 ..< 4 {
            let previousOffset = messageList.contentOffset.y
            let previousEnd = messageList.maximumContentOffset.y
            messageList.scrollToBottom(animated: false)
            messageList.layoutIfNeeded()
            if abs(messageList.contentOffset.y - messageList.maximumContentOffset.y) <= 0.5 {
                break
            }
            if abs(messageList.contentOffset.y - previousOffset) <= 0.5,
               abs(messageList.maximumContentOffset.y - previousEnd) <= 0.5
            {
                break
            }
        }
        return abs(messageList.contentOffset.y - messageList.maximumContentOffset.y) <= 0.5
    }

    deinit {
        searchTask?.cancel()
        searchJumpTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    /// 把开场那行字放在导航栏和输入框之间，也就是将来有消息时正文的中部。
    private func addWelcome() {
        view.insertSubview(welcome, aboveSubview: messageList)
        welcome.isHidden = true
        let centre = UILayoutGuide()
        view.addLayoutGuide(centre)
        centre.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide.snp.top)
            make.bottom.equalTo(composer.snp.top)
        }
        welcome.snp.makeConstraints { make in
            make.centerX.equalTo(view)
            make.centerY.equalTo(centre.snp.centerY)
            make.top.greaterThanOrEqualTo(centre.snp.top)
            make.leading.greaterThanOrEqualTo(view.safeAreaLayoutGuide.snp.leading).offset(24)
            make.trailing.lessThanOrEqualTo(view.safeAreaLayoutGuide.snp.trailing).offset(-24)
        }
    }

    /// 页面没有消息时显示开场那行字；一旦写了消息，就以消息取代它。
    private func updateWelcome() {
        let empty = messages.isEmpty && (chat?.isUntitled ?? true)
        if empty {
            guard welcome.isHidden else { return }
            welcome.isHidden = false
            welcome.play()
        } else {
            guard !welcome.isHidden else { return }
            welcome.isHidden = true
            welcome.stop()
        }
    }

    /// 抽屉滑出时让纸或图片停在原处：页面平移 `shift`，背景反向平移同一
    /// 距离，读作屏幕上的同一张纸，顶栏和输入框仍从它取色。
    @objc dynamic func keepBackgroundStill(shift: CGFloat) {
        chatBackground.transform = CGAffineTransform(translationX: -shift, y: 0)
    }

    /// 设置页最后留下的纸或图片。
    @objc private func reloadBackground() {
        chatBackground.opacity = ChatBackground.opacity
        chatBackground.background = ChatBackground.current
        topBlur.background = ChatBackground.current
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 磨砂自身的渐变负责衔接背景，不再向导航栏下方额外延伸。
        topBlur.frame = CGRect(
            x: 0,
            y: 0,
            width: view.bounds.width,
            height: min(view.bounds.height, view.safeAreaInsets.top),
        )
        updateWelcome()
        updateMessageListInsets()
        // Not while `use(_:)` is still swapping the conversation in:
        // restoring its draft lays the window out before its rows are in the
        // list, and a pass then would find the new list empty, take that for
        // its end, and leave the page where the estimated heights put the
        // end — a long chat's middle. `use(_:)` asks for the pass after.
        if needsInitialScroll, !isSwitchingChat, view.window != nil, messageList.bounds.width > 0,
           messageList.bounds.height > 0
        {
            needsInitialScroll = false
            // The rest of the passes run while the page holds the latest
            // message (`holdLatestMessage`), so switching to a long chat does
            // not lay it out in one go.
            if !settleAtLatestMessage() { needsInitialScroll = true }
        }
        if holdsLatestMessage {
            messageList.layoutIfNeeded()
            holdLatestMessage()
        } else {
            restoreReadingPlace()
        }
        updateLatestMessageButton()
        layoutMessageRuler()
        refreshPluginBanners()
        // 首次历史显示并完成布局后才撤销标记，超时退出后的下次启动
        // 才能避开同一个页面；这里只保存 UUID，不保存安装根目录。
        if let id = pendingOpeningChat, chat?.id == id,
           openingPresentationReady, runtime.historyIsReady(id), !isSwitchingChat, !needsInitialScroll {
            pendingOpeningChat = nil
            ChatOpeningRecovery.finish(id)
        }
    }

    @objc private func toggleLiveActivityPin() {
        guard let chat, chat.isWorking else { return }
        _ = ChatWidgetPublisher.shared.toggleLiveActivityPin(for: chat.id)
        updateLiveActivityPinButton(touched: true)
    }

    @objc dynamic private func updateLiveActivityPinButton(touched: Bool = false) {
        let isRunning = chat?.isWorking == true
        let isPinned = isRunning && (chat.map { ChatWidgetPublisher.shared.isPinnedForLiveActivity($0.id) } ?? false)
        pinControl.apply(to: liveActivityPinButton, running: isRunning, pinned: isPinned, touched: touched)
    }

    /// Shows `chat`. The same conversation again only takes its new name;
    /// another one also swaps the messages and the draft.
    func use(_ chat: ChatSummary) {
        var timing = ChatRefreshTiming("聊天页面切换")
        defer { timing.finish(count: messages.count) }
        loadViewIfNeeded()
        timing.mark("加载视图")
        let previous = self.chat
        if previous?.id != chat.id, latestScrollDiagnosticStarted != nil {
            finishLatestScrollDiagnostic(outcome: "切换会话")
        }
        if previous?.id != chat.id {
            if let previousID = previous?.id {
                taskDisplayCache[previousID] = taskDisplay
            }
            titleView.updatePulse(nil)
            medal.cancelBadge()
            taskDisplay = taskDisplayCache[chat.id] ?? ChatTaskDisplay()
            taskDisplay.rebind(to: chat.id)
            closeSearch()
            cancelRulerJump()
            modelLoader?.cancel()
            modelSheet?.dismiss(animated: false)
            modelSheet = nil
        }
        if previous?.id != chat.id { historyPreviewRows = [] }
        self.chat = chat
        if previous?.id != chat.id {
            refreshConversationCenter(animated: false)
            displayedManualJob = nil
            refreshTodoPanel(for: runtime.records[chat.id]?.sessionID)
        }
        if previous?.id != chat.id, composer.contextPanel.isExpanded {
            composer.toggleContextPanel()
        }
        ConversationNotices.shared.refreshViewedConversation()
        historyLoadTask?.cancel()
        let generation = UUID()
        historyLoadGeneration = generation
        pendingOpeningChat = chat.id
        openingPresentationReady = false
        ChatOpeningRecovery.begin(chat.id)
        if ForegroundBackground.isActuallyVisible {
            ConversationNotices.shared.withdraw(session: runtime.records[chat.id]?.sessionID)
        }
        historyLoadTask = Task { [weak self] in
            guard let self else { return }
            do {
                async let fullHistory: Void = runtime.loadHistory(chat.id)
                let preview = await runtime.historyPreview(chat.id)
                try Task.checkCancellation()
                guard self.chat?.id == chat.id, self.historyLoadGeneration == generation else { return }
                if !preview.isEmpty, !runtime.historyIsReady(chat.id) {
                    self.historyPreviewRows = preview
                    self.refreshRuntime()
                }
                try await fullHistory
                try Task.checkCancellation()
                guard self.chat?.id == chat.id, self.historyLoadGeneration == generation else { return }
                self.refreshRuntime()
                self.openingPresentationReady = true
                self.view.setNeedsLayout()
                // loadHistory 是异步的：它可能在这页已经跳到底部之后才把
                // 历史行插进来，把最新消息顶到屏幕下方。切换对话时读者总
                // 是要在最新消息处的，所以插完再安稳地落一次底；用户在这
                // 期间手动划走查看旧消息时则不打扰（holdsLatestMessage 已被清掉）。
                if self.holdsLatestMessage, !self.isSwitchingChat, self.view.window != nil {
                    self.needsInitialScroll = true
                    self.updateLatestMessageButton()
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.chat?.id == chat.id,
                      self.historyLoadGeneration == generation else { return }
                self.pendingOpeningChat = nil
                ChatOpeningRecovery.finish(chat.id)
                self.historyPreviewRows = []
                self.refreshRuntime()
                presentNotice(title: "Unable to Load Conversation", message: error.readableMessage)
            }
        }
        timing.mark("状态与历史任务")
        updateModelSelection()
        ensureModelSelection()
        timing.mark("模型选择")
        // The pill is the one control said to carry a setting of its own: the
        // page it now belongs to hands it this conversation's mode, so a chat
        // opened after another never shows, or sends, the other one's.
        composer.modelBar.modePill.set(mode: ComposerModeStore.mode(for: chat.id))
        title = chat.displayTitle
        // rolled only on screen; a page coming back shows its name at once
        titleView.setTitle(chat.titlePresentation, animated: previous != nil && view.window != nil)
        updateLiveActivityPinButton()
        guard previous?.id != chat.id else { return }
        isSwitchingChat = true
        flight.cancelFlight()
        needsInitialScroll = true
        // The conversation opens at its newest message and stays there while
        // the rows above are measured: the list is fresh, so their heights are
        // guesses, and the end it jumped to first is not the end it has once a
        // pass or two has measured them. Held as `holdLatestMessage` holds the
        // list while the page animates, until the reader drags it away.
        holdsLatestMessage = true
        readingPlace = nil
        holdsHistoryTop = false
        holdsHistoryBottom = false
        historyWindow = nil
        displayedTail = nil
        needsFileRefresh = false
        isPagingHistory = false
        loadedRulerIndices = []
        runtime.resetDisplayFiles()
        messageRuler.resetForConversation()
        setRulerVeil(false)
        setComposerFaded(false)
        // What a thought the other conversation was writing had drawn is
        // nothing to this one.
        ChatStreamPacing.forget()
        // 测量结果仍需匹配正文、宽度与字号，文档还要匹配主题。
        defer { isSwitchingChat = false }
        replaceMessageList()
        timing.mark("重建消息列表")

        if let previous {
            runtime.saveDraft(composer.draft, for: previous.id)
        }
        let draft = runtime.records[chat.id]?.draft ?? ComposerDraft()
        composer.restore(draft: draft)
        timing.mark("恢复草稿")
        messages = runtime.displayTranscript(chat.id).messages
        timing.mark("生成转录")
        // A turn still running is followed again.
        turnMessage = TurnFollowing.turnMessage(in: messages)
        followedTurn = runtime.records[chat.id]?.summary.isWorking == true ? turnMessage : nil
        // 首次列表是新建的，必须先把这份消息安装进去；refreshRuntime 只负责
        // 后续增量更新和输入栏状态，不能用相等比较跳过首次绘制。
        showTranscript(messages)
        refreshExpandedProcess()
        timing.mark("绘制初始转录")
        refreshRuntime()
        timing.mark("绘制与状态刷新")
        messageList.scrollToBottom(animated: false)
        updateLatestMessageButton()
        timing.mark("滚动定位")
        // the opening pass, now that the rows are in (`viewDidLayoutSubviews`)
        view.setNeedsLayout()
        sayUnsent()
    }

    /// 不缓存 session：首次发送才建立宿主会话，切换聊天也必须即时跟随。
    var notificationSessionID: String? {
        guard viewIfLoaded?.window != nil, presentedViewController == nil, let chat else { return nil }
        return runtime.records[chat.id]?.sessionID
    }

    /// Back in front with this conversation on screen: its banners have
    /// said what they had to.
    @objc private func withdrawNotifications() {
        guard let chat, view.window != nil else { return }
        if ForegroundBackground.isActuallyVisible {
            ConversationNotices.shared.withdraw(session: runtime.records[chat.id]?.sessionID)
        }
    }

    /// At the reader's threshold, try between turns as soon as there is
    /// history to compact. The worker also checks before model requests.
    private func compactIfFull(
        _ id: UUID,
        usage: ChatContextUsage?,
        isWorking: Bool,
        isCompacting: Bool,
        turn: UUID?,
    ) {
        guard Preferences.automaticCompression, !isWorking, !isCompacting,
              let usage, usage.window > 0, usage.tokens > 0,
              usage.fraction >= Preferences.compressionThreshold,
              let turn, !autoCompacting.contains(id),
              autoCompactAttempt[id] != turn,
              runtime.isReconciled,
              runtime.canCompact(id),
              runtime.records[id]?.automaticCompactionAttempt != ChatCompactionAttempt(tokens: usage.tokens, window: usage.window)
        else { return }
        autoCompactAttempt[id] = turn
        autoCompacting.insert(id)
        Task { @MainActor in
            var result: ChatTaskProgress.Phase?
            do {
                try await runtime.compactAutomatically(id, usage: usage)
            } catch is CancellationError {
                result = .stopped
            } catch {
                result = .failed
            }
            autoCompacting.remove(id)
            if let result, chat?.id == id, taskDisplay.snapshot?.phase == .compacting {
                refreshTaskStatus(for: id, transcript: runtime.transcript(id),
                               request: runtime.pendingApproval(in: id), localResult: result)
            }
            refreshRuntime()
        }
    }

    private func changeQueue(_ action: AgentQueueAction, messageID: UUID? = nil, order: [UUID]? = nil) {
        guard let chatID = chat?.id else { return }
        Task {
            do {
                try await runtime.manageQueue(in: chatID, action: action, messageID: messageID, order: order)
            } catch {
                // A drag is optimistic only until the host answers. Restore the
                // current authoritative order on a conflict, never silently retry.
                if chat?.id == chatID { refreshRuntime() }
                presentNotice(title: "Queue Not Updated", message: error.readableMessage)
            }
        }
    }

    private func editPendingMessage(_ message: ChatMessage) {
        guard let chatID = chat?.id, !openingQueueEditor, presentedViewController == nil else { return }
        openingQueueEditor = true
        Task {
            defer { openingQueueEditor = false }
            do {
                try await runtime.manageQueue(in: chatID, action: .hold, messageID: message.id)
                guard chat?.id == chatID, presentedViewController == nil else {
                    try await runtime.manageQueue(in: chatID, action: .resume, messageID: message.id)
                    return
                }
                let runtime = self.runtime!
                let sheet = EditMessageSheet(
                    title: String(localized: "Edit Message"), text: message.text,
                    allowsEmpty: !message.attachments.isEmpty || !message.historyFiles.isEmpty,
                    onCancel: { [weak self] in
                        Task { @MainActor in
                            do {
                                try await runtime.manageQueue(in: chatID, action: .resume, messageID: message.id)
                            } catch {
                                self?.presentNotice(title: "Queue Not Updated", message: error.readableMessage)
                            }
                        }
                    }, onSave: { _ in }
                )
                sheet.onCommit = { text in
                    try await runtime.manageQueue(in: chatID, action: .edit, messageID: message.id, text: text)
                }
                EditMessageSheet.present(sheet, from: self)
            } catch {
                presentNotice(title: "Unable to Edit", message: error.readableMessage)
            }
        }
    }

    /// 只同步状态；消息批次会连同新状态一起投影，不多做一次整页差分。
    private func refreshTaskStatus(
        for id: UUID, transcript: ChatTranscript?, request: ChatMessage?, localResult: ChatTaskProgress.Phase? = nil
    ) {
        defer { titleView.updatePulse(runtime.records[id]?.replay == nil ? taskDisplay.snapshot : nil) }
        guard let record = runtime.records[id] else {
            taskDisplay = ChatTaskDisplay()
            taskDisplayCache.removeValue(forKey: id)
            displayedManualJob = nil
            return
        }
        let local = runtime.composerTransitions[id]?.phase
        let job = runtime.manualCompactions[id]
        let manual = job?.status
        let progress = transcript?.taskProgress ?? ChatTaskProgress()
        var priority: ChatTaskProgress.Phase?
        var result = localResult
        if local == .stopping || manual == .cancelling {
            priority = .stopping
        } else if local == .submitting {
            priority = .submitting
        } else if let request {
            priority = request.question != nil ? .question : (request.runsAsRoot ? .rootApproval : .approval)
        } else if manual == .switching {
            priority = .switching
        } else if manual == .running || autoCompacting.contains(id) || (record.summary.isWorking && transcript?.isCompacting == true) {
            priority = .compacting
        } else if let local {
            priority = local
        } else if record.replay != nil && record.summary.isWorking {
            priority = .reconnecting
        }
        // 面板可保留旧结果。只消费亲眼见过运行的同一个作业，且只消费一次。
        if let job, displayedManualJob === job {
            switch job.status {
            case .failed: result = .failed
            case .finished: result = progress.phase == .unnecessary ? .unnecessary : .compacted
            default: break
            }
        }
        displayedManualJob = manual == .running || manual == .switching || manual == .cancelling ? job : nil
        let ready = transcript != nil && runtime.historyIsReady(id)
        let hasTurn = transcript?.isWorking == true || transcript?.isCompacting == true
        taskDisplay.update(
            chat: id, progress: progress, count: ready ? transcript?.endEvent : nil,
            busy: record.summary.isWorking && (!record.isSending || hasTurn), sending: record.isSending,
            stopped: record.run == .stopping, ended: record.run == .ended,
            queued: ready && record.run == .running && record.replay == nil && transcript?.hasReadyPendingMessage == true,
            override: priority, result: result, now: Date(), requestDate: request?.requestedAt
        )
    }

    /// 审批、连接和本地操作可能只改了任务状态，没有增删消息。
    @objc dynamic private func refreshStatusOnly() {
        guard isViewLoaded, projectedTask != visibleTask else { return }
        showTranscript(messages, animated: false)
        updateLatestMessageButton()
    }

    func refreshRuntime() {
        var timing = ChatRefreshTiming("会话实时刷新")
        defer { timing.finish(count: messages.count) }
        ConversationNotices.shared.refreshViewedConversation()
        guard let chat, let summary = runtime.summary(chat.id) else {
            titleView.updatePulse(nil)
            taskDisplay = ChatTaskDisplay()
            displayedManualJob = nil
            refreshStatusOnly()
            return
        }
        do {
            let isBusy = summary.isWorking || (runtime.records[chat.id]?.isSending == true)
            self.chat = summary
            updateLiveActivityPinButton()
            if title != summary.displayTitle {
                // a rename, or the agent's title: the back button's too
                title = summary.displayTitle
            }
            titleView.setTitle(summary.titlePresentation, animated: view.window != nil)
            // 预览和附件都可能改变行高。流式刷新不能在手势期间提前接管它们。
            let awaitingHistory = !historyPreviewRows.isEmpty && !runtime.historyIsReady(chat.id)
            timing.mark("历史就绪检查")
            if awaitingHistory {
                updateMessages(historyPreviewRows)
                composer.setBusy(isBusy)
                logComposerWorkingState(
                    summary.isWorking,
                    chatID: chat.id,
                    sessionID: runtime.records[chat.id]?.sessionID,
                )
                timing.mark("预览行刷新")
                return
            }
            let transcript = runtime.displayTranscript(chat.id)
            timing.mark("显示转录计算")
            if searchBarTopShown { refreshSearchIfNeeded(in: chat.id) }
            let request = runtime.pendingApproval(in: chat.id)
            refreshTaskStatus(for: chat.id, transcript: transcript, request: request)
            let deferRows = readerIsMoving && (needsFileRefresh || !historyPreviewRows.isEmpty)
            if !deferRows, !messageRuler.isScrubbing {
                refreshReadingRows(in: chat.id, live: transcript.messages)
                refreshStatusOnly()
            }
            timing.mark("消息行更新")
            composer.setBusy(isBusy)
            composer.queuePanel.show(transcript.pendingMessages, paused: transcript.pendingPaused,
                                     held: transcript.pendingHeld, canSteer: runtime.runsTurn(chat.id))
            refreshTodoPanel(for: runtime.records[chat.id]?.sessionID)
            // The conversation's project decides what an `@` can offer; a
            // temporary chat has no files of its own to name.
            composer.projectRoot = summary.projectName.flatMap { DataFolder.app.project(named: $0) }
            let manual = runtime.manualCompactions[chat.id]
            composer.setContextUsage(
                transcript.contextUsage,
                compactable: runtime.canStartManualCompaction(chat.id),
                compacting: transcript.isCompacting,
                manual: manual?.status,
            )
            if let manual, !manual.didNotify, runtime.viewedChat == chat.id,
               notificationSessionID != nil, ForegroundBackground.isActuallyVisible {
                switch manual.status {
                case let .finished(message):
                    manual.didNotify = true
                    SPIndicator.present(title: message, preset: .done, haptic: .success)
                case .failed:
                    manual.didNotify = true
                    if !composer.contextPanel.isExpanded {
                        SPIndicator.present(title: "压缩失败", message: "点上下文用量查看原因并重试", preset: .error, haptic: .warning)
                    }
                default: break
                }
            }
            // 智能体可能自己改过运行模式（`apelin_run_mode`）：日志里最后的话
            // 就是药丸显示、下一条提示发出的模式，无论改动发生在页面打开时还是
            // 应用离开时。只有比存储里已有的改动更新的才作数——读者亲手点的药丸
            // 不能被更早 recorded 的事件撤销，那正是流式运行时每次更新发生的事。
            if let mode = transcript.runMode, let changed = transcript.runModeChangedAt {
                let held = ComposerModeStore.changedAt(for: chat.id)
                if held == nil || changed > held! {
                    ComposerModeStore.adopt(mode, at: changed, for: chat.id)
                    composer.modelBar.modePill.set(mode: mode)
                }
            }
            compactIfFull(
                chat.id,
                usage: transcript.contextUsage,
                isWorking: summary.isWorking,
                isCompacting: transcript.isCompacting,
                turn: transcript.messages.last(where: { $0.role == .user && !$0.isQueued })?.turnMessageID,
            )
            quietWatch.wake(at: transcript.quietDeadline) { [weak self] in self?.refreshRuntime() }
            // 任务状态可以改变而消息行不变，批准面板每次刷新都重新核对。
            showApproval(request)
            if summary.isWorking != chat.isWorking {
                // 一轮刚结束：这次用掉的额度已经发生，等 5 分钟的自动间隔太慢。
                if !summary.isWorking {
                    refreshBalancesAfterRun()
                }
            }
            let stoppable = isBusy ? chat.id : nil
            if stoppable != stoppableChat {
                stoppableChat = stoppable
                composer.modelBar.setSendState(
                    isBusy: isBusy,
                    hasContent: !composer.draft.text.isEmpty || !composer.draft.attachments.isEmpty,
                )
            }
            logComposerWorkingState(
                summary.isWorking,
                chatID: chat.id,
                sessionID: runtime.records[chat.id]?.sessionID,
            )
            timing.mark("输入栏与审批状态")
        }
    }

    /// 后台完成只更新待办面板，不重新绘制整份转录。
    @objc dynamic private func refreshTodoPanel(for sessionID: String?) {
        if todoSessionID != sessionID {
            todoLoadTask?.cancel()
            todoLoadTask = nil
            todoLoadGeneration = UUID()
            todoRefreshPending = false
            todoSessionID = sessionID
            todoList = TodoList()
        }
        showCurrentTodoPanel()
        guard let sessionID else { return }
        guard todoLoadTask == nil else {
            todoRefreshPending = true
            return
        }
        let generation = UUID()
        todoLoadGeneration = generation
        let reader = todoReader
        todoLoadTask = Task { [weak self] in
            let loaded = try? await reader.list(for: sessionID)
            guard !Task.isCancelled, let self, todoLoadGeneration == generation,
                  todoSessionID == sessionID, let id = chat?.id,
                  runtime.records[id]?.sessionID == sessionID else { return }
            todoLoadTask = nil
            // 读取失败时保持同一会话最后成功显示的列表，不把失败写成空状态。
            if let loaded {
                todoList = loaded
                showCurrentTodoPanel()
            }
            if todoRefreshPending {
                todoRefreshPending = false
                refreshTodoPanel(for: sessionID)
            }
        }
    }

    @objc dynamic private func showCurrentTodoPanel() {
        let hidden = todoSessionID.map { TodoListHiding.isHidden(todoList, for: $0) } ?? true
        composer.todoPanel.show(hidden ? TodoList() : todoList, for: todoSessionID)
    }

    private func logComposerWorkingState(_ isWorking: Bool, chatID: UUID, sessionID: String?) {
        let key = "\(chatID)/\(sessionID ?? "-")/\(isWorking)"
        guard loggedComposerWorkingState != key else { return }
        loggedComposerWorkingState = key
        ConversationJournal.composerStateApplied(session: sessionID, chatID: chatID, isWorking: isWorking)
    }

    /// Sends the reader's decision. Approving a command as root first asks
    /// for Face ID, Touch ID or the passcode (`DeviceOwnerCheck`); when that
    /// does not pass, nothing is sent and the request goes on waiting.
    /// `note`: what the reader typed beside their answer, when the card
    /// offered a field for it. A denial carries it as its reason, an
    /// approval as the word the agent reads about the run it is starting.
    private func decide(
        _ request: ChatMessage,
        _ decision: ApprovalDecision,
        note: String? = nil,
        in chatID: UUID,
    ) async {
        let note = note.map { String($0.prefix(AgentRunModeRules.maximumNoteLength)) }
        if !request.runsAsRoot, runtime.pendingApproval(in: chatID) == nil, let status = runtime.workflowStatus(chatID), status.phase == "approval", status.revision == request.id {
            guard chat?.id == chatID, shownApproval == request, runtime.records[chatID]?.summary.isWorking == false else { return }
            shownApproval = nil
            composer.showApproval(nil)
            guard decision == .approve else {
                UserDefaults.standard.set(status.revision.uuidString, forKey: "workflow.dismissed." + chatID.uuidString)
                return
            }
            let models = status.choices
            var action = WorkflowRequest(action: .approve, design: models.design, implementation: models.implementation, review: models.review)
            action.revision = status.revision
            submitMessage(ComposerDraft(text: String(localized: "Approve") + " " + String(localized: "Run Mode Plan")), workflow: action) {}
            return
        }
        var ownerVerified: Bool?
        if decision == .approve, request.runsAsRoot {
            guard checkingOwner == nil else { return }
            checkingOwner = request.id
            let confirmed = await DeviceOwnerCheck.confirm(
                reason: String(localized: "Approve a command that runs as root on this device."),
            )
            checkingOwner = nil
            guard confirmed else {
                SPIndicator.present(
                    title: String(localized: "未通过验证"),
                    message: String(localized: "该请求仍在等待。"),
                    preset: .error,
                    haptic: .error,
                )
                return
            }
            ownerVerified = true
        }
        // The wire's decision says yes or no; what was typed travels beside
        // it, and the agent reads it either way — as the reason a denial
        // gives, or as a word about the run an approval starts.
        do {
            try await runtime.approve(
                request.id,
                in: chatID,
                decision: decision,
                ownerVerified: ownerVerified,
                note: note,
            )
        } catch {
            approvalFailed(error, in: chatID)
        }
    }

    /// Sends the reader's answer to the agent's question, or that they
    /// skipped it (nil). The answer goes as the question takes it
    /// (`AgentQuestionRules.fitting`), so a card that reached one the gate
    /// refuses still sends what the reader meant instead of an error.
    private func answer(_ request: ChatMessage, _ answer: AgentQuestionAnswer?, in chatID: UUID) async {
        let answer = answer.map { given in
            request.question.map { AgentQuestionRules.fitting(given, to: $0) } ?? given
        }
        do {
            try await runtime.approve(
                request.id,
                in: chatID,
                decision: answer == nil ? .deny : .approve,
                answer: answer,
            )
        } catch {
            approvalFailed(error, in: chatID)
        }
    }

    private func approvalFailed(_ error: Error, in chatID: UUID) {
        guard chat?.id == chatID else { return }
        if let failure = error as? ApelinError, failure.code == .notFound, failure.reason == .approvalNotPending {
            // 不是一次成功提交。只刷新原会话，不干扰后来切换到的会话。
            showApproval(runtime.pendingApproval(in: chatID))
            SPIndicator.present(title: String(localized: "无法提交决定"), message: error.readableMessage,
                                preset: .error, haptic: .error)
        } else {
            presentNotice(title: "无法提交决定", message: error.readableMessage)
        }
    }

    /// Other…: the reader writes an answer of their own, sent with the
    /// options they had already chosen. Nothing typed sends nothing, and
    /// the question goes on waiting.
    private func askForOwnAnswer(to request: ChatMessage, chosen: [String], in chatID: UUID) {
        presentTextInput(
            title: "Other…",
            message: String.LocalizationValue(request.approvalTitle),
            placeholder: "Your answer",
            doneTitle: "Send",
        ) { [weak self] text in
            let written = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(AgentQuestionRules.maximumOtherLength))
            guard let self, !written.isEmpty else { return }
            Task { await self.answer(request, AgentQuestionAnswer(selected: chosen, other: written), in: chatID) }
        }
    }

    @objc private func refreshPluginBanners() {
        let banner = LurosPluginUISlotManager.shared.snapshot.banners.first
        pluginBannerView.configure(with: banner)
    }

    private func showApproval(_ pending: ChatMessage?) {
        var request = pending
        if pending == nil, let id = chat?.id, let status = runtime.pendingWorkflowApproval(in: id) {
            let models = status.choices
            let detail = [String(localized: "Approve") + " " + String(localized: "Run Mode Plan"),
                          String(localized: "Run Mode Build") + ": " + Self.workflowName(models.implementation),
                          String(localized: "Review") + ": " + Self.workflowName(models.review),
                          String(localized: "Providers may receive chat, project context and long-term memory. Automatic batches may incur extra charges.")].joined(separator: "\n")
            request = ChatMessage(id: status.revision, role: .approval(nil), text: String(format: String(localized: "Switch to %@?"), String(localized: "Run Mode Build")) + "\n\n" + detail)
        }
        guard request != shownApproval else { return }
        shownApproval = request
        refreshPluginBanners()
        composer.showApproval(request)
    }

    /// A new user message starts a turn, whose output the list then follows
    /// (`followTurn`) while the reader is at the latest message.
    private func updateMessages(_ items: [ChatMessage]) {
        guard Self.differs(messages, items) else { return }
        let readsPanel = isReadingPanel || visiblePausedThought != nil
        if readsPanel {
            if followedTurn != nil || holdsLatestMessage {
                messageList.cancelCurrentScrolling()
            }
            followedTurn = nil
            holdsLatestMessage = false
        }
        // A compaction's row comes between turns, with none to follow: a
        // reader at the latest message is shown it.
        let revealsCompaction = !readsPanel && followedTurn == nil && distanceFromLatestMessage <= 2
            && items.last?.role == .compaction && items.last?.id != messages.last?.id
        // Read before the rows are applied: the new content moves the offset,
        // and what matters is where the reader was before it arrived.
        let heldLatest = !readsPanel && (holdsLatestMessage || distanceFromLatestMessage <= 2)
        messages = items
        let message = TurnFollowing.turnMessage(in: items)
        if message != turnMessage {
            turnMessage = message
            followedTurn = readsPanel ? nil : message
        }
        showTranscript(items)
        updateWelcome()
        followTurn(heldLatest: heldLatest)
        if revealsCompaction {
            revealLatestMessage()
        }
        updateLatestMessageButton()
    }

    /// Whether the rows differ, read from the end: a run changes what it last
    /// wrote, and comparing the whole transcript — every call's arguments and
    /// result — on every event of it is what made a stream stutter.
    private static func differs(_ old: [ChatMessage], _ new: [ChatMessage]) -> Bool {
        guard old.count == new.count else { return true }
        var index = new.count - 1
        while index >= 0 {
            if old[index] != new[index] {
                return true
            }
            index -= 1
        }
        return false
    }

    /// A batch can grow more than a viewport, and its rows can be measured
    /// again after it is installed. Neither is a reader scrolling away.
    private func followTurn(heldLatest: Bool) {
        guard followedTurn != nil, heldLatest, !isReadingPanel, visiblePausedThought == nil,
              !messageList.hasActiveReaderScroll else { return }
        holdsLatestMessage = true
        readingPlace = nil
        holdLatestMessage()
    }

    /// 用户停在旧页时，实时尾页只供输入栏与审批使用。读到尾页的重叠区时，
    /// 直接拼接实时投影，避免每批输出都重建前一页。
    private func readingRows(_ window: Range<Int>, in id: UUID, live: [ChatMessage]) -> [ChatMessage] {
        let tail = runtime.historyIndex(id).latest()
        guard window.upperBound == tail.upperBound else { return runtime.historyRows(id, window: window) }
        guard window.lowerBound < tail.lowerBound else { return live }
        return runtime.historyRows(id, window: window.lowerBound ..< tail.lowerBound) + live
    }

    private func refreshReadingRows(in id: UUID, live: [ChatMessage]) {
        let fileRefresh = needsFileRefresh
        needsFileRefresh = false
        let index = runtime.historyIndex(id)
        let tail = index.latest()
        let previous = displayedTail
        displayedTail = tail
        if !historyPreviewRows.isEmpty {
            let place = previewPlace(in: live)
            historyPreviewRows = []
            if let place {
                installReadingRows(live, at: place)
            } else {
                updateMessages(live)
                updateMessageRuler(shownRows)
            }
            return
        }
        // 新提问挤走了正在读的尾页首轮。固定原区间，让读者自行向下翻。
        if historyWindow == nil, !holdsLatestMessage, let previous, !previous.isEmpty,
           previous.lowerBound < tail.lowerBound, previous.upperBound <= index.turnCount,
           let place = currentReadingPlace(), !live.contains(where: { $0.id == place.row }) {
            historyWindow = previous
        }
        guard let window = historyWindow else {
            // 补齐图片会改变上面几行的高度。读者已经划离底部时，保留当前行内的相对位置。
            if fileRefresh, !holdsLatestMessage, distanceFromLatestMessage > 2, !isReadingPanel,
               !messageList.hasActiveReaderScroll, Self.differs(messages, live),
               let place = currentReadingPlace(), live.contains(where: { $0.id == place.row }) {
                installReadingRows(live, at: place)
            } else {
                updateMessages(live)
            }
            return
        }
        guard window.upperBound <= index.turnCount, !window.isEmpty else {
            // 回退已删除原页，不能继续用旧轮次下标查询。
            leaveHistoryWindow()
            return
        }
        let rows = readingRows(window, in: id, live: live)
        if Self.differs(messages, rows) {
            installReadingRows(rows, at: currentReadingPlace())
        } else {
            // 页外的发送、编辑、回退也会改变滑轨。
            updateMessageRuler(shownRows)
        }
    }

    private func leaveHistoryWindow() {
        cancelRulerJump()
        guard let chat, historyWindow != nil else { return }
        historyWindow = nil
        runtime.releaseHistoryPage()
        displayedTail = runtime.historyIndex(chat.id).latest()
        holdsHistoryTop = false
        holdsHistoryBottom = false
        messageList.cancelCurrentScrolling()
        let rows = runtime.displayTranscript(chat.id).messages
        installReadingRows(rows, at: nil)
        holdsLatestMessage = true
        followedTurn = chat.isWorking ? turnMessage : nil
        messageList.scrollToBottom(animated: false)
        updateLatestMessageButton()
    }

    /// Shows the newest content, once: the turn is not followed again.
    private func revealLatestMessage() {
        leaveHistoryWindow()
        messageList.scrollToBottom(animated: !UIAccessibility.isReduceMotionEnabled)
        updateLatestMessageButton()
    }

    @objc dynamic private func collapseLatestMessagePressed(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        collapseAndRevealLatestMessage()
    }

    @objc dynamic private func collapseAndRevealLatestMessage() {
        guard chat != nil else { return }
        leaveHistoryWindow()
        var ids = Set<UUID>()
        func collect(_ rows: [ChatMessage]) {
            for row in rows {
                ids.insert(row.id)
                if let turn = row.turnMessageID { ids.insert(turn) }
                collect(row.trace)
            }
        }
        collect(messages)
        ChatTraceExpansion.collapse(ids: ids)
        // Nothing is open after this, so the box goes back to its own tips.
        composer.setExpandedProcess(false)

        // Expansion is not part of a message's equality. A fresh list drops
        // every old row height and open view, including offscreen ones, rather
        // than relying on an unchanged message to trigger reconfiguration.
        readingPlace = nil
        holdsLatestMessage = false
        holdsHistoryTop = false
        needsInitialScroll = true
        replaceMessageList()
        showTranscript(messages, animated: false)
        messageList.scrollToBottom(animated: false)
        // Reuse the bounded opening-layout pass to settle measured heights.
        view.setNeedsLayout()
        updateLatestMessageButton()
    }

    /// Whether anything the reader opened is still open — a turn's process, a
    /// thought's text, a call's arguments — anywhere in the transcript, steps
    /// inside steps included. While there is, the box leads with the tip about
    /// folding it back.
    private func refreshExpandedProcess() {
        composer.setExpandedProcess(messages.contains { isOpenInTranscript($0) })
    }

    private func isOpenInTranscript(_ row: ChatMessage) -> Bool {
        if ChatTraceExpansion.isExpanded(turn: row.id)
            || ChatTraceExpansion.isExpanded(thought: row.id)
            || ChatTraceExpansion.isExpanded(call: row.id) {
            return true
        }
        return row.trace.contains { isOpenInTranscript($0) }
    }

    /// Preserve the tapped row's position when reading the transcript, but
    /// let a disclosure at the live tail grow above the composer.
    @objc dynamic private func resizeProcess(anchoredAt id: ChatMessage.ID, change: () -> Void) {
        guard !isResizingProcess else { return }
        let keepsFollowing = followedTurn != nil && chat?.isWorking == true
            && !isReadingPanel && visiblePausedThought == nil && !messageList.hasActiveReaderScroll
            && (holdsLatestMessage || distanceFromLatestMessage <= 2)
        isResizingProcess = true
        defer {
            isResizingProcess = false
            if keepsFollowing { holdLatestMessage() }
            updateLatestMessageButton()
        }
        if !keepsFollowing { followedTurn = nil }
        holdsLatestMessage = keepsFollowing
        readingPlace = nil
        needsInitialScroll = false
        messageList.cancelCurrentScrolling()
        let offset = messageList.contentOffset
        let top = messageList.rectForRow(with: id).minY
        UIView.performWithoutAnimation {
            change()
            messageList.layoutIfNeeded()
            let newTop = messageList.rectForRow(with: id).minY
            let y = min(
                max(offset.y + newTop - top, messageList.minimumContentOffset.y),
                messageList.maximumContentOffset.y,
            )
            if abs(messageList.contentOffset.y - y) > 0.5 {
                messageList.setContentOffset(CGPoint(x: offset.x, y: y), animated: false)
                messageList.layoutIfNeeded()
            }
        }
    }

    private func showTranscript(_ items: [ChatMessage], animated: Bool = true) {
        if let page = tracePage, let message = items.first(where: { $0.id == page.messageID }) {
            page.show(message)
        }
        let previousTask = projectedTask
        projectedTask = visibleTask
        // 跨阈值只在此帧消费。列表复用、切回前台和翻历史不会重发。
        if let next = projectedTask, let turn = next.turn,
           next.crossedHundred(from: previousTask, since: max(taskEffectsSince, Date().addingTimeInterval(-2))),
           ChatMotion.allows(.crown), allowsTaskEffects, !needsInitialScroll, historyWindow == nil {
            let id = ChatTranscript.rowID(forTask: turn)
            if let row = messageList.rowView(for: id) as? ChatTaskStatusRow,
               messageList.bounds.inset(by: messageList.adjustedContentInset).intersects(messageList.rectForRow(with: id)) {
                row.crownSquad(turn)
            }
        }
        if projectedTask?.phase != .replying || previousTask?.turn != projectedTask?.turn {
            streamingRow?.endStreamAccents(animated: allowsTaskEffects && ChatMotion.allows(.master))
            streamingRow = nil
        }
        var visible = ChatProcessPresentation.rows(items, live: projectedTask) {
            ChatTraceExpansion.isExpanded(turn: $0)
        }
        if let cue = ChatProcessPresentation.completion(from: shownRows, to: visible, live: previousTask,
                                                        since: max(taskEffectsSince, Date().addingTimeInterval(-2))) {
            finishTaskEffects(cue)
        }
        if searchBarTopShown, historyPreviewRows.isEmpty, let results = inlineSearch.results {
            let current = inlineSearch.current
            let streaming = chat?.isWorking == true && chat.map { runtime.historyIndex($0.id).revision == results.revision } == true
            for index in visible.indices {
                visible[index].searchBody = results.highlight(for: visible[index], current: current, streaming: streaming)
            }
        }
        // 运行中每批输出都可能改变行高，不能同时让整个视口反复做位移动画。
        let moves = animated && !isSwitchingChat && !UIAccessibility.isReduceMotionEnabled
            && chat?.isWorking != true && !isReadingPanel
            && !messageList.isTracking && !messageList.isDragging && !messageList.isDecelerating
        ChatPerformance.measure("apply") {
            applyRows(visible, animated: moves)
        }
        updateMessageRuler(visible)
        // 当前有效审批独立显示；已停止、结束和回放中的旧请求仍被排除。
        showApproval(chat.flatMap { runtime.pendingApproval(in: $0.id) })
    }

    /// 内容变化在一次批次内逐行更新，增删或移动仍交给列表 diff。
    private func applyRows(_ visible: [ChatMessage], animated: Bool) {
        let started = CACurrentMediaTime()
        if let changed = ChatRowDelta.changed(shownRows, visible, limit: visible.count) {
            messageList.updateRows(visible, at: changed)
            shownRows = visible
            logSlowRefresh(started, rows: visible.count, mode: "更新 \(changed.count) 行")
            return
        }
        messageList.apply(visible, animated: animated)
        shownRows = visible
        logSlowRefresh(started, rows: visible.count, mode: "完整比较")
    }

    private static let slowRefresh: CFTimeInterval = 0.008
    private static let transcriptLog = Logger(subsystem: "wiki.qaq.apelin", category: "ChatTranscript")

    @objc dynamic private func logSlowRefresh(_ started: CFTimeInterval, rows: Int, mode: String) {
        let elapsed = CACurrentMediaTime() - started
        guard elapsed > Self.slowRefresh else { return }
        Self.transcriptLog.notice(
            "\(rows, privacy: .public) 行，\(mode, privacy: .public)，耗时 \(elapsed * 1000, privacy: .public) 毫秒",
        )
    }

    /// A tap outside the composer: the keyboard is done with this page.
    @objc private func dismissKeyboardOnTap() {
        view.endEditing(true)
    }

    @objc private func updateModelSelection() {
        let selection = chat.flatMap { ComposerModelSelection.selection(for: $0.id) }
        let group = chat.flatMap { ModelGroupStore.selected(for: $0.id) }
        composer.modelBar.setModel(selection?.provider, accountName: selection.flatMap {
            AccountNames.customName(for: $0.provider, storeID: $0.storeID)
        }, model: selection?.model, groupName: group?.name)
        composer.modelBar.setEfforts(group == nil ? selection?.effectiveEfforts ?? [] : [], selected: selection?.effort)
        composer.modelBar.setTiers(group == nil ? selection?.effectiveTiers ?? [] : [], selected: selection?.tier)
        updateBalanceRing()
        // 切换到还没有余额行的连接，或距上次查询已超时，就查一次。worker
        // 侧有短缓存兜底、且会跳过不支持查询的连接，不会打满服务商接口。
        // 不能靠"当前有没有余额行"判断是否值得查：新登录的支持连接没有行，
        // App 重启后存储也是空的，否则胶囊会一直停在「--」。查不到时保留
        // 上次缓存或显示「--」，数字不会被刷没。
        if let provider = selection?.provider,
           ProviderBalanceStore.shared.current(for: provider, accountID: selection?.storeID) == nil
              || ProviderBalanceStore.shared.stale()
        {
            refreshBalances()
        }
    }

    /// 当前连接的余额由凭据 worker 读出；查失败时保留上次数字，不支持查询
    /// 的连接没有余额行，胶囊显示「--」。
    private func refreshBalances() {
        Task { [weak self] in
            _ = await ProviderBalanceStore.shared.refresh()
            self?.updateBalanceRing()
        }
    }

    /// 一轮对话刚结束时余额立刻更新：这次消耗的额度已经发生，等 5 分钟的
    /// 自动间隔太慢。`force` 绕开 worker 的短缓存；连续几轮之间至少隔 20 秒
    /// 才查一次，免得把服务商的余额接口打满。
    private var lastRunBalanceRefresh = Date.distantPast

    private func refreshBalancesAfterRun() {
        guard Date().timeIntervalSince(lastRunBalanceRefresh) >= 20 else { return }
        lastRunBalanceRefresh = Date()
        Task { [weak self] in
            _ = await ProviderBalanceStore.shared.refresh(force: true)
            self?.updateBalanceRing()
        }
    }

    /// 回到前台时若上次查询已超过自动间隔，就再查一次：页面没有重新出现时
    /// `viewDidAppear` 不会跑，数字会停在离开时那一刻。
    @objc private func refreshBalancesWhenStale() {
        let selection = chat.flatMap { ComposerModelSelection.selection(for: $0.id) }
        guard let provider = selection?.provider,
              ProviderBalanceStore.shared.current(for: provider, accountID: selection?.storeID) != nil,
              ProviderBalanceStore.shared.stale()
        else { return }
        refreshBalances()
    }

    @objc private func balanceChanged() {
        updateBalanceRing()
    }

    private func updateBalanceRing() {
        let selection = chat.flatMap { ComposerModelSelection.selection(for: $0.id) }
        composer.modelBar.setBalance(ProviderBalanceStore.shared.current(for: selection?.provider, accountID: selection?.storeID))
    }

    /// The balance ring's page: all providers' figures and a manual refresh.
    private func presentBalanceSheet() {
        guard presentedViewController == nil else { return }
        let page = ProviderBalancesController()
        let navigation = SheetNavigationController(rootViewController: page)
        navigation.modalPresentationStyle = .pageSheet
        present(navigation, animated: true)
    }

    /// 模型选择器用量页独立呈现；返回仍留在模型列表，不替换原余额入口。
    private func presentQuotaSheet(for account: AgentAccount) {
        guard let sheet = modelSheet, !sheet.isBeingDismissed, sheet.presentedViewController == nil else { return }
        let page = ProviderQuotaDetailController(
            account: account,
            initialQuota: nil,
            allowsAccountManagement: false,
            onAccountsChanged: { [weak self, weak sheet] in
                guard let self, let sheet, let id = chat?.id else { return }
                refreshModelSheet(sheet, for: id)
            },
        )
        let navigation = SheetNavigationController(rootViewController: page)
        navigation.modalPresentationStyle = .pageSheet
        if let presentation = navigation.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            presentation.prefersGrabberVisible = true
        }
        sheet.present(navigation, animated: true)
    }

    // 只更新同一账号当前模型的快照，空列表表示该模型明确没有档位。
    @objc private func modelListingChanged(_ note: Notification) {
        guard let id = chat?.id, var selected = ComposerModelSelection.selection(for: id),
              let provider = note.object as? AgentProvider, provider == selected.provider,
              let storeID = note.userInfo?["storeID"] as? String,
              AccountPreferences.storageKey(provider: provider, storeID: storeID) == AccountPreferences.storageKey(provider: provider, storeID: selected.storeID),
              let levels = note.userInfo?["levels"] as? [String: [AgentReasoningEffort]],
              let efforts = levels[selected.model], selected.supportedEfforts != efforts else { return }
        selected.supportedEfforts = efforts
        ComposerModelSelection.choose(selected, for: id)
    }

    @objc private func accountNamesChanged() {
        updateModelSelection()
        if let id = chat?.id, let sheet = modelSheet,
           presentedViewController === sheet, !sheet.isBeingDismissed {
            refreshModelSheet(sheet, for: id)
        }
    }

    /// A model disabled in Settings stops being the one the next message uses.
    @objc private func enabledModelsChanged() {
        ensureModelSelection()
        // The WeChat channel offers a phone the models this device offers, so
        // it hears the change as the page does.
        Task {
            await WeChatModelList.pushIfChanged()
            await ChannelLanguage.pushWeChatIfChanged()
        }
        if let id = chat?.id, let sheet = modelSheet,
           presentedViewController === sheet, !sheet.isBeingDismissed {
            refreshModelSheet(sheet, for: id)
        }
    }

    /// The list scrolls clear of the composer, and of the keyboard under it.
    private func updateMessageListInsets() {
        let covered = max(view.bounds.height - composer.frame.minY + 8, 0)
        let bottom = max(covered - view.safeAreaInsets.bottom, 0)
        // 搜索条打开时顶部多让出它的高度：条挂在导航栏下，列表内容从
        // 它下面开始读。收起时回到导航栏的常规 inset。
        let top = (view.safeAreaInsets.top) + searchListInset
        if messageList.contentInset.top != top {
            messageList.contentInset.top = top
        }
        if messageList.contentInset.bottom != bottom + 16 {
            // a reader at the latest message, or following a turn, stays there
            let keepsLatest = historyWindow == nil && !isReadingPanel && visiblePausedThought == nil
                && (holdsLatestMessage || distanceFromLatestMessage <= 2)
            messageList.contentInset.bottom = bottom + 16
            if keepsLatest, !messageList.hasActiveReaderScroll {
                if UIView.inheritedAnimationDuration > 0 {
                    // The composer is springing to a new height: the list
                    // rides the same animation. `scrollToBottom(animated:
                    // false)` would jump there ahead of it, since ListView
                    // keeps its own placements out of a caller's animation;
                    // the public setter is the one it leaves to the host.
                    messageList.contentOffset = messageList.maximumContentOffset
                } else {
                    // Opening and keyboard layout place the list immediately;
                    // only a new transcript update animates following output.
                    messageList.scrollToBottom(animated: false)
                }
            }
        }
        if messageList.verticalScrollIndicatorInsets.bottom != bottom {
            messageList.verticalScrollIndicatorInsets.bottom = bottom
        }
    }

    /// Show saved IDs and previously verified models immediately; cached choices
    /// stay available while a fresh account and context-window read is in flight.
    @objc private dynamic func presentModelSheet() {
        guard let id = chat?.id, presentedViewController == nil else { return }
        let sheet = ComposerChoiceSheet(heading: String(localized: "Model"), groups: [])
        modelSheet = sheet
        sheet.onRetry = { [weak self, weak sheet] in
            guard let self, let sheet, self.chat?.id == id else { return }
            self.refreshModelSheet(sheet, for: id)
        }
        refreshModelSheet(sheet, for: id)
        ComposerChoiceSheet.present(sheet, from: self)
    }

    private func configureModelChoice() {
        guard let chat, let record = runtime.records[chat.id], !record.summary.isWorking, !record.isSending,
              let sessionID = record.sessionID, record.task != nil else { return }
        let choice = ChatModelChoice(for: chat.id)
        guard let provider = choice.provider, let model = choice.model else { return }
        var request = AgentConfigureRequest(sessionID: sessionID, provider: provider, accountID: choice.accountID, model: model,
                                            reasoningEffort: choice.single?.effort, serviceTier: choice.single?.tier)
        request.modelGroup = ModelGroupStore.snapshot(choice.group)
        // 忙碌或关闭的会话将在下次发送时应用选择。
        Task { _ = try? await ApelinService.app.agentConfigure(request) }
    }


    private func previewModelGroups(for id: UUID) -> (groups: [ComposerChoiceSheet.Group], allowsCachedSelection: Bool) {
        let models = EnabledModels.selectedModelIDs()
        if let cached = ProviderAccountSnapshotStore.shared.accounts {
            let accounts = EnabledModels.accounts(from: cached.filter { $0.models != nil })
            if !accounts.isEmpty { return (modelGroups(accounts, for: id), true) }
        }
        if let cached = modelAccounts.preview(for: models) {
            let accounts = EnabledModels.accounts(from: cached.filter { $0.models != nil })
            if !accounts.isEmpty { return (modelGroups(accounts, for: id), true) }
        }
        let selection = ComposerModelSelection.selection(for: id)
        let groups = EnabledModels.configuredAccounts.compactMap { entry -> ComposerChoiceSheet.Group? in
            guard let ids = models[entry.key], !ids.isEmpty else { return nil }
            let account = AgentAccount(provider: entry.provider, method: .apiKey, signedIn: false, storeID: entry.storeID)
            return ComposerChoiceSheet.Group(
                title: AccountNames.groupTitle(for: account),
                note: Preferences.ProviderNotes.note(for: entry.provider, storeID: entry.storeID),
                titleUsesAccent: AccountNames.customName(
                    for: account.provider, storeID: account.storeID,
                ) != nil,
                choices: ids.map { model in
                    ComposerChoiceSheet.Choice(
                        title: model,
                        isSelected: selection.map {
                            AccountPreferences.matching(account, provider: $0.provider, storeID: $0.storeID) && model == $0.model
                        } ?? false,
                        handler: {},
                    )
                },
            )
        }
        return (groups, false)
    }

    @objc private dynamic func refreshModelSheet(_ sheet: ComposerChoiceSheet, for id: UUID) {
        modelLoader?.cancel()
        let preview = previewModelGroups(for: id)
        sheet.update(groups: preview.groups, loading: true, allowsCachedSelection: preview.allowsCachedSelection)
        modelLoader = Task { [weak self, weak sheet] in
            guard let self, let sheet else { return }
            let start = ProcessInfo.processInfo.systemUptime
            do {
                let listed = try await loadModelAccounts()
                guard !Task.isCancelled, self.chat?.id == id,
                      presentedViewController === sheet, !sheet.isBeingDismissed
                else { return }
                let accounts = EnabledModels.accounts(from: listed.filter { $0.models != nil })
                guard !accounts.isEmpty else {
                    // A saved sign-in that failed to read is not an instruction
                    // to send the reader through setup or pick another model.
                    if listed.contains(where: { $0.signedIn && $0.models == nil }) {
                        sheet.update(groups: [], failure: String(localized: "Models Unavailable"))
                    } else {
                        showModelProviders(after: sheet, for: id)
                    }
                    return
                }
                sheet.update(groups: modelGroups(accounts, for: id))
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                Self.modelLogger.notice("picker choices ready in \(elapsed, privacy: .public) ms")
            } catch {
                guard !Task.isCancelled, self.chat?.id == id,
                      presentedViewController === sheet, !sheet.isBeingDismissed
                else { return }
                let preview = previewModelGroups(for: id)
                sheet.update(
                    groups: preview.groups,
                    failure: error.readableMessage,
                    allowsCachedSelection: preview.allowsCachedSelection,
                )
            }
        }
    }

    /// An empty answer can beat the presentation animation. Wait for that
    /// transition before replacing the sheet, and never reopen one the reader
    /// dismissed or one whose conversation has changed.
    @objc private dynamic func showModelProviders(after sheet: ComposerChoiceSheet, for id: UUID) {
        let replace = { [weak self, weak sheet] in
            guard let self, let sheet, self.chat?.id == id,
                  self.presentedViewController === sheet, !sheet.isBeingDismissed
            else { return }
            sheet.dismiss(animated: true) { [weak self] in
                guard let self, self.chat?.id == id, self.presentedViewController == nil else { return }
                self.presentPageAsFormSheet(ModelProvidersController())
            }
        }
        if sheet.isBeingPresented, let transition = sheet.transitionCoordinator,
           transition.animate(alongsideTransition: nil, completion: { _ in replace() }) {
            return
        }
        replace()
    }

    /// Revalidate on each read, joining one already in flight. A preferences
    /// change while it runs asks again with the new IDs, never publishes the
    /// old account answer as the new choices.
    private func loadModelAccounts() async throws -> [AgentAccount] {
        let logger = Self.modelLogger
        while true {
            try Task.checkCancellation()
            let models = EnabledModels.selectedModelIDs()
            let accounts = try await modelAccounts.value(for: models) { models in
                let start = ProcessInfo.processInfo.systemUptime
                let response = try await ApelinService.app.agentAccountList(extraModels: models, onlyExtraModels: true)
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                logger.notice("account request including connection and worker: \(elapsed, privacy: .public) ms")
                return response.accounts
            }
            if models == EnabledModels.selectedModelIDs() { return accounts }
        }
    }

    /// One group per signed-in provider, only after the current read answered.
    private func modelGroups(_ accounts: [AgentAccount], for id: UUID) -> [ComposerChoiceSheet.Group] {
        let selected = ComposerModelSelection.selection(for: id)
        let selectedGroup = ModelGroupStore.selected(for: id)
        var sections: [ComposerChoiceSheet.Group] = []
        let saved = ModelGroupStore.groups.filter { !$0.members.isEmpty }
        if !saved.isEmpty {
            sections.append(.init(title: String(localized: "Model Groups"), choices: saved.map { group in
                ComposerChoiceSheet.Choice(title: group.name, subtitle: group.summaryText, isSelected: group.id == selectedGroup?.id) { [weak self] in
                    guard let self, self.chat?.id == id else { return }
                    ModelGroupStore.select(group, for: id)
                    self.configureModelChoice()
                }
            }))
        }
        return sections + accounts.map { account in
            ComposerChoiceSheet.Group(
                title: AccountNames.groupTitle(for: account),
                note: Preferences.ProviderNotes.note(for: account.provider, storeID: account.storeID),
                titleUsesAccent: AccountNames.customName(
                    for: account.provider, storeID: account.storeID,
                ) != nil,
                quota: { [weak self] in self?.presentQuotaSheet(for: account) },
                choices: (account.models ?? []).map { model in
                    ComposerChoiceSheet.Choice(
                        // The name the catalog gives it, with the provider's own
                        // id under it: the id is what the conversation sends.
                        title: account.displayName(for: model),
                        subtitle: account.catalogTitle(for: model) == nil ? nil : model,
                        isSelected: selectedGroup == nil && (selected.map {
                            AccountPreferences.matching(account, provider: $0.provider, storeID: $0.storeID) && model == $0.model
                        } ?? false),
                        modelTest: ModelParameters.testRequest(for: account, model: model),
                        badges: account.abilityBadges(for: model),
                    ) { [weak self] in
                        guard let self, self.chat?.id == id else { return }
                        ChatActions.switchModel(
                            to: Self.selection(of: model, in: account),
                            named: account.displayName(for: model),
                            catalogWindow: Self.window(of: model, in: account),
                            for: id,
                            runtime: runtime,
                            from: self,
                        )
                    }
                },
            )
        }
    }


    /// The magnifier on the bar: find a message in this conversation and go
    /// to it. Only text the page can show is indexed; a tool's raw output is
    /// not a thing a reader can scroll to. 照 Minis：聊天页顶部内嵌搜索条，
    /// 不再弹独立表单页；🔍 只是打开它的入口。
    private let searchLens = ChatSearchLens()
    @objc dynamic func presentMessageSearch(from button: UIView? = nil) {
        if inlineSearch.isActive {
            inlineSearchBar.field.becomeFirstResponder()
            return
        }
        view.endEditing(true)
        inlineSearch.activate()
        setSearchBarShown(true)
        inlineSearchBar.field.text = ""
        inlineSearchBar.update(counter: nil, hasResults: false)
        inlineSearchBar.field.becomeFirstResponder()
        view.layoutIfNeeded()
        searchLens.reveal(from: button, near: radar, field: inlineSearchBar.field, host: navigationController?.view ?? view)
    }

    private var searchTask: Task<Void, Never>?
    private var searchJumpTask: Task<Void, Never>?
    private var searchGesture = UUID()

    private lazy var inlineSearch: ChatInlineSearch = {
        let search = ChatInlineSearch()
        search.onUpdate = { [weak self, weak search] in
            guard let self, let search else { return }
            inlineSearchBar.update(counter: search.counterText, hasResults: search.hasResults, busy: search.isSearching)
            guard shownRows.contains(where: { $0.searchBody != nil }) || search.hasResults else { return }
            let place = currentReadingPlace()
            showTranscript(messages, animated: false)
            if let place, !readerIsMoving {
                readingPlace = place
                restoreReadingPlace()
            }
        }
        search.onNotice = { [weak self] in self?.inlineSearchBar.showNotice($0) }
        search.onNavigate = { [weak self] in self?.navigateSearch(to: $0) }
        return search
    }()

    private func cancelSearchJump() {
        searchLens.cancelLens()
        searchGesture = UUID()
        searchJumpTask?.cancel()
        searchJumpTask = nil
    }

    private func closeSearch() {
        guard searchBarTopShown else { return }
        cancelSearchJump()
        searchTask?.cancel()
        searchTask = nil
        inlineSearchBar.field.resignFirstResponder()
        inlineSearchBar.field.text = ""
        inlineSearch.deactivate()
        setSearchBarShown(false)
        updateLatestMessageButton()
    }

    private func changeSearch(_ text: String) {
        guard searchBarTopShown else { return }
        cancelSearchJump()
        searchTask?.cancel()
        searchTask = nil
        inlineSearch.begin(text)
        scheduleSearch(navigate: true)
    }

    private func refreshSearchIfNeeded(in id: UUID) {
        guard searchTask == nil, let previous = inlineSearch.results, runtime.historyIsReady(id) else { return }
        let index = runtime.historyIndex(id)
        guard previous.eventCount != index.count || previous.revision != index.revision else { return }
        scheduleSearch(navigate: false)
    }

    /// 等待中发生手动滚动时只更新计数和颜色，不抢位置。
    private func scheduleSearch(navigate: Bool, retry: Bool = true) {
        guard let id = chat?.id, let runtime, inlineSearch.isActive, !inlineSearch.query.isEmpty else { return }
        searchTask?.cancel()
        let query = inlineSearch.query
        let gesture = searchGesture
        let previous = inlineSearch.results
        searchTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: navigate ? 220_000_000 : 450_000_000)
                let snapshot = try await runtime.searchHistory(id, query: query, reusing: previous)
                guard !Task.isCancelled, let self, chat?.id == id, inlineSearch.query == query else { return }
                searchTask = nil
                let index = runtime.historyIndex(id)
                let canJump = navigate && searchGesture == gesture && !readerIsMoving
                if let snapshot, snapshot.revision != index.revision || snapshot.turnCount != index.turnCount {
                    scheduleSearch(navigate: canJump, retry: retry)
                    return
                }
                if !historyPreviewRows.isEmpty, !readerIsMoving { finishPreviewIfReady() }
                inlineSearch.accept(snapshot)
                if canJump, let match = inlineSearch.current { navigateSearch(to: match, retry: retry) }
                refreshSearchIfNeeded(in: id)
            } catch {
                guard !Task.isCancelled, let self, chat?.id == id else { return }
                searchTask = nil
                inlineSearch.accept(nil)
                presentNotice(title: "Unable to Load Conversation", message: error.readableMessage)
            }
        }
    }

    /// 复用滑轨的历史预读和版本校验，跨页后仍按消息 ID 和字符范围定位。
    private func navigateSearch(to match: ChatSearchResults.Match, retry: Bool = true) {
        cancelSearchJump()
        cancelRulerJump()
        guard let id = chat?.id, let runtime, !messageRuler.isScrubbing else { return }
        stopLatestMessageMotion()
        followedTurn = nil
        holdsLatestMessage = false
        readingPlace = nil
        needsInitialScroll = false
        messageList.cancelCurrentScrolling()
        finishPreviewIfReady()
        let needsPage = !shownRows.contains { $0.id == match.messageID }
        searchJumpTask = Task { [weak self] in
            if needsPage, let anchor = match.anchor {
                let ready = await runtime.prepareRulerJump(in: id, to: anchor)
                guard !Task.isCancelled, let self, chat?.id == id, inlineSearch.current == match else { return }
                if ready, let window = runtime.historyIndex(id).window(around: anchor) {
                    loadHistoryWindow(window, jumping: true)
                }
            }
            guard !Task.isCancelled, let self, chat?.id == id, inlineSearch.current == match else { return }
            guard shownRows.contains(where: { $0.id == match.messageID && $0.searchBody?.current == match.range }) else {
                if retry { scheduleSearch(navigate: true, retry: false) }
                return
            }
            // 先挂载目标行，再按字形位置校正估高与键盘变化。后来的手势可随时中断。
            for pass in 0 ..< 6 {
                if pass > 0 { try? await Task.sleep(nanoseconds: 32_000_000) }
                guard !Task.isCancelled, chat?.id == id, inlineSearch.current == match,
                      !readerIsMoving, view.window != nil else { return }
                if centerSearchMatch(match), pass >= 2 { break }
            }
            if !Task.isCancelled, inlineSearch.current == match, chat?.id == id, !readerIsMoving,
               let row = messageList.rowView(for: match.messageID) as? ChatSearchRow,
               let rect = row.searchText.rect(for: match.range, in: messageList) {
                searchLens.highlight(rect, in: messageList)
            }
            updateLatestMessageButton()
            searchJumpTask = nil
        }
    }

    private func centerSearchMatch(_ match: ChatSearchResults.Match) -> Bool {
        view.layoutIfNeeded()
        messageList.layoutIfNeeded()
        let id = match.messageID
        guard shownRows.contains(where: { $0.id == id }) else { return false }
        let row = messageList.rowView(for: id) as? ChatSearchRow
        let rect = row?.searchText.rect(for: match.range, in: messageList)
        let top = max(messageList.adjustedContentInset.top, topBlur.frame.maxY) + 8
        let bottom = messageList.bounds.height - messageList.adjustedContentInset.bottom - 8
        let center = top + max(0, bottom - top) / 2
        let wanted = rect.map { $0.midY - center } ?? (messageList.rectForRow(with: id).minY - top)
        let y = min(max(wanted, messageList.minimumContentOffset.y), messageList.maximumContentOffset.y)
        if abs(y - messageList.contentOffset.y) < 0.5 { return rect != nil }
        messageList.setContentOffset(CGPoint(x: messageList.contentOffset.x, y: y), animated: false)
        messageList.layoutIfNeeded()
        return false
    }

    private lazy var inlineSearchBar: ChatInlineSearchBar = {
        let bar = ChatInlineSearchBar()
        bar.onQueryChange = { [weak self] text in self?.changeSearch(text) }
        bar.onNext = { [weak self] in self?.inlineSearch.next() }
        bar.onPrevious = { [weak self] in self?.inlineSearch.previous() }
        bar.onDone = { [weak self] in self?.closeSearch() }
        bar.isHidden = true
        bar.alpha = 0
        return bar
    }()

    /// 搜索条是否已挂上（内嵌时代的开关；旧弹窗时期的阅读位置变量不再需要）。
    private var searchBarTopShown = false

    private func setSearchBarShown(_ shown: Bool) {
        guard searchBarTopShown != shown else { return }
        searchBarTopShown = shown
        if shown {
            inlineSearchBar.layer.removeAllAnimations()
            if inlineSearchBar.superview != nil {
                inlineSearchBar.alpha = 1
                return
            }
            view.addSubview(inlineSearchBar)
            inlineSearchBar.snp.makeConstraints { make in
                make.leading.equalTo(view.safeAreaLayoutGuide).offset(12)
                make.trailing.equalTo(view.safeAreaLayoutGuide).offset(-12)
                inlineSearchBarTopConstraint = make.top.equalTo(view.safeAreaLayoutGuide).offset(6).constraint
                make.height.equalTo(40)
            }
            inlineSearchBar.isHidden = false
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.2) {
                self.inlineSearchBar.alpha = 1
            }
        } else {
            UIView.animate(
                withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.2,
                animations: { self.inlineSearchBar.alpha = 0 },
            ) { _ in
                guard !self.searchBarTopShown else { return }
                self.inlineSearchBar.removeFromSuperview()
                self.inlineSearchBarTopConstraint = nil
                self.view.setNeedsLayout()
            }
        }
        view.setNeedsLayout()
    }

    /// 搜索条的顶部约束，收起时移除。
    private var inlineSearchBarTopConstraint: Constraint?

    /// 搜索打开时列表顶部多让出一条搜索条的高度；列表内容随之滚动。
    private var searchListInset: CGFloat {
        searchBarTopShown ? inlineSearchBar.frame.height + 14 : 0
    }

    private static func roleLabel(_ role: ChatMessage.Role) -> String {
        switch role {
        case .user: String(localized: "You")
        case .assistant: String(localized: "Assistant")
        case .compaction: String(localized: "Summary")
        case .approval: String(localized: "Approval")
        case .turn, .taskStatus, .thinking, .tool: String(localized: "Activity")
        }
    }

    /// The sparks were tapped: the levels this model offers, in the same sheet.
    /// The pick is the reader's own, kept apart from the model, so a later
    /// model that offers it gets it back.
    private func presentEffortSheet() {
        guard let id = chat?.id, let selection = ComposerModelSelection.selection(for: id),
              !selection.effectiveEfforts.isEmpty,
              presentedViewController == nil
        else { return }
        let current = selection.effort
        let choices = selection.effectiveEfforts.map { effort in
            ComposerChoiceSheet.Choice(
                title: ComposerModelBar.title(for: effort),
                isSelected: effort == current,
            ) { ComposerModelSelection.setEffort(effort, for: id) }
        }
        ComposerChoiceSheet.present(
            ComposerChoiceSheet(
                heading: String(localized: "Reasoning Effort"),
                groups: [ComposerChoiceSheet.Group(choices: choices)],
            ),
            from: self,
        )
    }

    /// The hare was tapped: the standard speed and the faster tiers this model
    /// offers. A model with one tier hides the control, so this is never empty.
    private func presentTierSheet() {
        guard let id = chat?.id, let selection = ComposerModelSelection.selection(for: id),
              !selection.effectiveTiers.isEmpty,
              presentedViewController == nil
        else { return }
        let tiers = selection.effectiveTiers
        let current = selection.tier
        let choices = ([nil] + tiers.map { $0 as AgentServiceTier? }).map { tier in
            ComposerChoiceSheet.Choice(
                title: ComposerModelBar.title(for: tier),
                isSelected: tier == current,
            ) { ComposerModelSelection.setTier(tier, for: id) }
        }
        ComposerChoiceSheet.present(
            ComposerChoiceSheet(
                heading: String(localized: "Speed"),
                groups: [ComposerChoiceSheet.Group(choices: choices)],
            ),
            from: self,
        )
    }
}

extension ChatController {
    /// `model` of `account` with what the catalog says it offers. The
    /// reader's effort and speed are kept apart (`ComposerModelPreferences`),
    /// so picking a model that lacks them does not lose them.
    private static func selection(of model: String, in account: AgentAccount) -> ComposerModelSelection {
        ComposerModelSelection(
            provider: account.provider,
            storeID: account.storeID,
            model: model,
            supportedEfforts: AgentReasoningEffort.allCases.filter {
                account.reasoningEfforts?[model]?.contains($0) == true
            },
            supportedTiers: account.serviceTiers?[model] ?? [],
        )
    }

    /// What the model holds, as the pick is judged against it: the figure the
    /// reader set for it, and the catalogs' where they set none — the pair the
    /// model's own settings page shows.
    private static func window(of model: String, in account: AgentAccount) -> Int? {
        ModelParameters.values(for: account.provider, storeID: account.storeID, model: model).contextWindow
            ?? account.capabilities?[model]?.contextWindow
    }

    /// With no model picked, or one no longer offered, the first offered
    /// model is picked; with none offered the bar keeps asking. A model the
    /// catalog still lists takes the catalog's efforts and tiers again. The
    /// catalogue is the judge here: a model the reader picked by hand stays,
    /// whatever the exclusions say — they only narrow what the auto-switch
    /// may pick, never what the reader may. A signed-in account whose
    /// sign-in did not read this time lists no models; its model is kept
    /// rather than swapped for another's.
    func ensureModelSelection() {
        selectionCheck?.cancel()
        guard let id = chat?.id else { return }
        // 冷启动时先用上次成功快照恢复默认模型，下面仍会读取最新账号来修正能力信息。
        if ComposerModelSelection.selection(for: id) == nil,
           let snapshot = ProviderAccountSnapshotStore.shared.accounts,
           let account = EnabledModels.accounts(from: snapshot).first,
           let model = account.models?.first
        {
            ComposerModelSelection.choose(Self.selection(of: model, in: account), for: id)
        }
        selectionCheck = Task {
            guard let listed = try? await loadModelAccounts(),
                  !Task.isCancelled, self.chat?.id == id
            else { return }
            if let current = ComposerModelSelection.selection(for: id) {
                if let account = listed.first(where: {
                    $0.signedIn && AccountPreferences.matching($0, provider: current.provider, storeID: current.storeID)
                }) {
                    if account.models == nil || account.models?.contains(current.model) == true {
                        let refreshed = Self.selection(of: current.model, in: account)
                        if refreshed.storeID != current.storeID
                            || refreshed.supportedEfforts != current.supportedEfforts
                            || refreshed.supportedTiers != current.supportedTiers
                        {
                            ComposerModelSelection.choose(refreshed, for: id)
                        }
                        return
                    }
                }
                // 已有选择就不再动：账号这一次没答上（凭据未就绪、请求被裁剪、
                // 端点临时不可用）不构成换模型的理由。真的想清掉一个选择，
                // 设置里的启用模型页会明说；点输入框、进对话都不该换。
                Self.modelLogger.notice(
                    "keep current selection \\(current.provider.rawValue, privacy: .public) \\(current.model, privacy: .public): this read did not list it",
                )
                return
            }
            let accounts = EnabledModels.accounts(from: listed.filter { $0.models != nil })
            guard let account = accounts.first, let model = account.models?.first else { return }
            ComposerModelSelection.choose(Self.selection(of: model, in: account), for: id)
        }
    }

    /// The runtime put `id`'s draft back, or emptied it: a message its run
    /// never took, a send that failed, or a returned one the host had taken.
    func restoreDraft(for id: UUID) {
        guard chat?.id == id, let draft = runtime.records[id]?.draft else { return }
        composer.restore(draft: draft)
    }

    /// A stopped run's queued messages went back to `id`'s composer: the
    /// reader is told when they next see the conversation, now if they do.
    func unsentReturned(_ returned: DroppedMessages.Returned, to id: UUID) {
        let earlier = unsent[id] ?? (0, 0)
        unsent[id] = (earlier.messages + returned.messages, earlier.attachmentsLeftOut + returned.attachmentsLeftOut)
        sayUnsent()
    }

    /// Says what went back to the composer of the conversation on screen,
    /// spoken too: nothing else marks it.
    @objc private func sayUnsent() {
        guard let chat, view.window != nil, UIApplication.shared.applicationState == .active,
              let returned = unsent.removeValue(forKey: chat.id)
        else { return }
        let title = String(localized: "\(returned.messages) Messages Not Sent")
        let message = returned.attachmentsLeftOut > 0
            ? String(localized: "\(returned.attachmentsLeftOut) attachments could not be put back")
            : String(localized: "Back in the input box")
        SPIndicator.present(title: title, message: message, preset: .error, haptic: .warning)
        UIAccessibility.post(notification: .announcement, argument: [title, message].joined(separator: ", "))
    }

    /// The keyboard up in the composer, now if the page is on screen, else
    /// once it is: a link's prompt waits there for the reader's Send.
    func beginTyping() {
        guard view.window != nil else {
            typesOnAppear = true
            return
        }
        composer.beginEditing()
    }

    /// `text` as the reader's next message, as if typed and sent; during a
    /// reply, the run takes it at its next step.
    func sendPrompt(_ text: String) {
        guard chat != nil else { return }
        onComposerSubmit(draft: ComposerDraft(text: text)) {}
    }
}

extension ChatController: ComposerCommandContext {
    func compactConversation() {
        guard let chat else { return }
        ChatActions.askToCompact(for: chat.id, runtime: runtime, from: self)
    }

    func showUsage() {
        guard let chat else { return }
        let usage = runtime.transcript(chat.id).contextUsage
        let sessionID = runtime.records[chat.id]?.sessionID
        guard sessionID != nil || usage != nil else {
            presentNotice(
                title: "No Usage Yet",
                message: "This conversation has not made a request yet.",
            )
            return
        }
        // The session id names the用量记录；还没有会话 id（未发出过请求）时
        // 详情页按空记录展示，上下文卡仍给得出占用。
        presentChatUsageDetail(sessionID: sessionID ?? "", usage: usage)
    }

    /// The conversation's team, read from the host's assignment ledger: which
    /// conversations it opened, what each was asked for, what the host
    /// verified and what is still missing. Read-only — no accept, amend or
    /// stop — and a member is opened through the root's own open, never by
    /// moving the sidebar from here.
    func showTeam() {
        guard let chat else { return }
        guard let sessionID = runtime.records[chat.id]?.sessionID else {
            presentNotice(
                title: "No Team Yet",
                message: "This conversation has not delegated work to other conversations.",
            )
            return
        }
        let page = TeamLedgerController(sessionID: sessionID)
        page.onOpenChild = { [weak self] child in
            guard let self else { return }
            dismiss(animated: true) { [weak self] in
                self?.openTeamMember(child)
            }
        }
        let sheet = UINavigationController(rootViewController: page)
        sheet.modalPresentationStyle = .formSheet
        present(sheet, animated: true)
    }

    /// A member conversation, by its session ID: taken in by the runtime when
    /// the app has no row for it yet, then handed to the root's open
    /// (`onOpenChat`), which moves the sidebar's highlight with the page.
    private func openTeamMember(_ sessionID: String) {
        Task { @MainActor in
            guard let destination = await ChatLinkTarget.resolve(.conversation(sessionID), in: runtime),
                  case let .chat(summary) = destination
            else { return }
            onOpenChat?(summary)
        }
    }

    /// 常规事件只检查这一批发生变化的会话。切换会话、增删或重载时重建集合。
    @objc dynamic func refreshConversationCenter(changed: Set<UUID>? = nil, summariesChanged: Bool = true, animated: Bool = true) {
        guard isViewLoaded, let runtime, let current = chat?.id else { return }
        let previous = radarStates
        if let changed {
            for id in changed where id != current {
                radarStates[id] = runtime.radarState(for: id)
            }
        } else {
            radarStates = [:]
            for id in runtime.records.keys where id != current {
                radarStates[id] = runtime.radarState(for: id)
            }
        }
        if changed == nil || previous != radarStates {
            radar.show(radarStates, current: current, waiting: radarStates.values.filter { $0 != .working }.count,
                       animated: animated && allowsTaskEffects && !needsInitialScroll)
        }
        conversationSheet?.update(radarStates, summariesChanged: summariesChanged)
        if ChatMotion.enabled(.achievements), radarStates.count >= 4,
           runtime.records.values.lazy.filter({ $0.summary.isWorking && $0.replay == nil && $0.run != .ended && $0.run != .stopping }).prefix(5).count == 5,
           ChatMilestone.octopus.unlock() {
            showMilestone(.octopus)
        }
    }

    private func showMilestone(_ badge: ChatMilestone) {
        guard allowsTaskEffects, chat != nil, !needsInitialScroll else { return }
        medal.presentBadge(badge, in: view)
    }

    private func playChatSignal(_ signal: ChatSignal) {
        guard isViewLoaded, view.window != nil, ChatBarMotion.visible else { return }
        switch signal {
        case let .transfer(source, other, returning):
            guard ChatMotion.allows(.transfer),
                  let peer = runtime.records.values.first(where: { $0.sessionID == other })?.summary.id,
                  peer != source else { return }
            let from = returning ? peer : source
            let to = returning ? source : peer
            radar.transfer(from: from, to: to)
            conversationSheet?.transfer(from: from, to: to)
        case let .factory(source, success):
            guard source == chat?.id, ChatMotion.allows(.factory), allowsTaskEffects, !needsInitialScroll,
                  let turn = projectedTask?.turn, projectedTask?.phase.terminal == false else { return }
            let rowID = ChatTranscript.rowID(forTask: turn)
            guard let row = messageList.rowView(for: rowID) as? ChatTaskStatusRow,
                  messageList.bounds.inset(by: messageList.adjustedContentInset).intersects(messageList.rectForRow(with: rowID)) else { return }
            row.finishFactory(turn, success: success)
        case let .milestone(badge):
            if badge != .crown { showMilestone(badge) }
        }
    }

    @objc private dynamic func presentConversationHistory() {
        presentConversationCenter(.history)
    }

    private func presentConversationCenter(_ initial: ChatHistorySheetController.Page) {
        guard presentedViewController == nil, let current = chat else { return }
        refreshConversationCenter(animated: false)
        let page = ChatHistorySheetController(
            runtime: runtime, currentChatID: current.id, currentProjectName: current.projectName,
            page: initial, signals: radarStates
        )
        page.onSelect = { [weak self] id in
            guard let self, self.chat?.id == current.id, let summary = self.runtime.summary(id) else { return }
            self.onSelectHistoryChat?(summary)
        }
        conversationSheet = page
        presentPageAsFormSheet(page)
    }

    func send(prompt: String) {
        sendPrompt(prompt)
    }

    func fillComposer(with text: String) {
        var draft = composer.draft
        draft.text = text
        composer.restore(draft: draft)
        composer.publishNewEditorStatus()
        composer.beginEditing()
    }
}

extension ChatController: ComposerView.Delegate {
    func onComposerSubmit(draft: ComposerDraft, completion: @escaping @MainActor () -> Void) {
        // 附件始终走原消息通道，不能在执行无附件命令时静默丢弃。
        if draft.attachments.isEmpty, let named = composer.commands.leading(in: draft.text) {
            switch named.command.kind {
            case .action:
                guard let action = composer.commands.action(named: named.command.name) else { completion(); return }
                action.run(arguments: named.arguments, in: self)
                var cleared = composer.draft
                cleared.text = ""
                composer.restore(draft: cleared)
                composer.publishNewEditorStatus()
                completion()
                return
            case .skill:
                // 原始 /name 参数作为消息发送，智能体再按名称读取技能。
                break
            case .plugin:
                guard let item = named.plugin else { completion(); return }
                var payload: [String: JSONValue] = [
                    "command": .string(item.name),
                    "args": .string(named.arguments),
                ]
                if let chat {
                    payload["chatID"] = .string(chat.id.uuidString)
                    if let project = chat.projectName {
                        payload["project"] = .string(project)
                    }
                }
                Task { @MainActor [weak self] in
                    await LurosPluginUISlotManager.shared.performSlotAction(
                        pluginID: item.pluginID,
                        surface: "command",
                        targetID: item.name,
                        payload: .object(payload),
                        from: self
                    )
                    completion()
                }
                return
            }
        }
        guard let chat else {
            completion()
            return
        }
        let settings = WorkflowSettings.effective(for: chat.id, project: chat.projectName)
        let working = runtime.records[chat.id]?.summary.isWorking == true
        switch settings.route(active: workflowActive(chat.id), working: working) {
        case .blocked:
            completion()
            presentNotice(title: "Collaborative Workflow", message: String(localized: "Finish or cancel the current workflow first."))
        case .ordinary:
            submitMessage(draft, workflow: nil, completion: completion)
        case .workflow:
            // 同步返回，确认前不清空草稿。
            completion()
            startWorkflow(draft, in: chat)
        }
    }

    private func canChangeWorkflow(_ id: UUID) -> Bool {
        chat?.id == id && !workflowActive(id) && runtime.records[id]?.summary.isWorking == false
    }

    private func startWorkflow(_ draft: ComposerDraft, in chat: ChatSummary) {
        guard !checkingWorkflow, presentedViewController == nil else { return }
        guard self.chat?.id == chat.id else { return }
        guard !workflowActive(chat.id) else {
            presentNotice(title: "Collaborative Workflow", message: String(localized: "Finish or cancel the current workflow first."))
            return
        }
        guard runtime.records[chat.id]?.summary.isWorking == false else { return }
        guard draft.attachments.isEmpty else {
            presentNotice(title: "Remove Attachment", message: String(localized: "Collaborative Workflow"))
            return
        }
        guard !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            presentNotice(title: "Enter text in the chat first", message: String(localized: "Collaborative Workflow"))
            return
        }
        let editor = composer.draft
        let settings = WorkflowSettings.effective(for: chat.id, project: chat.projectName)
        let single = ChatModelChoice(for: chat.id).single.map { WorkflowModel(provider: $0.provider, model: $0.model, accountID: $0.storeID) }
        let modelNotice = settings.modelMode == .single
            ? String(localized: "Choose an available chat model before starting the workflow.")
            : String(localized: "Use the workflow button to select an available model for each stage.")
        guard let stages = settings.resolvedStages(single: single) else {
            presentNotice(title: "Collaborative Workflow", message: modelNotice)
            return
        }
        let revision = runtime.workflowStatus(chat.id)?.revision
        let current: @MainActor (ChatController) -> Bool = { page in
            let settings = WorkflowSettings.effective(for: chat.id, project: chat.projectName)
            let currentSingle = ChatModelChoice(for: chat.id).single.map { WorkflowModel(provider: $0.provider, model: $0.model, accountID: $0.storeID) }
            let live = page.composer.draft
            return page.canChangeWorkflow(chat.id) && settings.matches(
                stages, single: currentSingle, editor: editor, live: live, revision: revision, current: page.runtime.workflowStatus(chat.id)?.revision,
            )
        }
        checkingWorkflow = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.checkingWorkflow = false }
            let choices = await self.workflowChoices()
            guard current(self), self.presentedViewController == nil else { return }
            guard settings.available(in: choices, single: single) else {
                self.presentNotice(title: "Collaborative Workflow", message: modelNotice)
                return
            }
            var request = WorkflowRequest(action: .start, design: stages[0], implementation: stages[1], review: stages[2])
            request.revision = revision
            let labels = [String(localized: "Run Mode Plan"), String(localized: "Run Mode Build"), String(localized: "Review")]
            let names = labels.indices.map { labels[$0] + ": " + Self.workflowName(stages[$0]) }
            let warning = String(localized: "Providers may receive chat, project context and long-term memory. Automatic batches may incur extra charges.")
            let title = String(localized: "Start Workflow")
            let body = [warning, names.joined(separator: "\n"), draft.text].joined(separator: "\n\n")
            let alert = UIAlertController(title: title, message: body, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
            alert.addAction(UIAlertAction(title: title, style: .default) { [weak self, request] _ in
                guard let self, current(self) else { return }
                self.submitMessage(draft, workflow: request) {}
                if draft.id == editor.id { self.restoreDraft(for: chat.id) }
            })
            self.present(alert, animated: true)
        }
    }

    private func submitMessage(_ draft: ComposerDraft, workflow: WorkflowRequest?, completion: @escaping @MainActor () -> Void) {
        guard let chat else { completion(); return }
        ConversationNotices.shared.requestAuthorizationIfNeeded()
        // shown at once; the runtime puts the draft back if the send fails
        leaveHistoryWindow()
        let draftID = draft.id
        flight.send(draftID, from: composer.modelBar.sendButton, in: view) { [weak self] in
            guard let self, self.chat?.id == chat.id, !self.isSwitchingChat, !self.readerIsMoving,
                  self.latestMessageDisplayLink == nil || self.distanceFromLatestMessage <= 2,
                  self.historyWindow == nil, self.presentedViewController == nil, self.viewIfLoaded?.window != nil,
                  ConversationNotices.shared.visibleChat === self,
                  let row = self.messageList.rowView(for: draftID) as? ChatMessageRow else { return nil }
            let list = self.messageList
            let viewport = list.bounds.inset(by: list.adjustedContentInset)
            guard viewport.width > 0, viewport.height > 0, viewport.intersects(list.rectForRow(with: draftID)) else { return nil }
            row.layoutIfNeeded()
            guard let bubble = row.flightTarget(for: draftID, in: self.view) else { return nil }
            let visible = bubble.intersection(list.convert(viewport, to: self.view))
            return visible.isEmpty ? nil : visible
        }
        let sending = runtime.submit(draft, to: chat.id, workflow: workflow)
        // One a running turn takes later starts no turn yet: shown once.
        if let row = messages.last, row.id == draft.id, row.isQueued {
            revealLatestMessage()
        }
        flight.targetDidLayout()
        Task {
            defer { completion() }
            do {
                try await sending.value
            } catch is CancellationError {
                flight.withdraw(draftID)
                // Stop 已把原消息撤回并恢复到 composer；无需报为发送失败。
            } catch {
                flight.withdraw(draftID)
                guard self.chat?.id == chat.id, self.notificationSessionID != nil else { return }
                presentNotice(title: "Unable to Send Message", message: error.readableMessage)
            }
        }
    }

    private static func workflowName(_ model: WorkflowModel) -> String {
        let number = model.accountID.flatMap(AgentAccountID.number(of:))
        let account = AccountNames.customName(for: model.provider, storeID: model.accountID)
            ?? (model.provider.displayName + (number.map { " #\($0)" } ?? ""))
        return account + " / " + model.model
    }

    private func modelGroupAction() -> UIKit.UIAction {
        UIKit.UIAction(title: String(localized: "Model Groups"), image: UIImage(systemName: "square.stack.3d.up.fill")) { [weak self] _ in
            guard let self, presentedViewController == nil else { return }
            let groups = ModelGroupsController()
            groups.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak groups] _ in
                groups?.navigationController?.dismiss(animated: true)
            })
            present(UINavigationController(rootViewController: groups), animated: true)
        }
    }

    private func workflowMenu(_ id: UUID, project: String?) -> UIMenu {
        UIMenu(title: String(localized: "Collaborative Workflow"), image: ComposerModelBar.workflowIcon(true), children: [
            workflowOptions(id, project: project),
        ])
    }

    private func workflowActive(_ id: UUID) -> Bool {
        guard let status = runtime.workflowStatus(id) else { return false }
        return status.phase != "ended"
    }

    private func workflowChoices() async -> [WorkflowModel] {
        let accounts = (try? await loadModelAccounts()) ?? []
        return EnabledModels.accounts(from: accounts).flatMap { account in
            (account.models ?? []).map { WorkflowModel(provider: account.provider, model: $0, accountID: account.storeID) }
        }
    }

    @objc dynamic private func workflowOptions(_ id: UUID, project: String?) -> UIDeferredMenuElement {
        UIDeferredMenuElement.uncached { [weak self] finish in
            Task { @MainActor in
                guard let self else { finish([]); return }
                let choices = await self.workflowChoices()
                guard self.chat?.id == id else { finish([]); return }
                finish(self.workflowItems(id, project: project, choices: choices))
            }
        }
    }

    private func workflowItems(_ id: UUID, project: String?, choices: [WorkflowModel]) -> [UIMenuElement] {
        let globalKey = "workflow.global"
        let global = WorkflowSettings.load(globalKey) ?? WorkflowSettings()
        let projectKey = project.map { "workflow.project." + $0 }
        let local = projectKey.flatMap { WorkflowSettings.load($0) }
        let active = WorkflowSettings.effective(for: id, project: project)
        let labels = [String(localized: "Run Mode Plan"), String(localized: "Run Mode Build"), String(localized: "Review")]
        let describe: (WorkflowModel) -> String = { Self.workflowName($0) }
        let locked = workflowActive(id) || runtime.records[id]?.summary.isWorking == true
        let toggle = UIKit.UIAction(title: "仅在当前会话启用", attributes: locked ? .disabled : [], state: active.enabled ? .on : .off) { [weak self] action in
            guard let self, self.canChangeWorkflow(id) else { return }
            let enabled = !WorkflowSettings.effective(for: id, project: project).enabled
            WorkflowSettings.setEnabled(enabled, for: id)
            action.state = enabled ? .on : .off
        }
        func configure(_ title: String, _ key: String, _ settings: WorkflowSettings) -> UIMenu {
            var rows: [UIMenuElement] = []
            if settings.modelMode == .multi {
                for i in labels.indices {
                    let models = choices.map { choice in
                        let current = settings.stages[i]
                        let selected = current == choice
                        return UIKit.UIAction(title: describe(choice), state: selected ? .on : .off) { [weak self] _ in
                            guard self?.chat?.id == id else { return }
                            var next = WorkflowSettings.load(key) ?? settings
                            next.stages[i] = choice
                            next.save(key)
                        }
                    }
                    rows.append(UIMenu(title: labels[i], subtitle: settings.stages[i].map(describe), children: models))
                }
            }
            return UIMenu(title: title, children: rows)
        }
        var items: [UIMenuElement] = [toggle]
        if global.modelMode == .multi {
            items.append(configure(String(localized: "Global"), globalKey, global))
        }
        if let projectKey {
            if active.modelMode == .multi {
                items.append(configure(String(localized: "Project"), projectKey, active))
            }
            items.append(UIKit.UIAction(title: String(localized: "Use Global Settings"), attributes: locked ? .disabled : [], state: local == nil ? .on : .off) { [weak self] _ in
                guard let self, self.canChangeWorkflow(id) else { return }
                UserDefaults.standard.removeObject(forKey: projectKey)
            })
        }
        let key = projectKey ?? globalKey
        let modes = [false, true].map { multi in
            UIKit.UIAction(
                title: multi ? String(localized: "Multi-Model") : String(localized: "Single Model"),
                image: ComposerModelBar.workflowIcon(multi),
                attributes: locked ? .disabled : [],
                state: active.modelMode == (multi ? .multi : .single) ? .on : .off
            ) { [weak self] _ in
                guard let self, self.canChangeWorkflow(id) else { return }
                var next = WorkflowSettings.effective(for: id, project: project)
                next.modelMode = multi ? .multi : .single
                next.save(key)
            }
        }
        items.insert(UIMenu(options: .displayInline, children: modes), at: 1)
        let status = runtime.workflowStatus(id)
        let single = ChatModelChoice(for: id).single.map { WorkflowModel(provider: $0.provider, model: $0.model, accountID: $0.storeID) }
        let configured = active.resolvedStages(single: single) ?? []
        let valid = active.available(in: choices, single: single)
        let frozen = status.map { [$0.choices.design, $0.choices.implementation, $0.choices.review] }
        let placeholder = WorkflowModel(provider: .openAI, model: "")
        let models = frozen ?? (valid ? configured : Array(repeating: placeholder, count: 3))
        func summary(_ stages: [WorkflowModel]) -> String {
            labels.indices.map { labels[$0] + ": " + describe(stages[$0]) }.joined(separator: "\n")
        }
        if let status {
            let phases = ["design": labels[0], "implementation": labels[1], "review": labels[2],
                          "approval": String(localized: "Waiting for Approval"), "decision": String(localized: "Awaiting Decision"),
                          "ended": String(localized: "Ended")]
            let phase = phases[status.phase] ?? status.phase
            let details = ([summary(models)] + [status.checkpoint].compactMap { $0 } + status.issues).joined(separator: "\n\n")
            items.insert(UIKit.UIAction(title: String(localized: "Status"), subtitle: phase) { [weak self] _ in
                guard let self, self.chat?.id == id else { return }
                let alert = UIAlertController(title: phase, message: details, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: String(localized: "Close"), style: .default))
                self.present(alert, animated: true)
            }, at: 0)
        }
        let refresh = String(localized: "Refresh Workflow Status")
        items.append(UIKit.UIAction(title: refresh, image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
            guard let self, self.chat?.id == id else { return }
            let request = WorkflowRequest(action: .status, design: models[0], implementation: models[1], review: models[2])
            self.submitMessage(ComposerDraft(text: refresh), workflow: request) {}
        })

        let issues = status?.phase == "decision" ? status?.issues ?? [] : []
        var selected = Set<Int>()
        let replace = String(localized: "Replace Workflow Models")
        func command(_ action: WorkflowAction, _ title: String, change: Bool = false) -> UIKit.UIAction {
            let stages = change || action == .start ? configured : models
            var request = WorkflowRequest(action: action, design: stages[0], implementation: stages[1], review: stages[2])
            request.revision = status?.revision
            if change { request.changeModels = true }
            var parts = [summary(stages)]
            if action != .cancel && action != .accept {
                parts.insert(String(localized: "Providers may receive chat, project context and long-term memory. Automatic batches may incur extra charges."), at: 0)
                if change { parts.insert(replace, at: 0) }
                if action != .start, let checkpoint = status?.checkpoint {
                    parts.append(String(localized: "Continue from this partially modified version?") + "\n" + checkpoint)
                }
            }
            let body = parts.joined(separator: "\n\n")
            return UIKit.UIAction(title: title, attributes: action == .cancel ? .destructive : []) { [weak self, request] _ in
                guard let self, self.chat?.id == id else { return }
                let picked = action == .repair ? selected.sorted().map { issues[$0] }.joined(separator: "\n") : ""
                let useDraft = action == .start || action == .revise || (action == .repair && picked.isEmpty)
                let draft = useDraft ? self.composer.draft : ComposerDraft(text: picked.isEmpty ? title : picked)
                guard draft.attachments.isEmpty else {
                    self.presentNotice(title: "Remove Attachment", message: title)
                    return
                }
                let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    self.presentNotice(title: "Enter text in the chat first", message: title)
                    return
                }
                let message = body + (useDraft || !picked.isEmpty ? "\n\n" + text : "")
                let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
                alert.addAction(UIAlertAction(title: change ? replace : title, style: .default) { [weak self] _ in
                    guard let self, self.chat?.id == id else { return }
                    guard self.runtime.workflowStatus(id)?.revision == request.revision else { return }
                    if useDraft {
                        guard self.composer.draft.id == draft.id, self.composer.draft.text == draft.text,
                              self.composer.draft.attachments.isEmpty else { return }
                    }
                    self.submitMessage(draft, workflow: request) {}
                    if useDraft { self.restoreDraft(for: id) }
                })
                self.present(alert, animated: true)
            }
        }
        guard let status, status.phase != "ended" else {
            if active.enabled && valid && !locked {
                items.append(UIKit.UIAction(title: String(localized: "Start Workflow")) { [weak self] _ in
                    guard let self, let chat = self.chat, chat.id == id else { return }
                    self.startWorkflow(self.composer.draft, in: chat)
                })
            }
            return items
        }
        var operations: [(WorkflowAction, String)] = []
        switch status.phase {
        case "approval":
            operations = [(.approve, String(localized: "Approve") + " " + String(localized: "Run Mode Plan")), (.revise, String(localized: "Edit") + " " + String(localized: "Run Mode Plan"))]
        case "decision":
            for index in issues.indices {
                items.append(UIKit.UIAction(title: issues[index], attributes: .keepsMenuPresented) { row in
                    if !selected.insert(index).inserted { selected.remove(index) }
                    row.state = selected.contains(index) ? .on : .off
                })
            }
            operations = [(.repair, String(localized: "Fix Selected Issues"))]
            items.append(command(.accept, String(localized: "Accept and Finish")))
        case "design", "implementation", "review":
            operations = [(.retry, String(localized: "Retry"))]
        default: break
        }
        items += operations.map { command($0.0, $0.1) }
        if valid, configured != models, !operations.isEmpty {
            items.append(UIMenu(title: replace, children: operations.map { command($0.0, $0.1, change: true) }))
        }
        items.append(command(.cancel, String(localized: "Cancel Workflow")))
        return items
    }

    func onComposerSendTapped() {
        // The row under the draft has no draft of its own: it asks the
        // composer to send what is there, which is the one path a keyboard's
        // Send takes too.
        composer.submitValues()
    }

    func onComposerStopTapped() {
        guard let chat else { return }
        Task { [weak self] in
            guard let self else { return }
            do { try await runtime.stop(chat.id) }
            catch { presentNotice(title: "Unable to Stop", message: error.readableMessage) }
        }
    }

    func onComposerModelPickerTapped() {
        presentModelSheet()
    }

    private func retryFailedTurn(at failureID: UUID) {
        guard chat?.isWorking != true,
              let failureIndex = messages.firstIndex(where: { $0.id == failureID }),
              messages[failureIndex].failure != nil,
              let lastUser = messages[..<failureIndex].last(where: {
                  $0.role == .user && (!$0.text.isEmpty || !$0.attachments.isEmpty)
              })
        else { return }
        onComposerSubmit(draft: ComposerDraft(text: lastUser.text, attachments: lastUser.attachments)) {}
    }

    func onComposerRecallLastMessage() {
        guard let lastUser = messages.last(where: {
            $0.role == .user && (!$0.text.isEmpty || !$0.attachments.isEmpty)
        }) else { return }
        var draft = composer.draft
        draft.text = lastUser.text
        draft.attachments = lastUser.attachments
        composer.restore(draft: draft)
        if let chatID = chat?.id { runtime.saveDraft(draft, for: chatID) }
        composer.beginEditing()
    }

    func onComposerBeginEditing() {
        ensureModelSelection()
        loadSkillsIfNeeded()
    }

    func onComposerRewriteRequested(draft: String) {
        rewriteTask?.cancel()
        // Nothing chosen is nothing to rewrite with: said here rather than
        // after a request the worker would refuse.
        let selection = Preferences.DefaultModels.selection(for: .promptRewrite)
            ?? chat.flatMap { ComposerModelSelection.selection(for: $0.id) }.map {
                Preferences.DefaultModelSelection(provider: $0.provider, model: $0.model)
            }
        guard let selection = selection else {
            presentNotice(
                title: "Unable to Rewrite",
                message: String(localized: "Choose a model before rewriting."),
            )
            return
        }
        composer.setRewriting(true)
        rewriteTask = Task { [weak self] in
            guard let self else { return }
            do {
                let answer = try await ApelinService.app.agentRewritePrompt(
                    text: draft,
                    provider: selection.provider,
                    model: selection.model,
                )
                try Task.checkCancellation()
                composer.applyRewrite(original: draft, rewritten: answer.text)
            } catch is CancellationError {
                composer.rewriteFailed()
            } catch {
                composer.rewriteFailed()
                // A rewrite stopped because its draft went out is not a
                // failure to report: the message it belonged to has already
                // been sent.
                guard !Task.isCancelled else { return }
                presentNotice(title: "Unable to Rewrite", message: error.readableMessage)
            }
        }
    }

    func onComposerRewriteCancelled() {
        rewriteTask?.cancel()
        rewriteTask = nil
        composer.rewriteFailed()
    }

    func onComposerExpandTapped() {
        let editor = ComposerFullScreenEditor(
            text: composer.draft.text,
            placeholderText: String(localized: "Ask anything"),
        ) { [weak self] text in
            guard let self, self.composer.draft.text != text else { return }
            // Written back through the composer so the draft it reports is the
            // one that was typed on the page.
            var draft = self.composer.draft
            draft.text = text
            self.composer.restore(draft: draft)
            self.composer.publishNewEditorStatus()
        }
        let navigation = UINavigationController(rootViewController: editor)
        navigation.modalPresentationStyle = .pageSheet
        present(navigation, animated: true)
    }

    func onComposerUpdateDraft(_ draft: ComposerDraft) {
        guard let chat else { return }
        let previous = runtime.records[chat.id]?.draft ?? ComposerDraft()
        let wasEmpty = previous.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && previous.attachments.isEmpty
        let hasContent = !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !draft.attachments.isEmpty
        runtime.saveDraft(draft, for: chat.id)
        // 输入出现第一个有效内容时就准备供应商和会话，后续每次按键不重复请求。
        if wasEmpty && hasContent {
            runtime.prewarm(chat.id)
        }
    }

    func onComposerCameraTapped() {
        importer()?.camera()
    }

    func onComposerMediaTapped() {
        importer()?.media()
    }

    func onComposerFileTapped() {
        importer()?.files()
    }

    func onComposerWebTapped() {
        importer()?.web()
    }

    func onComposerPasteAsAttachmentTapped() {
        importer()?.paste()
    }

    func onComposerPastedLongText(_ text: String) {
        importer()?.importText(text)
    }

    func onComposerPastedImage(_ image: UIImage) {
        importer()?.importImage(image)
    }

    func onComposerDropped(_ providers: [NSItemProvider]) {
        importer()?.drop(providers)
    }

    /// 系统「打开方式」送来的文件直接进入当前草稿。
    func attachFiles(_ urls: [URL]) {
        importer(external: true)?.importFiles(urls)
    }

    /// 系统分享收件箱：按 UUID 去重，草稿入档后由存储层回执清理。
    func attachInbox(_ items: [ShareInbox.Item]) {
        guard let importer = importer(external: true) else { return }
        let known = Set(runtime.records.values.flatMap { ([$0.draft] + ($0.sending ?? [])).flatMap(\.attachments).compactMap(\.storedFile) })
        let items = items.filter { !known.contains($0.id) && importingShareIDs.insert($0.id).inserted }
        Task { [weak self] in
            guard let self else { return }
            for item in items {
                defer { importingShareIDs.remove(item.id) }
                guard FileManager.default.fileExists(atPath: item.url.path) else { continue }
                do {
                    var attachment = try await Task.detached(priority: .userInitiated) {
                        try ComposerAttachmentImport.readAttachment(at: item.url, name: item.url.lastPathComponent, origin: .shareInbox(item.id))
                    }.value
                    attachment.shareBatch = item.batch
                    importer.accept(attachment)
                } catch { presentNotice(title: "Unable to Import File", message: error.readableMessage) }
            }
        }
    }

    func onComposerPreviewAttachment(_ attachment: ComposerAttachment) {
        previewAttachment(attachment, companions: composer.draft.attachments)
    }

    private func previewAttachment(_ attachment: ComposerAttachment, companions: [ComposerAttachment], paths: [UUID: String] = [:]) {
        if AttachmentWebPreviewController.supports(attachment) {
            presentPageAsFormSheet(AttachmentWebPreviewController(attachment: attachment, companions: companions, paths: paths))
            return
        }
        do {
            if AttachmentMediaPreviewController.supports(attachment) {
                try presentPageAsFormSheet(AttachmentMediaPreviewController(attachment: attachment))
            } else {
                try present(ComposerAttachmentPreview(attachment: attachment), animated: true)
            }
        } catch { presentNotice(title: "Unable to Preview Attachment", message: error.readableMessage) }
    }

    /// The skills the agent offers, fetched once and handed to the command
    /// menu. Read when the composer is first touched rather than at launch:
    /// a reader who never types never pays for it.
    private func loadSkillsIfNeeded() {
        guard !skillsLoaded, !skillsLoading else { return }
        skillsLoading = true
        Task { [weak self] in
            defer {
                self?.skillsLoading = false
                self?.skillsLoaded = true
            }
            guard let self else { return }
            do {
                let listing = try await ApelinService.app.agentSkillList()
                composer.setSkills(listing.skills)
                refreshCommandRows()
            } catch {
                // No skills is a usable composer: the actions still run.
                composer.setSkills([])
            }
        }
    }

    @objc(apelin_refreshChatCommandRows) private dynamic func refreshCommandRows() {
        for message in messages where message.role == .user && message.text.hasPrefix("/") {
            messageList.reconfigureRow(with: message.id)
            messageList.invalidateLayout(forRowWith: message.id)
        }
    }

    private func importer(external: Bool = false) -> ComposerAttachmentImport? {
        guard let chat, external || presentedViewController == nil else { return nil }
        let draftID = composer.draft.id
        let importer = ComposerAttachmentImport(presenter: self) { [weak self] item in
            guard let self else { return }
            if self.chat?.id == chat.id, composer.draft.id == draftID {
                composer.insertAttachment(item)
            } else if var draft = runtime.records[chat.id]?.draft, draft.id == draftID {
                draft.attachments.append(item)
                runtime.saveDraft(draft, for: chat.id)
            }
        }
        if !external { attachmentImport = importer }
        return importer
    }
}

extension ChatController: UIScrollViewDelegate {
    func scrollViewWillBeginDragging(_: UIScrollView) {
        resetTaskEffects()
        // 仅真实拖动开始时发一次无载荷的装饰提示；流式跟随不触发，不启动桌宠。
        if ChatMotion.allows(.pet) {
            let started = CACurrentMediaTime()
            DispatchQueue.global(qos: .utility).async {
                guard LPLoadEnabled(), LPLoadShowInApp(), CACurrentMediaTime() - started < 0.2 else { return }
                notify_post("com.xyzl.apelin/pet-reader-scroll")
            }
        }
        if latestScrollDiagnosticStarted != nil {
            finishLatestScrollDiagnostic(outcome: "读者接管滚动")
        }
        cancelRulerJump()
        stopLatestMessageMotion()
        needsInitialScroll = false
        holdsHistoryTop = false
        holdsHistoryBottom = false
        holdsLatestMessage = false
        readingPlace = nil
        // The reader owns the list until they return to the latest message.
        followedTurn = nil
        setComposerFaded(true)
        messageRuler.listMoved(true)
    }

    func scrollViewWillBeginDecelerating(_: UIScrollView) {
        setComposerFaded(true)
    }

    func scrollViewDidEndDragging(_: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            setComposerFaded(false)
            messageRuler.listMoved(false)
            finishPreviewIfReady()
            resumeFollowingAtLatest()
            flight.targetDidLayout()
        }
    }

    func scrollViewDidEndDecelerating(_: UIScrollView) {
        setComposerFaded(false)
        messageRuler.listMoved(false)
        finishPreviewIfReady()
        resumeFollowingAtLatest()
        flight.targetDidLayout()
    }

    /// A drag resumes only if it reached the end. The button explicitly asks
    /// to follow, so it can take ownership before the list measures its end.
    @discardableResult
    @objc dynamic private func resumeFollowingAtLatest(requestedByButton: Bool = false) -> Bool {
        guard historyWindow == nil, chat?.isWorking == true, let turnMessage, !isReadingPanel,
              visiblePausedThought == nil,
              requestedByButton || distanceFromLatestMessage <= 2 else { return false }
        followedTurn = turnMessage
        holdsLatestMessage = true
        readingPlace = nil
        if requestedByButton { messageList.cancelCurrentScrolling() }
        holdLatestMessage()
        return true
    }

    func scrollViewDidEndScrollingAnimation(_: UIScrollView) {
        setComposerFaded(false)
        flight.targetDidLayout()
        if latestScrollDiagnosticArmed {
            finishLatestScrollDiagnostic(outcome: "滚动动画结束")
        }
    }

    /// What is typed fades while the list moves under it, as aimini's input bar
    /// does: a reader scrolling the transcript reads the transcript, and the
    /// card comes back the moment the list stops. Never hidden, only quiet, so
    /// a tap on it still lands.
    private func setComposerFaded(_ faded: Bool) {
        let alpha: CGFloat = faded ? 0.75 : 1
        guard abs(composer.alpha - alpha) > 0.001 else { return }
        guard !UIAccessibility.isReduceMotionEnabled else {
            composer.alpha = alpha
            return
        }
        UIView.animate(
            withDuration: 0.2,
            delay: 0,
            options: [.allowUserInteraction, .beginFromCurrentState],
        ) {
            self.composer.alpha = alpha
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isResizingProcess else { return }
        if !scrollView.isTracking, !scrollView.isDecelerating {
            holdLatestMessage()
        }
        updateLatestMessageButton()
        if latestScrollDiagnosticArmed,
           distanceFromLatestMessage <= 0.5,
           (UIAccessibility.isReduceMotionEnabled || chat?.isWorking == true)
        {
            finishLatestScrollDiagnostic(outcome: "到达底部")
        }
        if messageRuler.alpha > 0 {
            messageRuler.setCurrent(rulerIndexAtTop())
        }
        // 历史窗口中的拖动只改变窗口，不把列表拉回实时尾部。
        if historyWindow != nil { holdsLatestMessage = false }
        loadEarlierHistoryIfNeeded()
    }

    /// 在完整历史的交付轮次索引上前后移动，窗口最多保留相邻两页。
    private func loadHistoryWindow(_ window: Range<Int>, jumping: Bool = false) {
        guard let chat, !window.isEmpty, !isPagingHistory else { return }
        let index = runtime.historyIndex(chat.id)
        guard window.upperBound <= index.turnCount else { return }
        let tail = index.latest()
        let place = jumping ? nil : currentReadingPlace()
        let rows: [ChatMessage]
        if window.upperBound == tail.upperBound {
            rows = readingRows(window, in: chat.id, live: runtime.displayTranscript(chat.id).messages)
        } else {
            rows = runtime.historyRows(chat.id, window: window)
        }
        guard !rows.isEmpty else { return }
        if window == tail { runtime.releaseHistoryPage() }
        historyWindow = window == tail ? nil : window
        displayedTail = tail
        if jumping {
            holdsHistoryTop = false
            holdsHistoryBottom = false
        }
        installReadingRows(rows, at: place)
    }

    /// 只响应读者的滚动，避免首屏、跳转和换页后的布局回调连翻数页。
    private func loadEarlierHistoryIfNeeded() {
        guard let chat, historyPreviewRows.isEmpty, !isSwitchingChat,
              messageList.isDragging || messageList.isDecelerating,
              !messageRuler.isScrubbing, !isPagingHistory else { return }
        let index = runtime.historyIndex(chat.id)
        guard index.turnCount > ChatHistory.turns else { return }
        let current = historyWindow ?? index.latest()
        let fromTop = messageList.contentOffset.y - messageList.minimumContentOffset.y
        let fromBottom = messageList.maximumContentOffset.y - messageList.contentOffset.y
        if fromTop > 240 { holdsHistoryTop = false }
        if fromBottom > 240 { holdsHistoryBottom = false }
        if fromTop <= 120, !holdsHistoryTop, let next = index.moved(current, earlier: true) {
            holdsHistoryTop = true
            holdsHistoryBottom = false
            loadHistoryWindow(next)
        } else if fromBottom <= 120, !holdsHistoryBottom, historyWindow != nil {
            if let next = index.moved(current, earlier: false) {
                holdsHistoryBottom = true
                holdsHistoryTop = false
                loadHistoryWindow(next)
            } else if fromBottom <= 2 {
                leaveHistoryWindow()
            }
        }
    }

    @objc dynamic private func scheduleLatestMessageHold() {
        guard holdsLatestMessage, !latestMessageHoldScheduled, !isHoldingLatestMessage,
              !isResizingProcess, !isReadingPanel, !messageList.hasActiveReaderScroll,
              messageList.window != nil, distanceFromLatestMessage > 0.5 else { return }
        latestMessageHoldScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            latestMessageHoldScheduled = false
            holdLatestMessage()
        }
    }

    @objc dynamic private var canHoldLatestMessage: Bool {
        historyWindow == nil && holdsLatestMessage && !isHoldingLatestMessage && !isResizingProcess
            && !messageList.hasActiveReaderScroll && !isReadingPanel && visiblePausedThought == nil
    }

    @objc dynamic private func holdLatestMessage() {
        guard canHoldLatestMessage, distanceFromLatestMessage > 0.5 else { return }
        let ridesLayoutAnimation = UIView.inheritedAnimationDuration > 0
        if !ridesLayoutAnimation, !UIAccessibility.isReduceMotionEnabled,
           !needsInitialScroll, !isSwitchingChat, messageList.window != nil,
           latestMessageDisplayLink != nil || (followedTurn != nil && chat?.isWorking == true)
        {
            guard latestMessageDisplayLink == nil else { return }
            let target = LatestMessageFrameTarget()
            target.controller = self
            let link = CADisplayLink(target: target, selector: #selector(LatestMessageFrameTarget.advanceLatestMessage(_:)))
            latestMessageDisplayLink = link
            link.add(to: .main, forMode: .common)
            return
        }
        stopLatestMessageMotion()
        isHoldingLatestMessage = true
        defer { isHoldingLatestMessage = false }
        if ridesLayoutAnimation {
            // Ride the sidebar's animation rather than starting a second one.
            messageList.contentOffset = messageList.maximumContentOffset
        } else {
            messageList.scrollToBottom(animated: false)
        }
    }

    @objc dynamic private func stopLatestMessageMotion() {
        latestMessageDisplayLink?.invalidate()
        latestMessageDisplayLink = nil
        flight.targetDidLayout()
    }

    @objc dynamic private func advanceLatestMessage(_ link: CADisplayLink) {
        guard latestMessageDisplayLink === link else {
            link.invalidate()
            return
        }
        guard canHoldLatestMessage, messageList.window != nil, distanceFromLatestMessage > 0.5 else {
            stopLatestMessageMotion()
            return
        }
        // Each frame sees the newest end. Cap the lag on a large batch so
        // the newest text doesn't spend the animation behind the composer.
        let offset = messageList.contentOffset
        let remaining = messageList.maximumContentOffset.y - offset.y
        let frame = min(max(link.targetTimestamp - link.timestamp, 1.0 / 120), 1.0 / 30)
        let eased = remaining * CGFloat(1 - exp(-frame / 0.040))
        let step = UIAccessibility.isReduceMotionEnabled || remaining <= 1 ? remaining
            : max(0.5, eased, remaining - 24)
        isHoldingLatestMessage = true
        messageList.setContentOffset(CGPoint(x: offset.x, y: offset.y + step), animated: false)
        isHoldingLatestMessage = false
        if distanceFromLatestMessage <= 0.5 || abs(messageList.contentOffset.y - offset.y) < 0.01 {
            stopLatestMessageMotion()
            if latestScrollDiagnosticArmed, distanceFromLatestMessage <= 0.5 {
                finishLatestScrollDiagnostic(outcome: "到达底部")
            }
        }
    }

    @objc dynamic private var isReadingPanel: Bool {
        guard let panel = BlockScrollView.activeReader, panel.isReading else { return false }
        return panel.isDescendant(of: messageList)
    }

    private var distanceFromLatestMessage: CGFloat {
        max(0, messageList.maximumContentOffset.y - messageList.contentOffset.y)
    }

    @objc dynamic private var visiblePausedThought: ChatThoughtRow? {
        guard let thought = pausedThought, thought.needsThoughtScrollToLatest,
              thought.window != nil else { return nil }
        var view: UIView? = thought
        while let ancestor = view, ancestor !== messageList {
            guard !ancestor.isHidden else { return nil }
            view = ancestor.superview
        }
        guard view === messageList else { return nil }
        let viewport = messageList.bounds.inset(by: messageList.adjustedContentInset)
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        return thought.convert(thought.bounds, to: messageList).intersects(viewport) ? thought : nil
    }

    @objc dynamic private func thoughtScrollFollowingChanged(_ thought: ChatThoughtRow) {
        if thought.needsThoughtScrollToLatest {
            guard thought.isDescendant(of: messageList) else { return }
            if pausedThought !== thought, thought.window != nil {
                followedTurn = nil
                holdsLatestMessage = false
            }
            pausedThought = thought
        } else if pausedThought === thought {
            pausedThought = nil
        }
        updateLatestMessageButton()
    }

    @objc dynamic private func revealLatestFromButton() {
        if let thought = visiblePausedThought {
            leaveHistoryWindow()
            thought.resumeThoughtScrollFollowing()
            if pausedThought === thought { pausedThought = nil }
            updateLatestMessageButton()
            return
        }

        beginLatestScrollDiagnostic()
        leaveHistoryWindow()
        if resumeFollowingAtLatest(requestedByButton: true) {
            latestScrollDiagnosticArmed = true
            updateLatestMessageButton()
            if distanceFromLatestMessage <= 0.5 {
                finishLatestScrollDiagnostic(outcome: "已在底部")
            }
        } else {
            let startsAtBottom = distanceFromLatestMessage <= 0.5
            let reducesMotion = UIAccessibility.isReduceMotionEnabled
            latestScrollDiagnosticArmed = true
            revealLatestMessage()
            if distanceFromLatestMessage <= 0.5, (startsAtBottom || reducesMotion) {
                finishLatestScrollDiagnostic(outcome: "已在底部")
            }
        }
    }

    private func beginLatestScrollDiagnostic() {
        if latestScrollDiagnosticStarted != nil {
            finishLatestScrollDiagnostic(outcome: "被再次点按打断")
        }
        latestScrollDiagnosticStarted = CACurrentMediaTime()
        latestScrollDiagnosticLayoutPasses = 0
        latestScrollDiagnosticArmed = false
        ChatTraceSteps.beginLatestScrollDiagnostic()
        let timeout = DispatchWorkItem { [weak self] in
            self?.finishLatestScrollDiagnostic(outcome: "超过30秒仍未结束")
        }
        latestScrollDiagnosticTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(30), execute: timeout)
    }

    private func recordLatestScrollDiagnosticLayout() {
        guard latestScrollDiagnosticStarted != nil else { return }
        latestScrollDiagnosticLayoutPasses += 1
    }

    private func finishLatestScrollDiagnostic(outcome: String) {
        guard let started = latestScrollDiagnosticStarted else { return }
        latestScrollDiagnosticStarted = nil
        latestScrollDiagnosticArmed = false
        latestScrollDiagnosticTimeout?.cancel()
        latestScrollDiagnosticTimeout = nil
        ChatTraceSteps.finishLatestScrollDiagnostic(
            totalMilliseconds: (CACurrentMediaTime() - started) * 1000,
            layoutPasses: latestScrollDiagnosticLayoutPasses,
            remainingPoints: distanceFromLatestMessage,
            outcome: outcome,
        )
    }

    private func updateLatestMessageButton() {
        let hasPausedThought = visiblePausedThought != nil
        if latestButtonTargetsThought != hasPausedThought {
            latestButtonTargetsThought = hasPausedThought
            latestMessageButton.accessibilityLabel = hasPausedThought
                ? String(localized: "Back to Latest") : String(localized: "Scroll to latest message")
        }
        let showsLatest = historyWindow != nil || hasPausedThought || (!holdsLatestMessage && distanceFromLatestMessage > 2)
        let alpha: CGFloat = showsLatest ? 1 : 0
        guard latestMessageButton.alpha != alpha else { return }
        if alpha > 0 {
            latestMessageButton.isHidden = false
        }
        UIView.animate(
            withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.18,
            delay: 0,
            options: [.beginFromCurrentState, .allowUserInteraction],
        ) {
            self.latestMessageButton.alpha = alpha
        } completion: { _ in
            self.latestMessageButton.isHidden = self.latestMessageButton.alpha == 0
        }
    }
}

extension ChatController: UIGestureRecognizerDelegate {
    /// A tap that lands on the composer is the composer's: its field, its
    /// buttons and the panels it opens over them keep the keyboard they
    /// asked for.
    func gestureRecognizer(_: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let touched = touch.view else { return true }
        return !(touched === composer || touched.isDescendant(of: composer))
    }
}

/// A message's own actions: Copy, Checkpoint & Rewind, and More's edit,
/// copy, fork and delete. Each change goes to the conversation's session,
/// whose event then shows it; one it refuses is said as it said it.
extension ChatController {
    /// The message as the page shows it now, the row's copy being older.
    private func shownMessage(_ id: UUID) -> ChatMessage? {
        guard var message = messages.first(where: { $0.id == id }) else { return nil }
        if let original = message.originalReply { message.text = original }
        return message
    }

    fileprivate func copyText(of message: ChatMessage) {
        UIPasteboard.general.string = shownMessage(message.id)?.text ?? message.text
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
    }

    /// What a sheet shows of the message it acts on.
    private func preview(of message: ChatMessage) -> String {
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? String(localized: "Attachment") : String(text.prefix(300))
    }

    // MARK: Checkpoint & Rewind

    fileprivate func presentRewind(for id: UUID) {
        guard historyPreviewRows.isEmpty, let chat, runtime.historyIsReady(chat.id),
              let message = shownMessage(id), let messageID = message.turnMessageID else { return }
        let saved = message.hasCheckpoint && chat.projectName != nil
        let canRefill = message.historyFiles.isEmpty
        let missing = "附件尚未读完或文件已缺失，暂时无法完整恢复这条消息。"
        let noCode = String(localized: "No code was saved before this message.")
        let sheet = MessageActionSheet(title: String(localized: "Checkpoint & Rewind"), preview: preview(of: message), actions: [
            MessageActionSheet.Action(
                title: String(localized: "Restore Code and Conversation"),
                subtitle: !canRefill ? missing : (saved ? String(localized: "Puts the code and the chat back to before this message.") : noCode),
                symbol: "arrow.counterclockwise",
                enabled: saved && canRefill,
            ) { [weak self] in self?.confirmRestore(message, messageID: messageID, conversation: true) },
            MessageActionSheet.Action(
                title: String(localized: "Restore Conversation Only"),
                subtitle: canRefill ? String(localized: "Keeps the code as it is and takes the chat back to before this message.") : missing,
                symbol: "text.bubble",
                enabled: canRefill,
            ) { [weak self] in self?.restoreConversation(message, messageID: messageID) },
            MessageActionSheet.Action(
                title: String(localized: "Restore Code Only"),
                subtitle: saved ? String(localized: "Puts the code back to before this message and keeps the chat.") : noCode,
                symbol: "chevron.left.forwardslash.chevron.right",
                enabled: saved,
            ) { [weak self] in self?.confirmRestore(message, messageID: messageID, conversation: false) },
        ])
        MessageActionSheet.present(sheet, from: self)
    }

    /// Putting code back changes files on disk: asked first.
    private func confirmRestore(_ message: ChatMessage, messageID: UUID, conversation: Bool) {
        presentConfirmation(
            title: "Restore Code?",
            message: "The project's files go back to how they were before this message. What they hold now is saved on a backup branch first.",
            confirmTitle: "Restore",
            destructive: true,
        ) { [weak self] in
            self?.restore(message, messageID: messageID, conversation: conversation)
        }
    }

    private func restore(_ message: ChatMessage, messageID: UUID, conversation: Bool) {
        guard let chat else { return }
        let chatID = chat.id
        Task {
            do {
                if conversation {
                    try await runtime.rewind(messageID, in: chatID, truncate: true)
                }
                let restored = try await runtime.restoreCode(before: messageID, in: chatID)
                if conversation {
                    refillComposer(with: message, in: chatID)
                }
                if let branch = restored.backupBranch {
                    SPIndicator.present(
                        title: String(localized: "Code Restored"),
                        message: String(localized: "Saved what was there on the branch \(branch) first."),
                        preset: .done,
                        haptic: .success,
                    )
                } else {
                    SPIndicator.present(
                        title: String(localized: "Nothing to Restore"),
                        message: String(localized: "The code is already as it was before this message."),
                        preset: .done,
                        haptic: .success,
                    )
                }
            } catch {
                presentNotice(title: "Unable to Restore", message: error.readableMessage)
            }
        }
    }

    private func restoreConversation(_ message: ChatMessage, messageID: UUID) {
        guard let chat else { return }
        let chatID = chat.id
        Task {
            do {
                try await runtime.rewind(messageID, in: chatID, truncate: true)
                refillComposer(with: message, in: chatID)
            } catch {
                presentNotice(title: "Unable to Restore", message: error.readableMessage)
            }
        }
    }

    /// The message taken back goes into the composer again, to send as it
    /// was or changed: under a new id, since the session has seen its own.
    private func refillComposer(with message: ChatMessage, in chatID: UUID) {
        let draft = ComposerDraft(text: message.text, attachments: message.attachments)
        runtime.saveDraft(draft, for: chatID)
        guard chat?.id == chatID else { return }
        composer.restore(draft: draft)
        composer.beginEditing()
    }

    // MARK: More

    /// The to-do panel's ✕: asked first, since the agent's list stays and a
    /// new one brings the panel back.
    private func confirmHideTodoList() {
        guard let chat, let sessionID = runtime.records[chat.id]?.sessionID,
              todoSessionID == sessionID else { return }
        let list = todoList
        guard !list.items.isEmpty else { return }
        presentConfirmation(
            title: "Hide To-Do List?",
            message: "The list leaves this chat until the agent writes a new one. The agent keeps its own copy.",
            confirmTitle: "Hide",
        ) { [weak self] in
            TodoListHiding.hide(list, for: sessionID)
            self?.refreshRuntime()
        }
    }

    fileprivate func presentMessageMenu(for id: UUID) {
        guard historyPreviewRows.isEmpty, let chat, runtime.historyIsReady(chat.id),
              let message = shownMessage(id), let messageID = message.turnMessageID else { return }
        let reply = message.role != .user
        let busy = chat.isWorking
        var actions: [MessageActionSheet.Action] = []
        if !busy {
            actions.append(MessageActionSheet.Action(
                title: String(localized: "Edit Message"),
                symbol: "pencil",
            ) { [weak self] in self?.editMessage(message, messageID: messageID, reply: reply) })
        }
        if !message.text.isEmpty {
            actions.append(MessageActionSheet.Action(
                title: String(localized: "Copy Text"),
                symbol: "doc.on.doc",
            ) { [weak self] in self?.copyText(of: message) })
        }
        if runtime.canFork(chat.id) {
            actions.append(MessageActionSheet.Action(
                title: String(localized: "Fork from Here"),
                symbol: "arrow.triangle.branch",
            ) { [weak self] in self?.fork(through: messageID) })
        }
        if !busy {
            actions.append(MessageActionSheet.Action(
                title: String(localized: "Delete Message"),
                symbol: "trash",
                destructive: true,
            ) { [weak self] in self?.confirmDelete(message, messageID: messageID, reply: reply) })
        }
        actions.append(contentsOf: LurosPluginUISlotManager.shared.messageSheetActions(for: message, from: self))
        guard !actions.isEmpty else { return }
        let sheet = MessageActionSheet(title: String(localized: "More"), preview: preview(of: message), actions: actions)
        MessageActionSheet.present(sheet, from: self)
    }

    private func editMessage(_ message: ChatMessage, messageID: UUID, reply: Bool) {
        let sheet = EditMessageSheet(title: String(localized: "Edit Message"), text: message.text) { [weak self] text in
            self?.saveEdit(text, of: message, messageID: messageID, reply: reply)
        }
        EditMessageSheet.present(sheet, from: self)
    }

    private func saveEdit(_ text: String, of message: ChatMessage, messageID: UUID, reply: Bool) {
        guard let chat else { return }
        let chatID = chat.id
        Task {
            do {
                try await runtime.edit(messageID, in: chatID, reply: reply, text: text, expected: reply ? message.text : nil)
            } catch {
                presentNotice(title: "Unable to Edit", message: error.readableMessage)
            }
        }
    }

    private func fork(through messageID: UUID) {
        guard let chat else { return }
        let chatID = chat.id
        Task {
            do {
                if let forked = try await runtime.fork(chatID, through: messageID) {
                    onOpenChat?(forked)
                }
            } catch {
                presentNotice(title: "Unable to Fork", message: error.readableMessage)
            }
        }
    }

    private func confirmDelete(_ message: ChatMessage, messageID: UUID, reply: Bool) {
        if reply {
            presentConfirmation(
                title: "Delete Reply?",
                message: "This reply leaves the chat. The rest of the chat stays.",
                confirmTitle: "Delete",
                destructive: true,
            ) { [weak self] in
                self?.deleteFromChat(message, messageID: messageID, reply: true)
            }
        } else {
            presentConfirmation(
                title: "Delete Message?",
                message: "This message and everything after it leave the chat. The code stays as it is.",
                confirmTitle: "Delete",
                destructive: true,
            ) { [weak self] in
                self?.deleteFromChat(message, messageID: messageID, reply: false)
            }
        }
    }

    /// A reply goes alone; a message of the reader's takes what follows it.
    private func deleteFromChat(_ message: ChatMessage, messageID: UUID, reply: Bool) {
        guard let chat else { return }
        let chatID = chat.id
        Task {
            do {
                if reply {
                    try await runtime.deleteReply(of: messageID, in: chatID, expected: message.text)
                } else {
                    try await runtime.rewind(messageID, in: chatID, truncate: true)
                }
            } catch {
                presentNotice(title: "Unable to Delete", message: error.readableMessage)
            }
        }
    }
}

/// The ruler of the reader's messages (`ChatMessageRuler`) and the VoiceOver
/// rotor that reaches the same messages.
extension ChatController {
    private func updateMessageRuler(_ rows: [ChatMessage]) {
        // 完整索引的数组直接共享。流式更新只在可见窗口内查找标尺位置。
        let history = chat.map { runtime.historyIndex($0.id) }
        let entries: [ChatMessageRuler.Entry]
        if historyPreviewRows.isEmpty, let history, !history.entries.isEmpty {
            entries = history.entries
            loadedRulerIndices = rows.compactMap { history.positions[$0.id] }
        } else {
            entries = rows.filter { $0.role == .user && !$0.isQueued }.map {
                ChatMessageRuler.Entry(id: $0.id, text: $0.text, sentAt: $0.sentAt)
            }
            loadedRulerIndices = Array(entries.indices)
        }
        messageRuler.show(entries, live: projectedTask?.phase.terminal == false ? projectedTask?.turn : nil)
        // The ruler is the list's indicator once it has two messages to move
        // between; with fewer, the system's stays.
        let systemIndicator = entries.count < 2
        if messageList.showsVerticalScrollIndicator != systemIndicator {
            messageList.showsVerticalScrollIndicator = systemIndicator
        }
        if messageRuler.alpha > 0 {
            messageRuler.setCurrent(rulerIndexAtTop())
        }
    }

    /// At the list's trailing edge, from under the bar's blur to above the
    /// composer.
    private func layoutMessageRuler() {
        if rulerVeil.frame != view.bounds {
            rulerVeil.frame = view.bounds
        }
        let list = messageList.frame
        let top = max(topBlur.frame.maxY, view.safeAreaInsets.top) + 8
        let bottom = composer.frame.minY - 12
        let width = ChatMessageRuler.width
        let x = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? list.minX : list.maxX - width
        let frame = CGRect(x: x, y: top, width: width, height: max(0, bottom - top))
        // The ruler scales about its centre. A transformed frame is not its
        // layout geometry, especially while hidden at almost zero height.
        if messageRuler.bounds.size != frame.size {
            messageRuler.bounds.size = frame.size
        }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if messageRuler.center != center {
            messageRuler.center = center
        }
    }

    /// The last of the reader's messages whose top is at or above the top of
    /// the page: the one being read under.
    private func rulerIndexAtTop() -> Int {
        let entries = messageRuler.entries
        guard !loadedRulerIndices.isEmpty else { return 0 }
        let line = messageList.contentOffset.y + max(messageList.adjustedContentInset.top, topBlur.frame.maxY) + 1
        // The rows are in order, so their tops are too; only the ones the list
        // holds can be asked where they are.
        var low = 0
        var high = loadedRulerIndices.count - 1
        var found = loadedRulerIndices[0]
        while low <= high {
            let middle = (low + high) / 2
            let entry = loadedRulerIndices[middle]
            if messageList.rectForRow(with: entries[entry].id).minY <= line {
                found = entry
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return found
    }

    /// A drag on the ruler takes the list from the reader as a drag on it
    /// would: whatever it was following, it stops following, and a fling
    /// still moving stops where it is.
    private func beginRulerScrub() {
        resetTaskEffects()
        cancelRulerJump()
        stopLatestMessageMotion()
        needsInitialScroll = false
        holdsLatestMessage = false
        readingPlace = nil
        followedTurn = nil
        messageList.setContentOffset(messageList.contentOffset, animated: false)
        setComposerFaded(true)
        setRulerVeil(true)
    }

    /// The page softens while the rail is held, and comes back on lift with the
    /// card: only the rail and its card are above the veil.
    private func setRulerVeil(_ shown: Bool) {
        let alpha: CGFloat = shown ? 1 : 0
        guard !UIAccessibility.isReduceMotionEnabled else {
            // Nothing to animate: drop whatever is running and put it there.
            rulerVeil.layer.removeAllAnimations()
            rulerVeil.alpha = alpha
            rulerVeil.isHidden = !shown
            return
        }
        UIView.animate(
            withDuration: shown ? 0.14 : 0.22,
            delay: 0,
            options: [.beginFromCurrentState, .allowUserInteraction],
            animations: {
                self.rulerVeil.isHidden = false
                self.rulerVeil.alpha = alpha
            },
        ) { _ in
            self.rulerVeil.isHidden = self.rulerVeil.alpha == 0
        }
    }

    private func cancelRulerJump() {
        if searchBarTopShown { cancelSearchJump() }
        rulerJumpTask?.cancel()
        rulerJumpTask = nil
    }

    /// 入口只携带定位信息；历史页按原请求加载，再确认文件行仍属于同一交付区。
    private func showDeliveredFiles(_ location: ChatMessage.DeliveryLocation) {
        cancelRulerJump()
        guard let chatID = chat?.id, let runtime, runtime.historyIsReady(chatID), historyPreviewRows.isEmpty else { return }
        if shownRows.contains(where: { $0.id == location.filesID && $0.isGeneratedFiles && $0.deliveryLocation == location }) {
            showRulerEntry(location.filesID)
            return
        }
        rulerJumpTask = Task { [weak self] in
            let ready = await runtime.prepareRulerJump(in: chatID, to: location.promptID)
            guard !Task.isCancelled, let self, chat?.id == chatID else { return }
            rulerJumpTask = nil
            if ready, let window = runtime.historyIndex(chatID).window(around: location.promptID) {
                loadHistoryWindow(window, jumping: true)
                if shownRows.contains(where: { $0.id == location.filesID && $0.isGeneratedFiles && $0.deliveryLocation == location }) {
                    showRulerEntry(location.filesID)
                    return
                }
            }
            presentNotice(title: "Unable to Locate Delivered Files", message: "The corresponding record may have been rewound or deleted. Please check the delivery area for this task.")
        }
    }

    /// 当前页和预览直接定位。远跳等待后台折叠，以消息 ID 为准，后来的手势优先。
    private func settleRuler(at index: Int) {
        cancelRulerJump()
        guard messageRuler.entries.indices.contains(index), let chatID = chat?.id, let runtime else { return }
        let target = messageRuler.entries[index].id
        if !historyPreviewRows.isEmpty || loadedRulerIndices.contains(index) {
            showRulerEntry(target)
            return
        }
        rulerJumpTask = Task { [weak self] in
            let ready = await runtime.prepareRulerJump(in: chatID, to: target)
            guard !Task.isCancelled, let self, chat?.id == chatID else { return }
            rulerJumpTask = nil
            if ready {
                showRulerEntry(target)
            } else {
                messageRuler.setCurrent(rulerIndexAtTop())
            }
        }
    }

    /// VoiceOver 需要同步返回焦点元素，直接走同一定位入口。
    private func showRulerEntry(_ id: UUID) {
        guard let chat else { return }
        stopLatestMessageMotion()
        holdsLatestMessage = false
        needsInitialScroll = false
        followedTurn = nil
        if historyPreviewRows.isEmpty, !shownRows.contains(where: { $0.id == id }) {
            let history = runtime.historyIndex(chat.id)
            guard let window = history.window(around: id) else { return }
            loadHistoryWindow(window, jumping: true)
        }
        guard shownRows.contains(where: { $0.id == id }) else { return }
        let topLine = max(messageList.adjustedContentInset.top, topBlur.frame.maxY) + 8
        func target() -> CGPoint {
            let row = messageList.rectForRow(with: id)
            let y = min(max(row.minY - topLine, messageList.minimumContentOffset.y), messageList.maximumContentOffset.y)
            return CGPoint(x: messageList.contentOffset.x, y: y)
        }
        messageList.setContentOffset(target(), animated: false)
        messageList.layoutIfNeeded()
        // Measured on arrival, the row may have moved: once more puts it in place.
        messageList.setContentOffset(target(), animated: false)
        updateLatestMessageButton()
    }

    /// "Your Messages": VoiceOver steps from one of the reader's messages to
    /// the next, the way the ruler does for a finger.
    private func yourMessagesRotor() -> UIAccessibilityCustomRotor {
        UIAccessibilityCustomRotor(name: String(localized: "Your Messages")) { [weak self] predicate in
            guard let self else { return nil }
            let entries = messageRuler.entries
            guard !entries.isEmpty else { return nil }
            let forward = predicate.searchDirection == .next
            let start: Int
            if let element = predicate.currentItem.targetElement as? UIView,
               let at = loadedRulerIndices.first(where: { (self.messageList.rowView(for: entries[$0].id) as? ChatMessageRow)?.spokenElement === element })
            {
                start = forward ? at + 1 : at - 1
            } else {
                let top = rulerIndexAtTop()
                start = forward ? top : top - 1
            }
            guard entries.indices.contains(start) else { return nil }
            cancelRulerJump()
            showRulerEntry(entries[start].id)
            messageList.layoutIfNeeded()
            guard let row = messageList.rowView(for: entries[start].id) as? ChatMessageRow else { return nil }
            return UIAccessibilityCustomRotorItemResult(targetElement: row.spokenElement, targetRange: nil)
        }
    }
}
