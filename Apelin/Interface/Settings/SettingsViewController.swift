import ApelinCore
import ApelinProtocol
import Then
import UIKit

/// Settings groups agent preferences, the development environment, Git and About.
/// Only Memories shows a count, refreshed whenever Settings appears.
/// The `…` in the bar opens onboarding again or a new GitHub issue.
final class SettingsViewController: TableController {
    private enum Section: Hashable, CaseIterable {
        case chat
        case agent
        case environment
        case other
        case about

        var slotKey: String {
            switch self {
            case .chat: "chat"
            case .agent: "agent"
            case .environment: "environment"
            case .other: "other"
            case .about: "about"
            }
        }
    }

    private enum Row: Hashable {
        case preferences
        case modelProviders
        case defaultModels
        case permissionMode
        /// Settings ▸ Agent ▸ Prompt Injection: the text before every prompt.
        case promptInjection
        case mcpServers

        /// 设置 ▸ Agent ▸ 自动助手：测速、自动测速间隔与排除列表。
        case autoAssistant
        /// 设置 ▸ Agent ▸ 用量统计：模型 token 用量的汇总与明细。
        case usageStats

        /// 设置 ▸ Agent ▸ 自动签到：每天第一次打开 App 时领取各平台的签到积分。
        case checkIn

        case memories
        case skills
        case toolchain
        case sdks
        case android
        case developmentTools
        /// Settings ▸ Apps: the apps under the bootstrap's `Applications`.
        case apps
        case templates
        /// 设置 ▸ 存储：本应用在数据目录里存了什么，以及清理。
        case storage
        /// Settings ▸ Plugins: both ClawBot channels.
        case clawBot
        /// 固定上游插件管理入口。
        case lurosPlugins
        case foregroundBackground
        case petHUD
        case git
        case about
        case pluginRow(pluginID: String, mutationID: String)

        var slotKey: String? {
            switch self {
            case .preferences: "preferences"
            case .modelProviders: "modelProviders"
            case .defaultModels: "defaultModels"
            case .permissionMode: "permissionMode"
            case .promptInjection: "promptInjection"
            case .mcpServers: "mcpServers"
            case .autoAssistant: "autoAssistant"
            case .usageStats: "usageStats"
            case .checkIn: "checkIn"
            case .memories: "memories"
            case .skills: "skills"
            case .lurosPlugins: "plugins"
            case .toolchain: "toolchain"
            case .sdks: "sdks"
            case .android: "android"
            case .developmentTools: "developmentTools"
            case .apps: "apps"
            case .templates: "templates"
            case .storage: "storage"
            case .clawBot: "clawBot"
            case .foregroundBackground: "foregroundBackground"
            case .petHUD: "desktopPet"
            case .git: "git"
            case .about: "about"
            case .pluginRow: nil
            }
        }
    }

    private struct RowContent: Equatable {
        let row: Row
        let titleOverride: String?
        let detail: String?
        let symbol: String?
        let toggleValue: Bool?
    }

    private lazy var dataSource = TableDataSource<Section, Row, RowContent>(
        tableView: tableView,
        identifier: { $0.row },
    ) { [weak self] table, _, row in
        self?.cell(in: table, content: row)
    }

    @objc private dynamic func updateRows() {
        dataSource.headerTitle = { [weak self] in self?.header(for: $0) }
        dataSource.footerTitle = { [weak self] in self?.footer(for: $0) }
        let mutations = LurosPluginUISlotManager.shared.snapshot.settingsMutations
        var overridesByTarget: [String: PluginSettingsSlotMutation] = [:]
        var additionsByKey: [String: PluginSettingsSlotMutation] = [:]
        for mut in mutations {
            if mut.operation == "override", let target = mut.targetRow {
                overridesByTarget[target.lowercased()] = mut
            } else if mut.operation == "add" {
                additionsByKey["\(mut.pluginID)::\(mut.mutationID)"] = mut
            }
        }
        dataSource.update(Section.allCases.map { section in
            (section, rows(in: section).map { row in
                if case let .pluginRow(pluginID, mutationID) = row,
                   let mut = additionsByKey["\(pluginID)::\(mutationID)"]
                {
                    return RowContent(row: row, titleOverride: mut.title, detail: mut.detail,
                                      symbol: mut.symbol, toggleValue: mut.toggleValue)
                }
                let detail: String? = switch row {
                case .defaultModels: Preferences.DefaultModels.summary
                case .permissionMode: AgentPermissions.title(for: AgentPermissions.mode)
                case .promptInjection: Preferences.PromptInjection.enabled
                    ? String(localized: "On")
                    : String(localized: "Off")
                case .checkIn: CheckInStore.shared.automaticEnabled
                    ? String(localized: "On")
                    : String(localized: "Off")
                case .mcpServers: Preferences.MCPServers.snapshot.servers.items.filter(\.enabled).count.formatted()
                case .petHUD: LPLoadEnabled() ? "已开启" : "已关闭"
                case .memories: memorySummary
                case .lurosPlugins: pluginSummary
                default: nil
                }
                let overrideMut = row.slotKey.flatMap { overridesByTarget[$0.lowercased()] }
                return RowContent(row: row, titleOverride: overrideMut?.title,
                                  detail: overrideMut?.detail ?? detail, symbol: overrideMut?.symbol, toggleValue: nil)
            })
        }, reconfigure: true)
    }

    @objc private dynamic var memorySummary: String?
    private var loader: Task<Void, Never>?
    /// 新版插件的启用数量，不读取旧插件记录或授权。
    private var pluginSummary: String? {
        let enabledCount = PluginStore.shared.installedPlugins().filter(\.enabled).count
        return enabledCount > 0 ? enabledCount.formatted() : nil
    }

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Settings")
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis"),
            menu: UIMenu(children: [
                UIDeferredMenuElement.uncached { [weak self] completion in
                    let base: [UIMenuElement] = [
                        UIAction(
                            title: String(localized: "Open Onboarding"),
                            image: UIImage(systemName: "hand.wave"),
                        ) { [weak self] _ in self?.openOnboarding() },
                        UIAction(
                            title: String(localized: "Report a Problem"),
                            image: UIImage(systemName: "exclamationmark.bubble"),
                        ) { _ in Self.reportProblem() },
                    ]
                    let merged = LurosPluginUISlotManager.shared.applyMenuMutations(
                        slot: "settings.more", to: base, from: self
                    )
                    completion(merged)
                },
            ]),
        ).then { $0.accessibilityLabel = String(localized: "More") }
        updateRows()
        NotificationCenter.default.addObserver(self, selector: #selector(updateRows), name: .apelinPluginUISlotsDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateRows), name: .apelinPluginsDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateRows), name: .checkInChanged, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        dataSource.beginLoad()
        updateRows()
        loadMemorySummary()
    }

    private func rows(in section: Section) -> [Row] {
        let base: [Row] = switch section {
        case .chat: [.preferences]
        case .agent: [.modelProviders, .defaultModels, .permissionMode, .promptInjection, .mcpServers, .autoAssistant, .usageStats, .checkIn, .memories, .skills, .lurosPlugins]
        case .environment: [.toolchain, .sdks, .android, .developmentTools, .apps, .templates]
        case .other: [.storage, .git, .clawBot, .foregroundBackground, .petHUD]
        case .about: [.about]
        }
        let mutations = LurosPluginUISlotManager.shared.snapshot.settingsMutations
        let hiddenKeys = Set(
            mutations
                .filter { $0.operation == "hide" }
                .compactMap { $0.targetRow?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
        var filtered = base.filter { row in
            guard let key = row.slotKey?.lowercased() else { return true }
            return !hiddenKeys.contains(key)
        }
        let additions = mutations.filter {
            $0.operation == "add" && $0.section?.lowercased() == section.slotKey
        }
        for add in additions {
            filtered.append(.pluginRow(pluginID: add.pluginID, mutationID: add.mutationID))
        }
        return filtered
    }

    @objc private dynamic func loadMemorySummary() {
        loader?.cancel()
        let store = MemoryStore(root: DataFolder.app.root)
        loader = Task { [weak self] in
            let count = await Task.detached { try? store.read().records.count }.value
            guard !Task.isCancelled, let self else { return }
            memorySummary = count?.formatted()
            updateRows()
        }
    }

    private func header(for section: Section) -> String? {
        switch section {
        // The section's one row names itself; the list at the top needs no
        // heading over a single word.
        case .chat: nil
        case .agent: String(localized: "Agent")
        case .environment: String(localized: "Environment")
        case .other: String(localized: "Other", table: "Settings")
        case .about: nil
        }
    }

    private func footer(for section: Section) -> String? {
        switch section {
        case .chat: nil
        case .agent: nil
        case .environment: nil
        case .other: nil
        case .about: nil
        }
    }

    private func cell(in tableView: UITableView, content value: RowContent) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "setting")
            ?? UITableViewCell(style: .value1, reuseIdentifier: "setting")
        var content = UIListContentConfiguration.valueCell()
        content.secondaryText = value.detail
        cell.accessoryView = nil
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
        if case let .pluginRow(pluginID, mutationID) = value.row {
            content.text = value.titleOverride ?? mutationID
            content.image = PluginSafeSymbol.image(
                named: value.symbol,
                configuration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
            )
            content.imageProperties.tintColor = .tintColor
            if let toggleValue = value.toggleValue {
                let toggle = UISwitch()
                toggle.isOn = toggleValue
                toggle.accessibilityLabel = content.text
                toggle.addAction(UIAction { [weak self, weak toggle] _ in
                    guard let toggle else { return }
                    let isOn = toggle.isOn
                    Task { @MainActor in
                        await LurosPluginUISlotManager.shared.performSlotAction(
                            pluginID: pluginID,
                            surface: "settingsToggle",
                            targetID: mutationID,
                            payload: .object(["value": .bool(isOn)]),
                            from: self
                        )
                    }
                }, for: .valueChanged)
                cell.accessoryView = toggle
                cell.accessoryType = .none
                cell.selectionStyle = .none
            }
            cell.contentConfiguration = content
            return cell
        }
        switch value.row {
        case .preferences:
            content.text = String(localized: "Preferences")
            content.leadingGlyph(.preferences)
        case .modelProviders:
            content.text = String(localized: "Model Providers")
            content.leadingGlyph(.modelProviders)
        case .defaultModels:
            content.text = String(localized: "Default Models")
            content.leadingGlyph(.defaultModels)
        case .permissionMode:
            content.text = String(localized: "Permission Mode")
            content.leadingGlyph(.permissionMode)
        case .promptInjection:
            content.text = String(localized: "Prompt Injection")
            content.leadingGlyph(.promptInjection)
        case .mcpServers:
            content.text = "MCP 服务器"
            content.leadingGlyph(.mcpServers)
        case .autoAssistant:
            content.text = String(localized: "Auto Assistant")
            content.leadingGlyph(.autoAssistant)
        case .usageStats:
            content.text = String(localized: "用量统计")
            content.leadingGlyph(.usageStats)
        case .checkIn:
            content.text = String(localized: "Check In")
            content.leadingGlyph(.checkIn)
        case .memories:
            content.text = String(localized: "Memories")
            content.leadingGlyph(.memories)
        case .skills:
            content.text = String(localized: "Skills")
            content.leadingGlyph(.skills)
        case .toolchain:
            content.text = String(localized: "Toolchains")
            content.leadingGlyph(.toolchains)
        case .sdks:
            content.text = String(localized: "SDKs")
            content.leadingGlyph(.sdks)
        case .android:
            content.text = String(localized: "Android")
            content.leadingGlyph(.android)
        case .developmentTools:
            content.text = String(localized: "Third-Party Tools")
            content.leadingGlyph(.developmentTools)
        case .apps:
            content.text = String(localized: "Apps")
            content.leadingGlyph(.apps)
        case .templates:
            content.text = String(localized: "Templates")
            content.leadingGlyph(.templates)
        case .storage:
            content.text = String(localized: "Storage")
            content.leadingGlyph(.storage)
        case .foregroundBackground:
            content.text = "后台运行"
            content.leadingGlyph(.background)
        case .petHUD:
            content.text = String(localized: "桌宠", table: "PetHUD")
            content.leadingGlyph(.petHUD)
        case .lurosPlugins:
            content.text = String(localized: "Plugins")
            content.leadingGlyph(.plugins)
        case .clawBot:
            content.text = String(localized: "ClawBot")
            content.leadingGlyph(.channel)
        case .git:
            content.text = String(localized: "Git")
            content.leadingGlyph(.git)
        case .about:
            content.text = String(localized: "About")
            content.leadingGlyph(.info)
        case .pluginRow: break
        }
        if let title = value.titleOverride { content.text = title }
        if let symbol = value.symbol { content.image = PluginSafeSymbol.image(named: symbol) }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        dataSource.value(at: indexPath)?.toggleValue == nil
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let content = dataSource.value(at: indexPath) else { return }
        if case let .pluginRow(pluginID, mutationID) = content.row {
            guard content.toggleValue == nil else { return }
            Task { @MainActor in
                await LurosPluginUISlotManager.shared.performSlotAction(
                    pluginID: pluginID,
                    surface: "settings",
                    targetID: mutationID,
                    from: self
                )
            }
            return
        }
        let page: UIViewController
        switch content.row {
        case .preferences: page = ChatPreferencesController()
        case .modelProviders: page = ModelProvidersController()
        case .defaultModels: page = DefaultModelsController()
        case .permissionMode: page = PermissionModeController()
        case .promptInjection: page = PromptInjectionController()
        case .mcpServers: page = MCPServersController()
        case .autoAssistant: page = AutoAssistantController()
        case .usageStats: page = UsageStatsController()
        case .checkIn: page = CheckInController()
        case .memories: page = MemoriesController()
        case .skills: page = SkillsController()
        case .toolchain: page = ToolchainController()
        case .sdks: page = SDKListController()
        case .android: page = AndroidEnvironmentController()
        case .developmentTools: page = DevelopmentToolController()
        case .apps: page = AppsController()
        case .templates: page = TemplatesController()
        case .storage: page = StorageController()
        case .foregroundBackground: page = ForegroundBackgroundController()
        case .petHUD: page = PetHUDSettingsController()
        case .clawBot: page = ChannelController()
        case .lurosPlugins: page = PluginsController()
        case .git: page = GitSettingsController()
        case .about: page = AboutController()
        case .pluginRow: return
        }
        navigationController?.pushViewController(page, animated: true)
    }

    /// Settings as the sidebar's gear opens it, but already at Git, for a
    /// page whose next step is set up there: a package repository, and the
    /// GitHub sign-in it needs. Back leads to the rest of Settings.
    @objc dynamic static func presentGit(from presenter: UIViewController) {
        let settings = SettingsViewController()
        // the Git page's Back is made from the title and back button mode
        // this page sets as it loads
        settings.loadViewIfNeeded()
        presenter.presentPageAsFormSheet(settings, openedAt: GitSettingsController())
    }

    /// Closes Settings and shows the welcome pages from the start.
    @objc private dynamic func openOnboarding() {
        guard let root = view.window?.rootViewController as? RootInterfaceController else { return }
        navigationController?.dismiss(animated: true) { [weak root] in root?.presentWelcome() }
    }

    /// A new issue on Apelin's repository, in the browser.
    @objc private dynamic static func reportProblem() {
        guard let url = URL(string: "https://github.com/owngoal-dev/Apelin/issues/new") else { return }
        UIApplication.shared.open(url)
    }
}

/// Settings ▸ Preferences: app and chat choices, with inline context controls.
final class ChatPreferencesController: TableController {
    private enum Section: Hashable { case chat, context, retention }

    private enum Row: Hashable {
        case appearance
        case motion
        case launch
        case returnKey
        case automaticCompression
        case compressionThreshold
        case thresholdSlider
        case compressionRetention
        case retentionSlider
        case background
    }

    private struct RowContent: Equatable {
        let row: Row
        var detail = ""
        var enabled = true
    }

    private lazy var dataSource = TableDataSource<Section, Row, RowContent>(
        tableView: tableView,
        identifier: { $0.row },
    ) { [weak self] table, _, row in
        self?.cell(in: table, content: row)
    }

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Preferences")
        navigationItem.backButtonDisplayMode = .minimal

        dataSource.headerTitle = { section in
            section == .context ? String(localized: "Context Management") : nil
        }
        dataSource.footerTitle = { section in
            switch section {
            case .chat: nil
            case .context:
                String(localized: "Context compaction starts when usage reaches this percentage, adjustable from 0 to 100%.")
            case .retention:
                String(localized: "How much recent conversation to keep verbatim after compaction. Higher values keep more, adjustable from 10% to 80%.")
            }
        }
        updateRows()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateRows()
    }

    private func updateRows() {
        let enabled = Preferences.automaticCompression
        dataSource.update([(.chat, [
            RowContent(row: .appearance, detail: Preferences.appearance.title),
            RowContent(row: .motion, detail: ChatMotion.summary),
            RowContent(row: .launch, detail: Preferences.launch.title),
            RowContent(
                row: .returnKey,
                detail: ComposerBehavior.useConfirmationOnSend
                    ? String(localized: "New Line")
                    : String(localized: "Send"),
            ),
            RowContent(row: .background, detail: Self.backgroundSummary),
        ]),
            (.context, [
                RowContent(row: .automaticCompression, enabled: enabled),
                RowContent(row: .compressionThreshold, detail: Preferences.percentText(Preferences.compressionThreshold)),
                RowContent(row: .thresholdSlider, enabled: enabled),
            ]),
            (.retention, [
                RowContent(row: .compressionRetention, detail: Preferences.percentText(Preferences.compressionRetention)),
                RowContent(row: .retentionSlider),
            ]),
        ], animatingDifferences: false)
    }

    private func cell(in tableView: UITableView, content value: RowContent) -> UITableViewCell {
        switch value.row {
        case .automaticCompression:
            let cell = UITableViewCell()
            let title = String(localized: "Automatic Compaction")
            var content = cell.defaultContentConfiguration()
            content.text = title
            content.leadingGlyph(.compression)
            cell.contentConfiguration = content
            cell.selectionStyle = .none
            let toggle = UISwitch()
            toggle.isOn = value.enabled
            toggle.accessibilityLabel = title
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                guard let toggle else { return }
                Preferences.automaticCompression = toggle.isOn
                self?.updateRows()
            }, for: .valueChanged)
            cell.accessoryView = toggle
            return cell
        case .thresholdSlider, .retentionSlider:
            let threshold = value.row == .thresholdSlider
            let cell = tableView.dequeueReusableCell(withIdentifier: "compression-slider") as? CompressionSliderCell
                ?? CompressionSliderCell(style: .default, reuseIdentifier: "compression-slider")
            cell.configure(
                title: threshold ? String(localized: "Compression Trigger Threshold") : String(localized: "Compression Retention Ratio"),
                range: threshold ? Preferences.compressionThresholdRange : Preferences.compressionRetentionRange,
                fraction: threshold ? Preferences.compressionThreshold : Preferences.compressionRetention,
                enabled: value.enabled,
            ) { [weak self] fraction in
                if threshold { Preferences.compressionThreshold = fraction }
                else { Preferences.compressionRetention = fraction }
                self?.updateRows()
            }
            return cell
        default:
            break
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: "chat-preference")
            ?? UITableViewCell(style: .value1, reuseIdentifier: "chat-preference")
        var content = UIListContentConfiguration.valueCell()
        content.secondaryText = value.detail
        switch value.row {
        case .appearance:
            content.text = String(localized: "Appearance")
            content.leadingGlyph(.appearance)
        case .motion:
            content.text = ChatMotion.Effect.master.title
            content.image = UIImage(systemName: "sparkles")
        case .launch:
            content.text = String(localized: "On Launch")
            content.leadingGlyph(.launch)
        case .returnKey:
            content.text = String(localized: "Return Key")
            content.leadingGlyph(.returnKey)
        case .compressionThreshold, .compressionRetention:
            content.text = value.row == .compressionThreshold ? String(localized: "Compression Trigger Threshold") : String(localized: "Compression Retention Ratio")
            content.leadingGlyph(.compression)
        case .automaticCompression, .thresholdSlider, .retentionSlider:
            break
        case .background:
            content.text = String(localized: "Theme")
            content.leadingGlyph(.theme)
        }
        cell.contentConfiguration = content
        let labelOnly = value.row == .compressionThreshold || value.row == .compressionRetention
        cell.accessoryType = labelOnly ? .none : .disclosureIndicator
        cell.selectionStyle = labelOnly ? .none : .default
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath)?.row else { return }
        switch row {
        case .motion:
            push(ChatMotionController())
        case .appearance:
            let choices = Preferences.Appearance.allCases
            push(
                SettingChoiceController(
                    title: String(localized: "Appearance"),
                    options: choices.map(\.title),
                    selected: choices.firstIndex(of: Preferences.appearance) ?? 0,
                ) { index in
                    AppAppearance.set(choices[index])
                },
            )
        case .launch:
            let launches = Preferences.Launch.allCases
            push(
                SettingChoiceController(
                    title: String(localized: "On Launch"),
                    options: launches.map(\.title),
                    selected: launches.firstIndex(of: Preferences.launch) ?? 0,
                ) { index in
                    Preferences.launch = launches[index]
                },
            )
        case .returnKey:
            push(
                SettingChoiceController(
                    title: String(localized: "Return Key"),
                    options: [String(localized: "Send"), String(localized: "New Line")],
                    selected: ComposerBehavior.useConfirmationOnSend ? 1 : 0,
                ) { index in ComposerBehavior.useConfirmationOnSend = index == 1 },
            )
        case .automaticCompression, .compressionThreshold, .thresholdSlider, .compressionRetention, .retentionSlider:
            break
        case .background:
            push(ChatBackgroundController())
        }
    }

    /// 背景行显示聊天画在什么上面。
    private static var backgroundSummary: String {
        switch ChatBackground.current {
        case .none: String(localized: "None")
        case let .paper(paper): paper.title
        case .image: String(localized: "Your Own Image")
        }
    }

    private func push(_ page: UIViewController) {
        navigationController?.pushViewController(page, animated: true)
    }
}

/// A handful of answers with the one in use ticked. The page stays open after
/// a tap, as Permission Mode does, so the reader sees what they picked before
/// going back.
final class SettingChoiceController: TableController {
    private enum Section: Hashable { case options }

    private struct Row: Equatable {
        let index: Int
        let title: String
        let selected: Bool
    }

    private let titles: [String]
    private let choose: (Int) -> Void
    private var selected: Int

    private lazy var dataSource = TableDataSource<Section, Int, Row>(
        tableView: tableView,
        identifier: { $0.index },
    ) { [weak self] table, _, row in
        self?.cell(in: table, row: row)
    }

    init(title: String, options: [String], selected: Int, choose: @escaping (Int) -> Void) {
        titles = options
        self.selected = selected
        self.choose = choose
        super.init(style: .insetGrouped)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(title:options:selected:choose:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.backButtonDisplayMode = .minimal
        updateRows()
    }

    private func updateRows() {
        dataSource.update([(.options, titles.enumerated().map { index, title in
            Row(index: index, title: title, selected: index == selected)
        })], reconfigure: true)
    }

    private func cell(in tableView: UITableView, row: Row) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "setting-choice")
            ?? UITableViewCell(style: .default, reuseIdentifier: "setting-choice")
        var content = cell.defaultContentConfiguration()
        content.text = row.title
        cell.contentConfiguration = content
        cell.accessoryType = row.selected ? .checkmark : .none
        cell.accessibilityTraits = row.selected ? [.button, .selected] : [.button]
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath), row.index != selected else { return }
        selected = row.index
        choose(row.index)
        updateRows()
    }
}

private final class CompressionSliderCell: UITableViewCell {
    private let slider = CompressionSlider()
    private var onChange: ((Double) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        slider.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(slider)
        let margins = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            slider.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            slider.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            slider.topAnchor.constraint(equalTo: margins.topAnchor),
            slider.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
        ])
        slider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func configure(title: String, range: ClosedRange<Double>, fraction: Double, enabled: Bool,
                   onChange: @escaping (Double) -> Void) {
        self.onChange = onChange
        slider.minimumValue = Float(range.lowerBound * 20)
        slider.maximumValue = Float(range.upperBound * 20)
        slider.value = Float(fraction * 20)
        slider.isEnabled = enabled
        slider.accessibilityLabel = title
        slider.accessibilityValue = Preferences.percentText(fraction)
    }

    @objc dynamic private func sliderChanged() {
        slider.value = slider.value.rounded()
        let fraction = Double(slider.value) / 20
        slider.accessibilityValue = Preferences.percentText(fraction)
        onChange?(fraction)
    }
}

private final class CompressionSlider: UISlider {
    override func accessibilityIncrement() { adjust(by: 1) }
    override func accessibilityDecrement() { adjust(by: -1) }

    @objc(apelin_adjustCompressionSliderBy:) dynamic private func adjust(by step: Float) {
        guard isEnabled else { return }
        value = min(max(value + step, minimumValue), maximumValue)
        sendActions(for: .valueChanged)
    }
}
