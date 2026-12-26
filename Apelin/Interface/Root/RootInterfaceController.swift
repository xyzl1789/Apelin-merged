import Litext
import SPIndicator
import Then
import UIKit

/// The root, laid out as ChatGPT and FlowDown lay out theirs. Wide (a
/// regular width with room for the sidebar beside an iPhone-wide page: an
/// iPad full screen, an iPhone Duo's inner display held sideways), the
/// sidebar sits beside the detail column, and the button first on the detail
/// bar hides it or brings it back. Narrow (a compact width, or a regular one
/// without that room: an iPhone, an iPhone Duo's outer display or its inner
/// one held upright), the detail column is the screen and the sidebar a
/// drawer under it: the same button, or a pan toward the trailing side on a
/// page at the root of the column, slides the page aside to show it; a tap
/// or a pan back on what is left of the page, or picking a conversation,
/// slides it back. A drawer always has a conversation behind it, never the
/// icon. While the sidebar is out of sight, a new conversation is the last
/// item on the detail bar. Right to left, all of it is mirrored: the sidebar
/// is on the right and the drawer comes out from there.
final class RootInterfaceController: UIViewController {
    /// The detail column's stack.
    let navigator = DetailNavigator()
    private let sidebar = SidebarController()
    private let chatRuntime = ChatRuntime()

    /// The app's one runtime, for a page that deletes a project or a
    /// conversation outside the sidebar: Settings ▸ Storage.
    var conversations: ChatRuntime {
        chatRuntime
    }
    @objc private dynamic var restoredChat = false
    /// 恢复中断、目标消失或目录不完整时，等读者选择，不由布局或附件代选。
    private var awaitingChatSelection = false
    private var pendingFiles: [URL] = []
    private var pendingInbox: [ShareInbox.Item] = []
    private var receivingShare = false
    private var notifiedShareBatches: Set<UUID> = []
    private var nextShareSync = false
    private var shareSnapshotTask: Task<Void, Never>?
    /// 运行时先接收全部事件，界面在固定窗口内只绘制最新状态。
    private lazy var eventRefresh = CoalescedChatRefresh<UUID> { [weak self] changes in
        guard let self else { return }
        var timing = ChatRefreshTiming("合并运行事件刷新")
        defer { timing.finish(count: changes.count) }
        chatRuntime.activityIcons.update(chatRuntime, ids: Set(changes.keys))
        sidebar.refreshEvents(changes)
        chatController.refreshConversationCenter(
            changed: Set(changes.keys), summariesChanged: changes.values.contains { $0.summaryChanged }
        )
        timing.mark("侧栏")
        // 在实际绘制时重新检查当前会话，快速切换不重绘已经离开的页面。
        if let id = chatController.chat?.id, changes[id] != nil {
            chatController.refreshRuntime()
        }
        timing.mark("当前会话")
    }
    private var pendingPluginAgentTriggers: [PluginAgentTriggerRequest] = []
    private var isProcessingPluginAgentTriggers = false

    /// 系统分享收件箱在冷启动、回到前台时读取。
    @objc dynamic func checkShareInbox() {
        pendingInbox = ShareInbox.items()
        nextShareSync = true
        if chatRuntime.isLoaded { chatRuntime.publishShareDestinations() }
        restoreChatIfReady()
    }

    @objc dynamic private func deliverShares() {
        guard restoredChat, nextShareSync, !receivingShare else { return }
        nextShareSync = false
        receivingShare = true
        Task { [weak self] in
            let batches = await Task.detached {
                ShareInbox.reapAbandonedStaging()
                return ShareInbox.storedBatches().filter { $0.batch != nil }
            }.value
            guard let self else { return }
            defer { receivingShare = false; deliverShares() }
            var needsAttention = Set<UUID>()
            var added = false
            var destinationToOpen: UUID?
            for pending in batches {
                switch await chatRuntime.deliverShare(pending.id) {
                case let .delivered(id):
                    notifiedShareBatches.remove(pending.id)
                    added = true
                    // 批次按时间排列；一次有多个打开请求时，以最后一个成功的为准。
                    if pending.batch?.opensConversation ?? false { destinationToOpen = id }
                case .needsDestination, .draftFull, .unavailable: needsAttention.insert(pending.id)
                }
            }
            if let destinationToOpen, let summary = chatRuntime.summary(destinationToOpen) {
                open(summary, picked: true)
            }
            if added, UIApplication.shared.applicationState == .active {
                SPIndicator.present(title: String(localized: "分享已加入所选草稿"), preset: .done, haptic: .success)
            }
            guard !needsAttention.subtracting(notifiedShareBatches).isEmpty,
                  let presenter = navigator.topViewController, presenter.viewIfLoaded?.window != nil,
                  presentedViewController == nil, presenter.presentedViewController == nil,
                  !(presenter is StorageSharesController) else { return }
            notifiedShareBatches.formUnion(needsAttention)
            presenter.presentConfirmation(
                title: "有分享尚未投递",
                message: "尚未投递的内容仍保留。可在分享内容中重试、改投其他会话或删除。",
                cancelTitle: "稍后", confirmTitle: "查看分享",
            ) { [weak self] in
                guard let self else { return }
                navigator.pushViewController(StorageSharesController(runtime: chatRuntime), animated: true)
            }
        }
    }

    /// 「打开方式」送来的文件先排队，等会话恢复后投入当前草稿。
    func attachFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingFiles += urls
        restoreChatIfReady()
    }

    private func deliverPendingFiles(alreadyOpened: Bool = false) {
        guard restoredChat, !awaitingChatSelection, !pendingFiles.isEmpty || !pendingInbox.isEmpty else { return }
        let urls = pendingFiles
        let items = pendingInbox
        pendingInbox.removeAll()
        pendingFiles.removeAll()
        if !alreadyOpened {
            if let current = chatController.chat, chatRuntime.summary(current.id) != nil {
                open(current, picked: true)
            } else {
                sidebar.startNewChat()
            }
        }
        if !urls.isEmpty { chatController.attachFiles(urls) }
        if !items.isEmpty { chatController.attachInbox(items) }
    }
    /// 启动时锁存，后续手动打开设置的新标记不能改变本次恢复决策。
    private let previousOpeningInterrupted = ChatOpeningRecovery.pending()
    @objc private dynamic var opensChatAfterWelcome = false
    /// An `apelin://` link that came before the conversations were read,
    /// or an import that came during the welcome.
    private var pendingLink: ApelinLink?
    /// A link is being looked up: the launch's own restore waits for it.
    @objc private dynamic var isResolvingLink = false
    @objc private dynamic lazy var sidebarNavigation = UINavigationController(rootViewController: sidebar)
    /// The conversation page, made once and handed each conversation picked.
    /// Its Delete Conversation… goes through the sidebar's Delete, which
    /// leaves the page to what is picked next.
    @objc private dynamic lazy var chatController: ChatController = {
        let page = ChatController()
        page.runtime = chatRuntime
        page.onDelete = { [weak self, weak page] id in
            self?.sidebar.delete(id, from: .moreMenu, presenter: page)
        }
        page.onSelectHistoryChat = { [weak self] summary in self?.open(summary, picked: true) }
        page.onOpenChat = { [weak self] summary in
            // `open` moves the sidebar's highlight with the page
            self?.open(summary, picked: true)
        }
        page.onOpenGit = { [weak self] in self?.openGit() }
        page.onNewChat = { [weak self] in self?.sidebar.startNewChat() }
        return page
    }()

    /// Beside the page, the sidebar is always this wide.
    private static let sidebarWidth: CGFloat = 340
    /// The narrowest page the sidebar goes beside: an iPhone's width.
    private static let minimumPageWidth: CGFloat = 402
    /// What an open drawer leaves of the page, to tap or pan it back.
    private static let drawerMargin: CGFloat = 64
    /// The widest a drawer gets, in an iPhone's landscape.
    private static let maximumDrawerWidth: CGFloat = 400

    /// The page covers the shade, and the shade takes the tap and the pan
    /// that close an open drawer.
    private let shade = DrawerShade()

    /// Wide, the sidebar's button hides it.
    @objc private dynamic var isSidebarHidden = false
    /// Narrow, how far the drawer is out: 0 closed, 1 open, between while a
    /// pan moves it.
    @objc private dynamic var drawerProgress: CGFloat = 0
    /// The progress a pan started from.
    @objc private dynamic var panStart: CGFloat = 0
    /// The layout last applied, to notice the window crossing between the two.
    private var laidOutAsDrawer: Bool?

    /// Narrow: a compact width, or a regular one without the room for the
    /// sidebar beside a page an iPhone's width. A regular width is not
    /// always an iPad's: an iPhone Duo's inner display held upright is
    /// 669 pt wide, and beside the sidebar its page was 329. There the
    /// sidebar comes out over the page, as a split view's does in an iPad's
    /// portrait. Read on every layout: the window changes width under the
    /// running app.
    @objc private dynamic var isDrawer: Bool {
        let width = viewIfLoaded?.bounds.width ?? 0
        return traitCollection.horizontalSizeClass == .compact
            || (width > 0 && width < Self.sidebarWidth + Self.minimumPageWidth)
    }

    @objc private dynamic var drawerWidth: CGFloat {
        min(view.bounds.width - Self.drawerMargin, Self.maximumDrawerWidth)
    }

    /// Whether the sidebar is on screen, beside the page or over it.
    @objc private dynamic var isSidebarShown: Bool {
        isDrawer ? drawerProgress > 0 : !isSidebarHidden
    }

    init() {
        super.init(nibName: nil, bundle: nil)
        chatRuntime.prefetchHeads()
        sidebar.runtime = chatRuntime
        sidebar.onSelect = { [weak self] chat, picked in self?.open(chat, picked: picked) }
        sidebar.onProjectsLoaded = { [weak self] in self?.restoreChatIfReady() }
        // startNewChat has just put that conversation on the page
        sidebar.onSendPrompt = { [weak self] text in self?.chatController.sendPrompt(text) }
        sidebar.onOpenSettings = { [weak self] in self?.openSettings() }
        chatRuntime.onSearchIndexReady = { [weak self] in
            guard let self else { return }
            ChatWidgetPublisher.shared.refreshHomePreviews(for: self.chatRuntime)
        }
        chatRuntime.onChange = { [weak self] in
            guard let self else { return }
            eventRefresh.cancel()
            ChatWidgetPublisher.shared.chatsChanged()
            chatRuntime.activityIcons.update(chatRuntime)
            sidebar.refresh()
            restoreChatIfReady()
            if hasAppeared { chatRuntime.startSearchIndexIfNeeded() }
            chatController.refreshRuntime()
            chatController.refreshConversationCenter()
            // after everything above has read the new state: the page leaves a
            // conversation the runtime no longer has
            leaveGoneChat()
            if shareSnapshotTask == nil {
                shareSnapshotTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard let self else { return }
                    shareSnapshotTask = nil
                    if chatRuntime.isLoaded { chatRuntime.publishShareDestinations() }
                }
            }
        }
        chatRuntime.onEventsChanged = { [weak self] change in
            guard let self else { return }
            var timing = ChatRefreshTiming("运行事件共享发布")
            defer { timing.finish() }
            // 此发布器也负责实时活动，保留其既有触发时机和节流规则。
            ChatWidgetPublisher.shared.chatsChanged()
            timing.mark("共享发布器")
            eventRefresh.enqueue(
                change.id,
                summaryChanged: change.summaryChanged,
                filesMayHaveChanged: change.filesMayHaveChanged,
            )
        }
        ChatWidgetPublisher.shared.attach(chatRuntime)
        ChatRuntime.active = chatRuntime
        chatRuntime.onDraftRestored = { [weak self] id in self?.chatController.restoreDraft(for: id) }
        chatRuntime.onUnsentReturned = { [weak self] id, returned in
            self?.chatController.unsentReturned(returned, to: id)
        }
        chatRuntime.onError = { [weak self] error in
            self?.presentNotice(title: "Unable to Load Chats", message: error.readableMessage)
        }
        chatRuntime.onSaveFailure = { [weak self] error in
            guard let self else { return }
            StorageWarning.saveFailed(error, from: self)
        }
        chatRuntime.onSaveRecovered = { StorageWarning.saveRecovered() }
        chatRuntime.onBuildsCompleted = { [weak self] count in
            guard let self else { return }
            StarPrompt.buildsCompleted(count, from: self)
        }
    }

    /// A restored chat already names its project. A fresh phone chat must
    /// wait for the sidebar's saved project, rather than racing it into General.
    @objc private dynamic func restoreChatIfReady() {
        guard !WelcomeFlow.shouldPresent, chatRuntime.isLoaded, !isResolvingLink else { return }
        defer {
            deliverPendingFiles()
            deliverShares()
        }
        if let link = pendingLink {
            pendingLink = nil
            open(link)
            // an import's sheet goes over the page the launch still restores
            guard Self.isImport(link) else { return }
        }
        guard !restoredChat else { return }
        if let interrupted = previousOpeningInterrupted {
            guard sidebar.hasLoadedProjects else { return }
            ChatOpeningRecovery.finish(interrupted)
            // 留在原项目列表，让读者选择重试，不删除历史也不重建空会话。
            waitForChatSelection()
            return
        }
        // 读者未点选工作区时，才由启动偏好决定是否创建聊天。
        let launchPick = sidebar.takeLaunchPick()
        if Preferences.launch == .newChat, launchPick == .none, chatRuntime.isChatListComplete,
           pendingFiles.isEmpty, pendingInbox.isEmpty {
            guard sidebar.hasLoadedProjects else { return }
            restoredChat = true
            sidebar.startNewChat(picked: false)
            return
        }
        // 打开空工作区可能同步触发 onChange，必须先标记已恢复。
        switch launchPick {
        case .restore:
            restoredChat = true
            open(sidebar.preferredChat, picked: false)
            return
        case .unavailable:
            waitForChatSelection()
            return
        case .none:
            break
        }
        if let saved = Self.savedChatID, let summary = chatRuntime.summary(saved) {
            restore(summary)
        } else if !chatRuntime.isChatListComplete {
            // 全局记录可能只是暂时不可读；按最近交互回退会覆盖它和工作区的记忆。
            waitForChatSelection()
        } else if sidebar.hasLoadedProjects {
            // 全局选中项已失效：先按上次工作区的独立记忆恢复。
            // 该工作区也没有会话时，才沿用原来的全局最近项回退。
            if let recent = sidebar.preferredChat ?? SidebarOrder.newest(chatRuntime.summaries) {
                restore(recent)
            } else {
                restoredChat = true
                if isDrawer || traitCollection.userInterfaceIdiom == .phone || opensChatAfterWelcome {
                    sidebar.startNewChat(picked: false)
                }
            }
        }
    }

    private func waitForChatSelection() {
        restoredChat = true
        awaitingChatSelection = true
        if isDrawer { setDrawerOpen(true) }
    }

    /// The conversation at launch: `open` puts it on the page and moves the
    /// sidebar's highlight with it, so neither is shown without the other.
    private func restore(_ summary: ChatSummary) {
        restoredChat = true
        open(summary, picked: false)
    }

    /// The conversation shown last, to show again at launch.
    @objc private dynamic static var savedChatID: UUID? {
        UserDefaults.standard.string(forKey: "chat.selectedID").flatMap(UUID.init(uuidString:))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCreatorPrompt(_:)),
            name: .apelinOpenPluginCreatorPrompt,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePluginAgentTrigger(_:)),
            name: .apelinPluginAgentTrigger,
            object: nil,
        )
        view.backgroundColor = .panelBackground
        Task { @MainActor in
            await chatRuntime.load(keeping: Self.savedChatID)
            processPendingPluginAgentTriggers()
            // 冷启动不会收到 willEnterForeground，会话加载完就按间隔试一次。
            MeasurementRunner.startAutomaticallyIfDue()
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(enteredForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(enteredBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(syncViewedChat),
            name: UIApplication.didBecomeActiveNotification,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(resignedActive),
            name: UIApplication.willResignActiveNotification,
            object: nil,
        )

        // the detail column sits a step above the sidebar: in the dark its
        // grounds resolve to their elevated shade, as a sheet's do
        if #available(iOS 17.0, *) {
            navigator.traitOverrides.userInterfaceLevel = .elevated
        } else {
            setOverrideTraitCollection(UITraitCollection(userInterfaceLevel: .elevated), forChild: navigator)
        }
        for child in [sidebarNavigation, navigator] {
            addChild(child)
            view.addSubview(child.view)
            child.didMove(toParent: self)
        }
        navigator.delegate = self
        navigator.view.layer.shadowColor = UIColor.black.cgColor
        navigator.view.layer.shadowRadius = 12

        shade.onClose = { [weak self] in self?.setDrawerOpen(false) }
        shade.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(panDrawer)).then {
            $0.delegate = self
        })
        view.addSubview(shade)
        // the pan that brings the drawer out starts anywhere on the page
        navigator.view.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(panDrawer)).then {
            $0.delegate = self
        })
    }

    private var hasAppeared = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        chatRuntime.startSearchIndexIfNeeded()
        // 冷启动不会收到 willEnterForeground；自动签到这里补一次（当天已跑过则不动）。
        CheckInStore.shared.automaticRunIfNeeded()
        guard WelcomeFlow.shouldPresent else {
            StorageWarning.checkFreeSpace(from: self)
            return
        }
        presentWelcome()
    }

    /// Space freed while the app was away lets the chats kept in memory
    /// be written; space still short is said again only after a save worked.
    @objc private dynamic func enteredForeground() {
        chatRuntime.retryUnsaved()
        // A run whose end the app never read — the app was killed in the
        // middle of it, or the host restarted — ends here rather than only
        // at the next launch.
        Task {
            await chatRuntime.reconcileRuns()
            ChatWidgetPublisher.shared.chatsChanged()
        }
        StorageWarning.checkFreeSpace(from: self)
        CheckInStore.shared.automaticRunIfNeeded()
    }

    /// What streamed or was typed since the last write goes to disk before
    /// the app is suspended, rather than at the end of its interval.
    @objc private dynamic func enteredBackground() {
        let task = UIApplication.shared.beginBackgroundTask(withName: "Save Chats")
        // 后台入口先同步一次宿主状态再落盘：刚结束的回合不至于在盘上
        // 还标着进行中，回前台时实时活动也不必先补一场对齐。
        Task {
            await chatRuntime.reconcileRuns()
            ChatWidgetPublisher.shared.chatsChanged()
            chatRuntime.saveNow {
                UIApplication.shared.endBackgroundTask(task)
            }
        }
    }

    /// Out of the reader's sight, the conversation on the page is no longer
    /// looked at: a reply that comes meanwhile leaves it unread, until the
    /// app is back in front with it.
    @objc private dynamic func resignedActive() {
        chatRuntime.viewedChat = nil
    }

    /// Tells the runtime which conversation the reader is looking at
    /// (`ChatRuntime.viewedChat`): the one on the conversation page, while
    /// that page is the column's, no drawer is out over it and the app is
    /// in front. A sheet over the page does not count: nothing tells the
    /// page when one goes, and its conversation is still the page under it.
    @objc private dynamic func syncViewedChat() {
        let page = navigator.topViewController as? ChatController
        let isLooking = UIApplication.shared.applicationState == .active && !(isDrawer && drawerProgress > 0)
        chatRuntime.viewedChat = isLooking ? page?.chat?.id : nil
    }

    @objc dynamic func presentWelcome() {
        guard presentedViewController == nil else { return }
        WelcomeFlow.present(from: self) { [weak self] project in
            guard let self else { return }
            if let project {
                restoredChat = true
                sidebar.openCreatedProject(project)
                // a link held through the welcome opens now, if there was one
                restoreChatIfReady()
            } else {
                opensChatAfterWelcome = true
                restoreChatIfReady()
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if laidOutAsDrawer != isDrawer {
            // a window narrowed with the sidebar beside the page, or widened
            // with the drawer out, starts the other layout closed and shown
            laidOutAsDrawer = isDrawer
            drawerProgress = 0
            isSidebarHidden = false
            syncBarItems()
            syncVisibility()
            if isDrawer, restoredChat, navigator.viewControllers.first is NothingSelectedController {
                // After this pass: showing a page lays the columns out again.
                // This pass may be that very showing. Launched in the
                // background (a Live Activity relaunches the app after a
                // reboot), the scene is not laid out before the saved
                // conversation is restored, and its first layout comes inside
                // the restore's own showing of it. So the icon is checked
                // again once the page is in (issue #38).
                DispatchQueue.main.async { [weak self] in
                    guard let self, isDrawer, chatRuntime.isLoaded,
                          navigator.viewControllers.first is NothingSelectedController else { return }
                    guard !awaitingChatSelection, chatRuntime.isChatListComplete else {
                        setDrawerOpen(true)
                        return
                    }
                    sidebar.startNewChat(picked: false)
                }
            }
            // a drawer that was out is gone; after this pass, since reading
            // a conversation redraws the sidebar and the page
            DispatchQueue.main.async { [weak self] in self?.syncViewedChat() }
        }
        layoutColumns()
    }

    /// Places both columns for the current state; inside an animation
    /// block, it is what the animation moves to. Worked out left to right
    /// and mirrored right to left.
    @objc private dynamic func layoutColumns() {
        let bounds = view.bounds
        if isDrawer {
            let width = drawerWidth
            let shift = view.directionalOffset(width * drawerProgress)
            // the drawer comes out from under the page, a little behind it
            place(
                sidebarNavigation.view,
                in: view.directionalFrame(CGRect(x: 0, y: 0, width: width, height: bounds.height)),
                shift: view.directionalOffset(-width * 0.25 * (1 - drawerProgress)),
            )
            place(navigator.view, in: bounds, shift: shift)
            chatController.keepBackgroundStill(shift: shift)
            place(shade, in: bounds, shift: shift)
            shade.alpha = drawerProgress
            navigator.view.layer.shadowOpacity = 0.15
        } else {
            let width = isSidebarHidden ? 0 : Self.sidebarWidth
            place(
                sidebarNavigation.view,
                in: view.directionalFrame(
                    CGRect(x: width - Self.sidebarWidth, y: 0, width: Self.sidebarWidth, height: bounds.height),
                ),
                shift: 0,
            )
            place(
                navigator.view,
                in: view.directionalFrame(CGRect(x: width, y: 0, width: bounds.width - width, height: bounds.height)),
                shift: 0,
            )
            chatController.keepBackgroundStill(shift: 0)
            place(shade, in: bounds, shift: 0)
            shade.alpha = 0
            navigator.view.layer.shadowOpacity = 0
        }
        navigator.view.layer.shadowPath = UIBezierPath(rect: navigator.view.bounds).cgPath
    }

    /// By bounds and center, which hold under a transform, then the
    /// transform: a pan moves only the transform.
    @objc private dynamic func place(_ subview: UIView, in frame: CGRect, shift: CGFloat) {
        subview.bounds = CGRect(origin: .zero, size: frame.size)
        subview.center = CGPoint(x: frame.midX, y: frame.midY)
        subview.transform = CGAffineTransform(translationX: shift, y: 0)
    }

    /// What is out of sight is out of reach too: an offscreen sidebar is
    /// hidden, and a page under an open drawer is not read.
    @objc private dynamic func syncVisibility() {
        let visibilityChanged = sidebarNavigation.view.isHidden == isSidebarShown
        sidebarNavigation.view.isHidden = !isSidebarShown
        if visibilityChanged { sidebar.refreshActivityViews() }
        shade.isHidden = !isDrawer || drawerProgress == 0
        navigator.view.accessibilityElementsHidden = isDrawer && drawerProgress > 0
    }

    @objc private dynamic func animateLayout(velocity: CGFloat = 0, completion: (() -> Void)? = nil) {
        // shown before it moves in; hidden only once it is out
        if sidebarNavigation.view.isHidden { sidebarNavigation.view.isHidden = false; sidebar.refreshActivityViews() }
        shade.isHidden = !isDrawer
        UIView.animate(
            withDuration: 0.4,
            delay: 0,
            usingSpringWithDamping: 1,
            initialSpringVelocity: velocity,
            options: [.allowUserInteraction, .beginFromCurrentState],
        ) {
            self.layoutColumns()
            self.navigator.view.layoutIfNeeded()
        } completion: { _ in
            self.syncVisibility()
            completion?()
        }
    }

    // MARK: - Showing and hiding the sidebar

    @objc dynamic func setDrawerOpen(_ open: Bool, velocity: CGFloat = 0) {
        guard isDrawer else { return }
        // the keyboard goes with the column it typed into
        (open ? navigator.view : sidebarNavigation.view).endEditing(true)
        drawerProgress = open ? 1 : 0
        // 抽屉只平移整页。此时替换按钮会让导航栏在回弹中单独重排。
        if let menu = navigator.topViewController?.navigationItem.leftBarButtonItem as? RootBarItem {
            menu.accessibilityLabel = sidebarButtonLabel
        }
        animateLayout(velocity: velocity)
        // the page under an open drawer is not looked at
        syncViewedChat()
    }

    @objc private dynamic func toggleSidebar() {
        if isDrawer {
            setDrawerOpen(drawerProgress == 0)
        } else {
            isSidebarHidden.toggle()
            syncBarItems()
            animateLayout()
        }
    }

    @objc private dynamic func panDrawer(_ pan: UIPanGestureRecognizer) {
        let width = drawerWidth
        guard width > 0 else { return }
        switch pan.state {
        case .began:
            panStart = drawerProgress
            navigator.view.endEditing(true)
            if sidebarNavigation.view.isHidden { sidebarNavigation.view.isHidden = false; sidebar.refreshActivityViews() }
            shade.isHidden = false
        case .changed:
            let travel = view.directionalOffset(pan.translation(in: view).x)
            drawerProgress = min(max(panStart + travel / width, 0), 1)
            layoutColumns()
        case .ended:
            // positive toward the trailing side, the way the drawer comes out
            let velocity = view.directionalOffset(pan.velocity(in: view).x)
            let open = abs(velocity) > 300 ? velocity > 0 : drawerProgress > 0.5
            let distance = abs((open ? 1 : 0) - drawerProgress) * width
            setDrawerOpen(open, velocity: distance > 0 ? abs(velocity) / distance : 0)
        default:
            setDrawerOpen(drawerProgress > 0.5)
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        guard isDrawer, drawerProgress > 0 else { return false }
        setDrawerOpen(false)
        return true
    }

    // MARK: - The detail column

    /// The picked conversation on the one conversation page, and the sidebar
    /// highlighting it: the two move together, so what the reader reads is
    /// what the sidebar names. With none left picked, beside the sidebar the
    /// column shows the icon, and behind a drawer a new conversation. The page
    /// is put back at the root only when something else is there; otherwise it
    /// takes the conversation where it is. Only a conversation the reader
    /// picked puts the drawer away. What is shown is what the reader looks at,
    /// unless a drawer is out over it (`syncViewedChat`).
    ///
    /// Every way to a conversation goes through here — a row, New Chat, the
    /// launch, a fork, an `apelin://` link — so the page and the highlight
    /// cannot end up naming different conversations.
    private func open(_ chat: ChatSummary?, picked: Bool) {
        var timing = ChatRefreshTiming("打开会话入口")
        defer {
            syncViewedChat()
            timing.mark("可见状态同步")
            timing.finish()
        }
        guard let chat else {
            guard chatRuntime.isLoaded else { return }
            if isDrawer, chatRuntime.isChatListComplete {
                // newChat 会同步触发 onChange；附件要等实际打开后再投递。
                awaitingChatSelection = true
                sidebar.startNewChat(picked: picked)
            } else {
                awaitingChatSelection = !chatRuntime.isChatListComplete
                if !(navigator.viewControllers.first is NothingSelectedController) {
                    navigator.show(NothingSelectedController())
                }
                if isDrawer { setDrawerOpen(true) }
            }
            return
        }
        sidebar.highlight(chat)
        UserDefaults.standard.set(chat.id.uuidString, forKey: "chat.selectedID")
        timing.mark("侧栏选中")
        chatController.use(chat)
        timing.mark("聊天页面切换")
        sidebar.rememberOpened(chat)
        if navigator.viewControllers.first !== chatController {
            navigator.show(chatController)
        } else if navigator.topViewController !== chatController {
            navigator.popToRootViewController(animated: false)
        }
        if picked, drawerProgress > 0 {
            setDrawerOpen(false)
        }
        if awaitingChatSelection {
            awaitingChatSelection = false
            deliverPendingFiles(alreadyOpened: true)
        }
        timing.mark("导航和抽屉")
    }

    /// The conversation on the page has gone from the runtime — its record
    /// taken with its project's folder (`forgetDeletedProjects`), or a delete
    /// that nothing picked the next one after. It is left the way a delete
    /// leaves it: the sidebar moves to the newest conversation its workspace
    /// still has and the page follows it (`open(_:picked:)`), or the column
    /// goes back to the icon, so a conversation that is no longer there is
    /// never left on screen as if it were. After this change has reached
    /// everything else — the sidebar and the page have just read it — and
    /// only while the page still shows the one that went.
    private func leaveGoneChat() {
        guard let shown = chatController.chat, chatRuntime.summary(shown.id) == nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  chatController.chat?.id == shown.id,
                  chatRuntime.summary(shown.id) == nil
            else { return }
            sidebar.recovered(from: shown.id)
            guard chatController.chat?.id == shown.id else { return }
            // nothing highlighted to move: the page goes to the conversation
            // the sidebar does name, or leaves the column with none
            open(sidebar.selectedChat, picked: false)
        }
    }

    /// Opens an `apelin://` link: its conversation, in its project, as if
    /// picked, which on an iPhone puts the drawer away. It is opened the one
    /// way a conversation is (`open(_:picked:)`), so the page leaves the one
    /// it showed rather than the sidebar's highlight moving alone. One that
    /// names nothing leaves the page as it was and says so. A link before the
    /// conversations are read waits for them, and the launch shows it instead
    /// of the conversation saved; one that comes during the welcome waits for
    /// it to finish too — a link tapped in a message, a notification or a
    /// widget is what brought the reader here, so dropping it silently leaves
    /// them on a conversation they did not ask for. A prompt goes into a new
    /// General Chat's composer with the keyboard up, and waits there for the
    /// reader's Send. An import is a sheet over the page
    /// (`RepositoryImportFlow`).
    func open(_ link: ApelinLink) {
        guard link != .app else { return }
        guard !WelcomeFlow.shouldPresent else {
            pendingLink = link
            return
        }
        guard chatRuntime.isLoaded else {
            pendingLink = link
            return
        }
        guard !Self.isImport(link) else {
            openImport(link)
            return
        }
        isResolvingLink = true
        Task { [weak self] in
            guard let self else { return }
            let destination = await ChatLinkTarget.resolve(link, in: chatRuntime)
            isResolvingLink = false
            guard let destination else {
                ChatLinkTarget.reportUnresolved(link)
                restoreChatIfReady()
                return
            }
            restoredChat = true
            switch destination {
            case let .chat(summary):
                open(summary, picked: true)
            case let .newChat(project, draft):
                let summary = chatRuntime.newChat(project: project, preferring: nil)
                if let draft {
                    chatRuntime.saveDraft(ComposerDraft(text: draft), for: summary.id)
                }
                // the page first: the draft and the keyboard are the
                // conversation this link names, not the one it replaces
                open(summary, picked: true)
                guard draft != nil else { return }
                // the conversation may have been on the page already, untouched
                chatController.restoreDraft(for: summary.id)
                chatController.beginTyping()
            }
        }
    }

    private static func isImport(_ link: ApelinLink) -> Bool {
        switch link {
        case .importRepository, .invalidImport: true
        default: false
        }
    }

    /// The import's confirmation; the project it opens, an imported one on
    /// a new conversation that sends nothing, or one that had the
    /// repository already as its link would open it.
    private func openImport(_ link: ApelinLink) {
        guard case let .importRepository(address, branch) = link else {
            RepositoryImportFlow.reportUnreadableLink()
            return
        }
        let request = RepositoryImportPlan.Request(address: address, branch: branch)
        RepositoryImportFlow.open(request, from: self) { [weak self] project, imported in
            guard let self else { return }
            guard imported else {
                open(.project(project.projectID ?? project.name))
                return
            }
            restoredChat = true
            sidebar.openCreatedProject(project)
        }
    }

    private var sidebarButtonLabel: String {
        isSidebarShown ? String(localized: "Hide Sidebar") : String(localized: "Show Sidebar")
    }

    /// 每个页面独立持有按钮，避免导航转场时两个页面争用同一个视图。
    @objc private dynamic func syncBarItems() {
        guard let top = navigator.topViewController else { return }
        syncBarItems(on: top)
    }

    @objc private dynamic func syncBarItems(on controller: UIViewController) {
        let item = controller.navigationItem
        let isRoot = navigator.viewControllers.first === controller
        var leading = (item.leftBarButtonItems ?? []).filter { !($0 is RootBarItem) }
        var trailing = (item.rightBarButtonItems ?? []).filter { !($0 is RootBarItem) }
        // narrow, a page pushed above the root goes back to it with its back
        // button; the drawer opens from the root
        if !isDrawer || isRoot {
            if leading.isEmpty {
                item.leftItemsSupplementBackButton = true
            }
            leading.insert(
                RootBarItem(
                    image: UIImage(systemName: isDrawer ? "line.3.horizontal" : "sidebar.leading"),
                    primaryAction: UIAction { [weak self] _ in self?.toggleSidebar() },
                ).then {
                    $0.accessibilityLabel = self.sidebarButtonLabel
                },
                at: 0,
            )
        }
        // 抽屉展开时也要为新切入的会话保留搜索，遮罩负责拦截触控。
        // 宽屏分栏仍只在收起侧栏时显示搜索。
        if isRoot, isDrawer || isSidebarHidden {
            let search = UIAction { [weak self] action in
                self?.chatController.presentMessageSearch(from: action.sender as? UIView)
            }
            let searchItem: RootBarItem
            if #available(iOS 26.0, *) {
                searchItem = RootBarItem(
                    image: UIImage(systemName: "magnifyingglass"),
                    primaryAction: search,
                ).then {
                    $0.accessibilityLabel = String(localized: "Search in Conversation")
                }
            } else {
                searchItem = RootBarItem(customView: rootToolGroup(search: search))
            }
            // UIKit 从最右侧向左排列：菜单、搜索、常驻雷达、按需显示的图钉。
            if let chats = controller as? ChatController,
               let radarIndex = trailing.firstIndex(where: { $0 === chats.radarBarButtonItem }) {
                trailing.insert(searchItem, at: radarIndex)
            } else {
                trailing.append(searchItem)
            }
        }
        item.leftBarButtonItems = leading.isEmpty ? nil : leading
        item.rightBarButtonItems = trailing.isEmpty ? nil : trailing
    }

    // MARK: - Root tools

    /// 顶栏唯一的快捷方式（搜索）在 iOS 26 之前放在一个自定义视图里。
    private func rootToolGroup(search: UIAction) -> UIView {
        RootToolGroup(tools: [
            (symbol: "magnifyingglass", label: String(localized: "Search in Conversation"), action: search),
        ])
    }

    @objc private func handleCreatorPrompt(_ note: Notification) {
        guard let prompt = note.object as? String, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        openChatAndSendPrompt(prompt, startNew: true)
    }

    @objc private func handlePluginAgentTrigger(_ note: Notification) {
        guard chatRuntime.isLoaded,
              let request = note.object as? PluginAgentTriggerRequest,
              let pending = PluginAgentTriggerInbox.shared.take(request.id)
        else { return }
        pendingPluginAgentTriggers.append(pending)
        processPendingPluginAgentTriggers()
    }

    private func processPendingPluginAgentTriggers() {
        guard chatRuntime.isLoaded else { return }
        pendingPluginAgentTriggers.append(contentsOf: PluginAgentTriggerInbox.shared.drain())
        guard !isProcessingPluginAgentTriggers, !pendingPluginAgentTriggers.isEmpty else { return }
        isProcessingPluginAgentTriggers = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            while !pendingPluginAgentTriggers.isEmpty {
                let request = pendingPluginAgentTriggers.removeFirst()
                await openPluginAgentTrigger(request)
            }
            isProcessingPluginAgentTriggers = false
        }
    }

    private func openPluginAgentTrigger(_ request: PluginAgentTriggerRequest) async {
        if presentedViewController != nil {
            await withCheckedContinuation { continuation in
                dismiss(animated: true) { continuation.resume() }
            }
        } else if sidebarNavigation.presentedViewController != nil {
            await withCheckedContinuation { continuation in
                sidebarNavigation.dismiss(animated: true) { continuation.resume() }
            }
        } else if sidebar.presentedViewController != nil {
            await withCheckedContinuation { continuation in
                sidebar.dismiss(animated: true) { continuation.resume() }
            }
        } else if navigator.presentedViewController != nil {
            await withCheckedContinuation { continuation in
                navigator.dismiss(animated: true) { continuation.resume() }
            }
        }
        guard await sidebar.startNewChat(projectID: request.projectID) else {
            NSLog("Luros plugin triggerAgent failed: project is unavailable")
            return
        }
        navigator.popToRootViewController(animated: false)
        chatController.sendPrompt(request.prompt)
    }

    private func openChatAndSendPrompt(_ text: String, startNew: Bool) {
        let deliver = { [weak self] in
            guard let self else { return }
            if startNew || self.chatController.chat == nil {
                self.sidebar.startNewChat(picked: true)
            } else if self.isDrawer {
                self.setDrawerOpen(false)
            }
            self.navigator.popToRootViewController(animated: false)
            self.chatController.sendPrompt(text)
        }
        if presentedViewController != nil {
            dismiss(animated: true, completion: deliver)
        } else if sidebarNavigation.presentedViewController != nil {
            sidebarNavigation.dismiss(animated: true, completion: deliver)
        } else if sidebar.presentedViewController != nil {
            sidebar.dismiss(animated: true, completion: deliver)
        } else if navigator.presentedViewController != nil {
            navigator.dismiss(animated: true, completion: deliver)
        } else {
            deliver()
        }
    }

    /// 设置作为详情页里的一页压在对话之上，用导航栏的返回键退回。
    private func openSettings() {
        if isDrawer, drawerProgress > 0 {
            setDrawerOpen(false)
        }
        guard !(navigator.topViewController is SettingsViewController) else { return }
        navigator.pushViewController(SettingsViewController(), animated: true)
    }

    /// The visual Git page for the conversation's project, full screen —
    /// it is a place to work in, not a card. A conversation with no project
    /// (a temporary one) has no repository to show.
    private func openGit() {
        guard let project = chatController.chat?.projectName else {
            presentNotice(
                title: "No Project",
                message: String(localized: "This conversation is not in a project, so it has no repository."),
            )
            return
        }
        presentPageFullScreen(GitController(projectName: project))
    }

    override var childForStatusBarStyle: UIViewController? {
        navigator
    }

    override var childForStatusBarHidden: UIViewController? {
        navigator
    }

    override var childForHomeIndicatorAutoHidden: UIViewController? {
        navigator
    }
}

extension RootInterfaceController: UINavigationControllerDelegate {
    @objc dynamic func navigationController(
        _: UINavigationController,
        willShow viewController: UIViewController,
        animated _: Bool,
    ) {
        syncBarItems(on: viewController)
    }
}

extension RootInterfaceController: UIGestureRecognizerDelegate {
    /// Narrow only, and sideways: toward the trailing side (right, or left
    /// right to left) on a root page with the drawer closed, back on the
    /// shade with it open. Anything else is the page's: its scrolling, a
    /// selection's handles, content scrolled sideways (a code block, a
    /// table, the attachments) that this pan would move, and the swipe back
    /// on a pushed page.
    @objc dynamic func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let pan = gesture as? UIPanGestureRecognizer, isDrawer, presentedViewController == nil else {
            return false
        }
        let velocity = pan.velocity(in: view)
        guard abs(velocity.x) > abs(velocity.y) else { return false }
        let outward = view.directionalOffset(velocity.x)
        if pan.view === shade {
            return outward < 0
        }
        let rightward = !view.laysOutRightToLeft
        var touched = navigator.view.hitTest(pan.location(in: navigator.view), with: nil)
        while let view = touched {
            if let text = view as? TextLabelView, text.selectionRange != nil {
                return false
            }
            if let scroll = view as? UIScrollView, scroll.scrollsSideways(underPanRightward: rightward) {
                return false
            }
            touched = view.superview
        }
        return drawerProgress == 0 && outward > 0 && navigator.viewControllers.count == 1
    }
}

/// The bar items `RootInterfaceController` puts on a page and takes back.
private final class RootBarItem: UIBarButtonItem {}

/// The root's own shortcuts on the chat page, in one bar item: the bar lays
/// separate items out with a gap of its own, and several of them took the room
/// the conversation's name needs. The glyphs share a frame this close instead,
/// each still a button of its own to a reader and to VoiceOver.
private final class RootToolGroup: UIView {
    /// One button's square, and the points between two of them.
    private static let buttonSize: CGFloat = 34
    private static let gap: CGFloat = 2

    init(tools: [(symbol: String, label: String, action: UIAction)]) {
        super.init(frame: CGRect(origin: .zero, size: Self.size(for: tools.count)))
        for (index, tool) in tools.enumerated() {
            var configuration = UIButton.Configuration.plain()
            configuration.image = UIImage(systemName: tool.symbol)
            configuration.contentInsets = .zero
            let button = UIButton(configuration: configuration)
            button.frame = CGRect(
                x: CGFloat(index) * (Self.buttonSize + Self.gap),
                y: 0,
                width: Self.buttonSize,
                height: Self.buttonSize,
            )
            button.autoresizingMask = [.flexibleTopMargin, .flexibleBottomMargin]
            button.accessibilityLabel = tool.label
            button.addAction(tool.action, for: .touchUpInside)
            addSubview(button)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(tools:)")
    }

    override var intrinsicContentSize: CGSize {
        Self.size(for: subviews.count)
    }

    private static func size(for count: Int) -> CGSize {
        guard count > 0 else { return .zero }
        return CGSize(
            width: CGFloat(count) * buttonSize + CGFloat(count - 1) * gap,
            height: buttonSize,
        )
    }
}

private extension UIScrollView {
    /// Whether a pan to the right (or left) would scroll this sideways: to
    /// the right, content scrolled away from its left end comes back; to
    /// the left, content with more of it on the right goes on.
    func scrollsSideways(underPanRightward rightward: Bool) -> Bool {
        if rightward {
            return contentOffset.x > -adjustedContentInset.left + 0.5
        }
        return contentOffset.x < contentSize.width + adjustedContentInset.right - bounds.width - 0.5
    }
}

/// Over the page while the drawer is out: dims it, and a tap on it puts
/// the drawer away. VoiceOver reads it as that button.
private final class DrawerShade: UIView {
    @objc dynamic var onClose: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.black.withAlphaComponent(0.25)
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "Hide Sidebar")
        accessibilityTraits = .button
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(close)))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    @objc private dynamic func close() {
        onClose?()
    }

    override func accessibilityActivate() -> Bool {
        onClose?()
        return true
    }
}
