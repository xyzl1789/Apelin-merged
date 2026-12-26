import SnapKit
import Then
import UIKit

/// The sidebar, laid out as aimini's drawer is: three pages side by side —
/// 工作区、会话、文件三页位于底部的插件和设置入口上方。
///
/// It owns what all three read: the projects in `Projects/`, the one open,
/// and the conversations' runtime. A page is a child controller that reads
/// nothing else, so one can be rebuilt without the other two noticing.
final class SidebarController: UIViewController {
    private static let backgroundTag = 9021

    /// The pages, in the order the tabs show them: the workspace first, then
    /// the conversations it holds, then its files.
    enum Page: Int, CaseIterable {
        case workspaces
        case sessions
        case files

        var title: String.LocalizationValue {
            switch self {
            case .workspaces: "Workspaces"
            case .sessions: "Sessions"
            case .files: "Files"
            }
        }
    }

    /// The conversation to show, as it is picked, made or deleted: nil when
    /// none is left picked. `picked` when the reader chose it, by its row or
    /// New Chat, which puts a drawer away; a conversation that follows a
    /// workspace switch, a deletion or the launch changes behind it.
    var onSelect: ((ChatSummary?, _ picked: Bool) -> Void)?
    var onProjectsLoaded: (() -> Void)?
    /// A message to send in the conversation just picked, as if typed.
    var onSendPrompt: ((String) -> Void)?
    /// Settings as a page of its own, pushed where the app's pages are.
    var onOpenSettings: (() -> Void)?
    private(set) var hasLoadedProjects = false

    var runtime: ChatRuntime! {
        didSet {
            sessions.runtime = runtime
            workspacesPage.icons = runtime?.activityIcons
        }
    }

    private func refreshWorkspaces() {
        // 两个目录并行读取，第一张表就用真实会话头排序，不依赖消息预览或宿主对账。
        guard hasLoadedProjects, let runtime, runtime.isLoaded else { return }
        var current = ChatWorkspaceActivity(runtime.records.values.map(\.summary))
        if !runtime.isReconciled { current.running.removeAll() }
        workspacesPage.update(projects: projects, current: project, activity: current)
    }

    private let workspacesPage = SidebarWorkspacesController()
    private let sessions = SidebarSessionsController()
    private let filesPage = SidebarFilesController()

    /// The page on screen. Sessions first: the launch opens a conversation,
    /// and the reader is looking at it.
    private var page: Page = .sessions {
        didSet {
            guard page != oldValue else { return }
            applyPage()
        }
    }

    /// The projects in `Projects/`, once the host lists them; none until then.
    private var projects: [ProjectSummary] = []
    private let projectMonitor = ProjectCatalogMonitor()

    /// The open workspace. Nil is General Chat, the conversations no project
    /// holds — aimini has no such workspace, Apelin keeps them reachable.
    private var project: ProjectSummary? {
        didSet {
            UserDefaults.standard.set(project?.name, forKey: "chat.selectedProject")
            guard oldValue?.name != project?.name else {
                refreshWorkspaces()
                filesPage.update(project: project)
                return
            }
            sessions.switchProject(to: project?.name)
            refreshWorkspaces()
            filesPage.update(project: project)
        }
    }

    /// The picked conversation, kept here because the sessions page rebuilds
    /// its list and would otherwise forget what the reader left on.
    private var selectedID: UUID?
    private let chatSelection = WorkspaceChatSelection()

    /// 由根控制器在实际显示会话后记录，不由列表刷新或后台消息驱动。
    func rememberOpened(_ summary: ChatSummary) {
        let identity = summary.projectName.flatMap { name in
            projects.first(where: { $0.name == name })?.projectID
        }
        chatSelection.remember(summary, projectID: identity)
    }

    /// 启动恢复和工作区切换共用；不依赖列表视图是否已加载。
    var preferredChat: ChatSummary? {
        guard runtime.isLoaded else { return nil }
        return chatSelection.preferred(
            in: runtime.summaries,
            projectName: project?.name,
            projectID: project?.projectID,
            listComplete: runtime.isChatListComplete,
        )
    }

    private lazy var tabs: UISegmentedControl = {
        let control = UISegmentedControl(items: Page.allCases.map { String(localized: $0.title) })
        control.selectedSegmentIndex = Page.sessions.rawValue
        // 选中的页面是抽屉玻璃的一块，不是盖在上面的白色药丸：用文字本身
        // 颜色的淡染，让壁纸从选中态里也透出来。
        control.selectedSegmentTintColor = UIColor.label.withAlphaComponent(0.14)
        control.addAction(
            UIAction { [weak self, weak control] _ in
                guard let self, let control else { return }
                page = Page(rawValue: control.selectedSegmentIndex) ?? .sessions
            },
            for: .valueChanged,
        )
        return control
    }()

    /// Where a page is put; the other two stay loaded behind it, keeping
    /// their scroll position and what is expanded.
    private let content = UIView()
    private lazy var pluginsRow = SidebarFooterRow(
        symbol: SettingsGlyph.pluginSymbol,
        title: String(localized: "Plugins"),
    ) { [weak self] in
        self?.openSidebarPlugins()
    }

    private lazy var settingsRow = SidebarFooterRow(
        symbol: "gearshape",
        title: String(localized: "Settings"),
    ) { [weak self] in
        self?.onOpenSettings?()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        for name in [ChatMotion.changed, ChatActivityIndex.changed, UIAccessibility.reduceMotionStatusDidChangeNotification,
                     UIAccessibility.voiceOverStatusDidChangeNotification, UIApplication.didBecomeActiveNotification,
                     ForegroundBackground.changed] {
            NotificationCenter.default.addObserver(self, selector: #selector(refreshActivityViews), name: name, object: nil)
        }
        // The sidebar is a material, not a panel: the page behind it stays
        // legible through the glass, as the system's own sidebars do.
        view.backgroundColor = .clear
        let glass = GlassSurfaceView()
        view.addSubview(glass)
        glass.snp.makeConstraints { x in x.edges.equalToSuperview() }

        addChild(workspacesPage)
        addChild(sessions)
        addChild(filesPage)
        for page in [workspacesPage as UIViewController, sessions, filesPage] {
            content.addSubview(page.view)
            page.view.snp.makeConstraints { x in x.edges.equalToSuperview() }
            page.didMove(toParent: self)
        }

        view.addSubview(tabs)
        view.addSubview(content)
        view.addSubview(settingsRow)
        view.addSubview(pluginsRow)

        tabs.snp.makeConstraints { x in
            x.top.equalTo(view.safeAreaLayoutGuide).offset(10)
            x.leading.trailing.equalTo(view).inset(16)
            x.height.equalTo(42)
        }
        settingsRow.snp.makeConstraints { x in
            x.leading.trailing.equalTo(view).inset(16)
            x.bottom.equalTo(view.safeAreaLayoutGuide).inset(10)
        }
        pluginsRow.snp.makeConstraints { x in
            x.leading.trailing.equalTo(view).inset(16)
            x.bottom.equalTo(settingsRow.snp.top).offset(-8)
        }
        content.snp.makeConstraints { x in
            x.top.equalTo(tabs.snp.bottom).offset(12)
            x.leading.trailing.equalTo(view)
            x.bottom.equalTo(pluginsRow.snp.top).offset(-10)
        }

        workspacesPage.onPick = { [weak self] summary in
            guard let self else { return }
            switchWorkspace(to: summary)
            // aimini goes back to the conversations once a workspace is
            // picked: the files and the list are about to change under the
            // reader, and the conversations are what they came for.
            page = .sessions
        }
        workspacesPage.onCreate = { [weak self] in self?.openNewProject() }
        workspacesPage.onRename = { [weak self] summary in
            guard let self else { return }
            ProjectActions.rename(summary.name, from: self)
        }
        workspacesPage.onDelete = { [weak self] summary in
            self?.confirmDeleteWorkspace(summary)
        }

        sessions.onSelect = { [weak self] summary, picked in
            guard let self else { return }
            selectedID = summary?.id
            onSelect?(summary, picked)
        }
        sessions.onSendPrompt = { [weak self] text in self?.onSendPrompt?(text) }

        filesPage.onPresent = { [weak self] page in
            guard let self else { return }
            presentPageAsFormSheet(page, openedAt: nil)
        }

        projectMonitor.start()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(projectsChanged),
            name: .apelinProjectsChanged,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(reloadBackground),
            name: ChatBackground.changed,
            object: nil,
        )
        reloadBackground()
        applyPage()
        Task { await refreshProjects() }
    }

    @objc private func reloadBackground() {
        let old = view.viewWithTag(Self.backgroundTag)
        old?.removeFromSuperview()
        guard case .image = ChatBackground.current, let image = ChatBackgroundView.picture() else { return }
        let backdrop = UIImageView(image: image)
        backdrop.contentMode = .scaleAspectFill
        backdrop.alpha = CGFloat(ChatBackground.opacity) * 0.85
        backdrop.isAccessibilityElement = false
        backdrop.tag = Self.backgroundTag
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.frame = view.bounds
        view.insertSubview(backdrop, at: 0)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // The pages carry their own headers; a bar above them would repeat
        // the workspace's name the workspaces page already shows.
        navigationController?.setNavigationBarHidden(true, animated: animated)
        // The navigation controller's own ground would be a second, opaque
        // layer over the glass at the edges.
        navigationController?.view.backgroundColor = .clear
    }

    /// Shows the page. A file list and a conversation list both go stale
    /// behind the reader's back, so the one arriving reads its source again.
    private func applyPage() {
        tabs.selectedSegmentIndex = page.rawValue
        let shown: UIViewController = switch page {
        case .workspaces: workspacesPage
        case .sessions: sessions
        case .files: filesPage
        }
        for child in [workspacesPage as UIViewController, sessions, filesPage] {
            child.view.isHidden = child !== shown
        }
        refreshActivityViews()
        if page == .files { filesPage.reload() }
        if page == .workspaces {
            refreshWorkspaces()
        }
    }

    @objc dynamic func refreshActivityViews() {
        guard isViewLoaded else { return }
        sessions.refreshActivityRows()
        workspacesPage.refreshActivityRows()
    }

    // MARK: - What the root asks for

    /// Shows `summary`'s workspace with that conversation picked, and nothing
    /// else: the page belongs to the root, whose `open(_:picked:)` calls this
    /// and then puts the same conversation on it. Nothing else calls this,
    /// so a highlight never moves without a page and a page never without a
    /// highlight (`Scripts/check-chat-pairing.py`).
    ///
    /// One already picked, in the workspace already open, leaves its row
    /// alone — the reader's search stays, and the row is not rebuilt and
    /// scrolled under the tap that picked it — but the conversations are still
    /// the page, since that is where the page went.
    func highlight(_ summary: ChatSummary) {
        pendingPick = PendingWorkspacePick()
        page = .sessions
        guard selectedID != summary.id || project?.name != summary.projectName else { return }
        if project?.name != summary.projectName {
            project = summary.projectName.map { name in
                projects.first { $0.name == name } ?? ProjectSummary(name: name, kind: .workspace)
            }
        }
        selectedID = summary.id
        sessions.select(summary)
    }

    /// The conversation the sidebar highlights, which `open(_:picked:)` keeps
    /// the same as the one on the page: nil when none is picked or the picked
    /// one has gone from the runtime.
    var selectedChat: ChatSummary? {
        selectedID.flatMap { runtime.summary($0) }
    }

    /// The conversation the sidebar had is gone from the runtime — deleted
    /// here, or taken with its project's folder while the page showed it: the
    /// highlight, and with it the page (`open(_:picked:)` through `onSelect`),
    /// leaves for the newest one the workspace still has, and for none when
    /// it has none. A delete does not put a row back into the list it was just
    /// taken out of, so no empty conversation is made here.
    func recovered(from id: UUID) {
        chatSelection.forget(id, projectName: project?.name, projectID: project?.projectID)
        guard selectedID == id else { return }
        let next = SidebarOrder.newest(sessions.summaries.filter { $0.id != id })
        selectedID = next?.id
        if let next { sessions.select(next) }
        onSelect?(next, false)
    }

    func refresh() {
        sessions.refresh()
        refreshWorkspaces()
        if page == .files { filesPage.reload() }
    }

    /// 一批运行事件只刷新一次可见列表；其他项目的正文不重建当前页。
    func refreshEvents(_ changes: [UUID: CoalescedChatRefresh<UUID>.Change]) {
        var currentSummaryChanged = false
        var anySummaryChanged = false
        var currentFilesChanged = false
        for (id, change) in changes {
            guard let summary = runtime.records[id]?.summary else { continue }
            anySummaryChanged = anySummaryChanged || change.summaryChanged
            if summary.projectName == project?.name {
                currentSummaryChanged = currentSummaryChanged || change.summaryChanged
                currentFilesChanged = currentFilesChanged || change.filesMayHaveChanged
            }
        }
        if currentSummaryChanged { sessions.refresh() }
        if anySummaryChanged, page == .workspaces {
            refreshWorkspaces()
        }
        if currentFilesChanged, page == .files { filesPage.reload() }
    }

    /// An empty conversation at the top of today, picked and shown: the
    /// workspace's untouched one if it has one, so empty rows never pile up.
    func startNewChat(picked: Bool = true) {
        let chat = runtime.newChat(project: project?.name, preferring: selectedID)
        selectedID = chat.id
        sessions.refresh()
        sessions.select(chat)
        page = .sessions
        onSelect?(chat, picked)
    }

    /// 插件请求经主应用聊天控制器发送时，按明确的项目 ID 创建新会话。
    func startNewChat(projectID: String, picked: Bool = true) async -> Bool {
        await refreshProjects()
        let destination: ProjectSummary?
        if projectID == "__general__" {
            destination = nil
        } else if let match = projects.first(where: { $0.name == projectID || $0.projectID == projectID }) {
            destination = match
        } else {
            return false
        }
        project = destination
        startNewChat(picked: picked)
        return true
    }

    func delete(_ id: UUID, from origin: ChatDeletion.Origin, presenter: UIViewController? = nil) {
        sessions.delete(id, from: origin, presenter: presenter ?? self) { [weak self] in
            self?.recovered(from: id)
        }
    }

    /// Opens a workspace just made on a new conversation, which sends
    /// `firstPrompt` when there is one.
    func openCreatedProject(_ project: ProjectSummary, firstPrompt: String? = nil) {
        projects.removeAll { $0.name == project.name }
        projects.append(project)
        self.project = project
        startNewChat()
        if let firstPrompt { onSendPrompt?(firstPrompt) }
    }

    // MARK: - The workspaces

    private var pendingPick = PendingWorkspacePick()

    /// 只由启动恢复消费，深链和上次打开中断的保护先处理。
    func takeLaunchPick() -> PendingWorkspacePick.Resolution {
        let current = projects.first { $0.name == project?.name }
        let resolution = pendingPick.take(
            ready: hasLoadedProjects && runtime.isLoaded,
            name: current?.name,
            projectID: current?.projectID,
        )
        if resolution == .unavailable {
            project = nil
            page = .workspaces
        }
        return resolution
    }

    /// 删除通知不是点选普通聊天。加载中只清除当前项目，保留原点选供恢复时校验。
    private func leaveDeletedWorkspace() {
        if runtime.isLoaded {
            switchWorkspace(to: nil)
        } else {
            project = nil
        }
    }

    private func switchWorkspace(to summary: ProjectSummary?) {
        // 先判断就绪状态，点回原项目也必须覆盖上一次点选。不能把未加载的 nil 交给抽屉。
        guard runtime.isLoaded else {
            pendingPick.record(name: summary?.name, projectID: summary?.projectID)
            project = summary
            return
        }
        pendingPick = PendingWorkspacePick()
        guard summary?.name != project?.name || selectedID == nil else { return }
        project = summary
        // 优先恢复这个工作区最后打开的会话，只有记忆失效才取最近交互项。
        let next = preferredChat
        selectedID = next?.id
        if let next { sessions.select(next) }
        onSelect?(next, false)
    }

    @objc private func projectsChanged() {
        Task { await refreshProjects() }
    }

    private func openSidebarPlugins() {
        let sidebarPanels = PluginStore.shared.installedPlugins().filter { record in
            record.enabled && record.manifest.ui != nil && (record.manifest.ui?.showsInSidebar == true)
        }
        let dynamicItems = LurosPluginUISlotManager.shared.snapshot.sidebarItems
        if sidebarPanels.isEmpty && dynamicItems.isEmpty {
            presentPageAsFormSheet(PluginsController())
            return
        }
        let sheet = UIAlertController(
            title: String(localized: "Plugins"),
            message: nil,
            preferredStyle: .actionSheet
        )
        for record in sidebarPanels {
            sheet.addAction(UIAlertAction(title: record.manifest.localizedName(), style: .default) { [weak self] _ in
                guard let self else { return }
                LurosPluginWebPanelController.present(record: record, from: self) { prompt in
                    NotificationCenter.default.post(name: .apelinOpenPluginCreatorPrompt, object: prompt)
                }
            })
        }
        for item in dynamicItems {
            let label = (item.subtitle?.isEmpty == false) ? "\(item.title) — \(item.subtitle!)" : item.title
            sheet.addAction(UIAlertAction(title: label, style: .default) { [weak self] _ in
                Task { @MainActor in
                    await LurosPluginUISlotManager.shared.performSlotAction(
                        pluginID: item.pluginID,
                        surface: "sidebar",
                        targetID: item.itemID,
                        from: self
                    )
                }
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Manage Plugins"), style: .default) { [weak self] _ in
            self?.presentPageAsFormSheet(PluginsController())
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        sheet.popoverPresentationController?.sourceView = pluginsRow
        present(sheet, animated: true)
    }

    private func refreshProjects() async {
        do {
            let previousProjects = projects
            let previousProject = project
            projects = try await ProjectSummary.load()
            // A project whose folder went takes its conversations, and the
            // sidebar leaves it for General Chat, as Delete in All Projects
            // does.
            let deleted = await runtime.forgetDeletedProjects()
            for name in deleted {
                let identity = previousProjects.first(where: { $0.name == name })?.projectID
                    ?? (previousProject?.name == name ? previousProject?.projectID : nil)
                chatSelection.removeProject(named: name, projectID: identity)
            }
            if let name = project?.name, deleted.contains(name) {
                leaveDeletedWorkspace()
            } else if let name = project?.name, let resolved = projects.first(where: { $0.name == name }),
                      resolved != project
            {
                project = resolved
            } else if let name = UserDefaults.standard.string(forKey: "chat.selectedProject"),
                      let saved = projects.first(where: { $0.name == name }), project == nil
            {
                project = saved
            }
            let firstLoad = !hasLoadedProjects
            hasLoadedProjects = true
            refreshWorkspaces()
            filesPage.update(project: project)
            if firstLoad { onProjectsLoaded?() }
        } catch {
            if !hasLoadedProjects { workspacesPage.showProjectsUnavailable() }
            presentNotice(title: "Projects Unavailable", message: error.readableMessage)
        }
    }

    private func openNewProject() {
        let page = NewProjectController()
        page.onCreate = { [weak self] project, firstPrompt in
            self?.openCreatedProject(project, firstPrompt: firstPrompt)
        }
        presentPageAsFormSheet(page)
    }

    private func confirmDeleteWorkspace(_ summary: ProjectSummary) {
        presentConfirmation(
            title: "Delete Workspace?",
            message: "“\(summary.displayTitle)” and every conversation in it will be deleted. This cannot be undone.",
            confirmTitle: "Delete",
            destructive: true,
        ) { [weak self] in
            guard let self else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await runtime.deleteProject(summary.name)
                    chatSelection.removeProject(named: summary.name, projectID: summary.projectID)
                    projects.removeAll { $0.name == summary.name }
                    if project?.name == summary.name { leaveDeletedWorkspace() }
                    refreshWorkspaces()
                    NotificationCenter.default.post(name: .apelinProjectsChanged, object: nil)
                } catch {
                    presentNotice(title: "Unable to Delete Workspace", message: error.readableMessage)
                }
            }
        }
    }
}
