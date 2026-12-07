import UIKit
import UniformTypeIdentifiers

/// 布局对齐 Luros 93341227：同页运行状态、已安装与在线商店；授权仍走固定字节审核。
@MainActor
final class PluginManagerController: TableController {
    private enum Section { case runtime, installed, store }
    private var records: [InstalledPlugin] = []
    private var statuses: [PluginHostStatus] = []
    private var items: [PluginCatalogItem] = []
    private var warnings: [String] = []
    private var catalogWarnings: [String] = []
    @objc private dynamic var hint = "正在读取插件目录"
    @objc private dynamic var catalogHint = "尚未读取在线商店"
    @objc private dynamic var busy = false
    @objc private dynamic var current = false
    @objc private dynamic var statusesCurrent = false
    @objc private dynamic var catalogFresh = false
    private var operation: Task<Void, Never>?
    private var observer: Task<Void, Never>?
    private var catalogOperation: Task<Void, Never>?
    private var catalogLoading = false
    private var installingItemID: String?

    init() { super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用插件管理入口") }
    deinit { operation?.cancel(); observer?.cancel(); catalogOperation?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        APPluginNativeSetProtectedRoot(view, true)
        title = String(localized: "Plugins")
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: buildBarMenu())
        navigationItem.rightBarButtonItem?.accessibilityLabel = String(localized: "Plugin Actions")
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self] _ in self?.reloadPlugins(fetchStore: true) }, for: .valueChanged)
        tableView.refreshControl = refresh
        NotificationCenter.default.addObserver(self, selector: #selector(handleExternalChange), name: .apelinPluginUIChanged, object: nil)
        reloadPlugins(fetchStore: true)
    }
    @objc private func handleExternalChange() {
        if !busy { reloadPlugins(fetchStore: false) }
    }
    private func createWithAgent() {
        guard !busy else { return }
        let prompt = String(localized: "Please help me create a new Luros JS plugin using the luros-create-plugin skill. Ask me what capability I want it to add, then write manifest.json, backend.js, and optional ui/index.html, enable it, reload it, and verify its logs.")
        _ = PluginCreatorPresentation.openDraft?(self, prompt)
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !busy { reloadPlugins(fetchStore: false) }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        observer?.cancel()
        observer = Task { [weak self] in
            while !Task.isCancelled {
                if self?.busy == false { await self?.readHostStatus() }
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        observer?.cancel(); observer = nil
        if isMovingFromParent || navigationController?.isBeingDismissed == true {
            operation?.cancel(); catalogOperation?.cancel()
        }
    }

    @objc private dynamic func buildBarMenu() -> UIMenu {
        UIMenu(children: [
            UIAction(title: String(localized: "Create Plugin with Agent"), image: UIImage(systemName: "sparkles")) { [weak self] _ in self?.createWithAgent() },
            UIAction(title: String(localized: "Import Plugin ZIP"), image: UIImage(systemName: "square.and.arrow.down")) { [weak self] _ in self?.pickDirectory() },
            UIAction(title: String(localized: "Plugin Sources"), image: UIImage(systemName: "globe")) { [weak self] _ in
                guard let self else { return }
                openPage(PluginSourcesController { [weak self] in self?.reloadPlugins(fetchStore: true) })
            },
            UIAction(title: String(localized: "View Runtime Logs"), image: UIImage(systemName: "doc.text.magnifyingglass")) { [weak self] _ in self?.openPage(PluginLogsController(pluginID: nil)) },
            UIAction(title: String(localized: "Refresh Store"), image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in self?.reloadPlugins(fetchStore: true) },
        ])
    }
    @objc private dynamic func openPage(_ page: UIViewController) {
        guard !busy else { return }
        navigationController?.pushViewController(page, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    @objc(apelin_updatePluginManagerBusy:) private dynamic func setBusy(_ value: Bool) {
        busy = value
        navigationItem.rightBarButtonItem?.isEnabled = !value
        tableView.reloadData()
    }
    @objc private dynamic func reloadPlugins(fetchStore: Bool, result: String? = nil) {
        guard !busy else { return }
        current = false
        statusesCurrent = false
        if fetchStore { reloadCatalog() }
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil; self?.tableView.refreshControl?.endRefreshing() }
            do {
                let catalog = try await PluginManagementService.listing()
                try Task.checkCancellation()
                guard let self else { return }
                records = catalog.records
                warnings = catalog.warnings
                current = true
                if !warnings.isEmpty { presentNotice(title: "Plugin Error", message: warnings.joined(separator: "\n")) }
                hint = result ?? ""
            } catch is CancellationError {
                self?.hint = "读取已取消，请重新读取"
            } catch {
                self?.presentNotice(title: "Plugin Error", message: error.localizedDescription)
            }
            guard !Task.isCancelled else { return }
            await self?.readHostStatus()
        }
    }
    private func readHostStatus() async {
        let values = await PluginSupervisor.shared.status()
        guard !Task.isCancelled else { return }
        let changed = !statusesCurrent || values.map { "\($0.identifier)\n\($0.phase)\n\($0.message)" } != statuses.map { "\($0.identifier)\n\($0.phase)\n\($0.message)" }
        statuses = values
        statusesCurrent = true
        if changed { tableView.reloadData() }
    }
    @objc(apelin_reloadPluginCatalog) private dynamic func reloadCatalog() {
        guard !catalogLoading else { return }
        catalogLoading = true
        catalogFresh = false
        catalogWarnings = []
        catalogOperation = Task { [weak self] in
            defer { self?.catalogOperation = nil }
            await self?.fetchCatalog()
        }
    }
    private func fetchCatalog() async {
        defer { catalogLoading = false; tableView.reloadData() }
        catalogHint = "正在读取在线商店；旧条目仅供查看"
        tableView.reloadData()
        do {
            let sources = try await PluginStoreService.sources()
            let listing = try await PluginCatalogService.fetch(sources.sources)
            try Task.checkCancellation()
            catalogWarnings = sources.warnings + listing.warnings
            // 包括部分源失败：不以不完整网络结果覆盖旧列表，不放行旧下载目标。
            guard catalogWarnings.isEmpty else {
                catalogHint = catalogWarnings.joined(separator: "\n")
                if !items.isEmpty { presentNotice(title: "Store Unavailable", message: catalogHint) }
                return
            }
            items = listing.items
            catalogFresh = true
            catalogHint = "已读取 \(items.count) 个在线条目；点击下载后审核固定字节，安装与更新均不授权、不启动。"
        } catch is CancellationError {
            catalogHint = "商店读取已取消，旧条目仅供查看"
        } catch {
            catalogWarnings = [error.localizedDescription]
            if !items.isEmpty { presentNotice(title: "Store Unavailable", message: error.localizedDescription) }
        }
    }

    private var visibleRecords: [InstalledPlugin] { records }
    private var visibleItems: [PluginCatalogItem] { items }
    private var sections: [Section] { [.runtime, .installed, .store] }
    private func statusText(_ record: InstalledPlugin) -> String {
        guard record.enabled else { return String(localized: "Disabled") }
        guard let value = statuses.first(where: { $0.identifier == record.identifier }) else { return String(localized: "Stopped") }
        if value.phase == "运行中" { return String(localized: "Running") }
        return value.phase == "等待回收" ? String(localized: "Error") : String(localized: "Stopped")
    }
    @objc private dynamic var hostSummary: String {
        guard statusesCurrent else { return String(localized: "Connecting…") }
        return statuses.contains { $0.phase == "运行中" }
            ? String(localized: "Standalone Mobile Host") : String(localized: "Idle")
    }
    override func numberOfSections(in _: UITableView) -> Int { sections.count }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sections[section] {
        case .runtime: return 3
        case .installed: return max(1, records.count)
        case .store: return max(1, items.count)
        }
    }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sections[section] {
        case .runtime: return String(localized: "Plugin Host")
        case .installed: return String(localized: "Installed Plugins")
        case .store: return String(localized: "Plugin Store")
        }
    }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch sections[section] {
        case .runtime: return String(localized: "Plugins run in an isolated mobile JavaScriptCore host with full tool, hook, UI panel, and desktop pet integration.")
        case .installed: return nil
        case .store: return String(localized: "Community plugins are synced from your configured plugin catalog sources.")
        }
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch sections[indexPath.section] {
        case .runtime:
            if indexPath.row == 2 { return nativeMasterCell() }
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            var content = UIListContentConfiguration.valueCell()
            if indexPath.row == 0 {
                content.text = String(localized: "Host Status")
                content.secondaryText = hostSummary
                cell.selectionStyle = .none
            } else {
                content.text = String(localized: "Reload All Plugins")
                content.image = UIImage(systemName: "arrow.clockwise")
                content.textProperties.color = .tintColor
                cell.isUserInteractionEnabled = !busy && current && statusesCurrent
            }
            cell.contentConfiguration = content
            return cell
        case .installed:
            guard !records.isEmpty else {
                let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
                var content = UIListContentConfiguration.subtitleCell()
                content.text = String(localized: "No Plugins Installed")
                content.secondaryText = String(localized: "Install from the Plugin Store below, import a ZIP, or ask the Agent to build one.")
                content.secondaryTextProperties.color = .secondaryLabel
                cell.contentConfiguration = content
                cell.selectionStyle = .none
                return cell
            }
            return installedCell(records[indexPath.row])
        case .store:
            if items.isEmpty {
                let cell = UITableViewCell(style: catalogLoading || catalogWarnings.isEmpty ? .default : .subtitle, reuseIdentifier: nil)
                var content = catalogLoading || catalogWarnings.isEmpty ? UIListContentConfiguration.cell() : UIListContentConfiguration.subtitleCell()
                content.text = catalogLoading ? String(localized: "Loading Plugin Store…") : catalogWarnings.isEmpty ? String(localized: "No Store Plugins Found") : String(localized: "Store Unavailable")
                content.secondaryText = catalogLoading ? nil : catalogWarnings.first
                content.textProperties.color = .secondaryLabel
                content.secondaryTextProperties.color = .secondaryLabel
                cell.contentConfiguration = content
                cell.selectionStyle = !catalogLoading && !catalogWarnings.isEmpty ? .default : .none
                return cell
            }
            let item = items[indexPath.row]
            let installed = records.first { $0.identifier == item.entry.id }
            let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
            var content = UIListContentConfiguration.subtitleCell()
            content.text = item.entry.displayName
            let authorPart = item.entry.author.map { " · \($0)" } ?? ""
            content.secondaryText = item.entry.summary.isEmpty
                ? "v\(item.entry.version)\(authorPart)" : "v\(item.entry.version)\(authorPart) — \(item.entry.summary)"
            content.secondaryTextProperties.color = .secondaryLabel
            content.secondaryTextProperties.numberOfLines = 2
            content.image = UIImage(systemName: "arrow.down.circle")
            cell.contentConfiguration = content
            if installingItemID == item.id {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessoryView = spinner
            } else {
                let badge = UILabel()
                badge.font = .preferredFont(forTextStyle: .footnote)
                if let installed {
                    badge.text = installed.version == item.entry.version ? String(localized: "Installed") : String(localized: "Update")
                    badge.textColor = installed.version == item.entry.version ? .secondaryLabel : .tintColor
                } else {
                    badge.text = String(localized: "Install")
                    badge.textColor = .tintColor
                }
                badge.sizeToFit()
                cell.accessoryView = badge
            }
            cell.isUserInteractionEnabled = catalogFresh && !busy
            return cell
        }
    }
    private func nativeMasterCell() -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        var content = UIListContentConfiguration.valueCell()
        content.text = String(localized: "Native Capability")
        content.secondaryText = String(localized: "Allow granted plugins to inspect and modify the interface")
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        cell.isAccessibilityElement = false
        let toggle = UISwitch()
        let permissions = PluginNativeCoordinator.shared.permissions
        toggle.isOn = permissions.isMasterEnabled
        toggle.isEnabled = !busy
        toggle.accessibilityLabel = String(localized: "Native Capability")
        toggle.addAction(UIAction { [weak self, weak toggle] _ in
            guard let self, let toggle, !busy else { return }
            let requested = toggle.isOn
            toggle.setOn(permissions.isMasterEnabled, animated: !UIAccessibility.isReduceMotionEnabled)
            setBusy(true)
            PluginNativePermissionController.presentMasterChange(requested, from: self) { [weak self] message in
                guard let self else { return }
                hint = message
                current = false
                setBusy(false)
                reloadPlugins(fetchStore: false, result: message)
            }
        }, for: .valueChanged)
        cell.accessoryView = toggle
        return cell
    }
    private func installedCell(_ record: InstalledPlugin) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = record.name
        content.secondaryText = record.summary.isEmpty
            ? "v\(record.version) · \(statusText(record))" : "v\(record.version) · \(statusText(record)) — \(record.summary)"
        content.secondaryTextProperties.color = record.enabled && statuses.contains { $0.identifier == record.identifier && $0.phase == "等待回收" } ? .systemRed : .secondaryLabel
        content.secondaryTextProperties.numberOfLines = 2
        content.image = UIImage(systemName: "puzzlepiece.extension")
        cell.contentConfiguration = content
        // 保持子控件可访问；不能把整行设为单一无障碍元素而藏掉开关。
        cell.isAccessibilityElement = false
        cell.selectionStyle = !busy && current ? .default : .none
        let toggle = UISwitch()
        toggle.isOn = current && record.enabled
        toggle.isEnabled = !busy && current && statusesCurrent
        let pluginName = record.name
        toggle.accessibilityLabel = String(localized: "Enable \(pluginName)")
        toggle.addAction(UIAction { [weak self, weak toggle] _ in
            guard let self, let toggle else { return }
            let requested = toggle.isOn
            // 开关不乐观提交；取消审核／启动确认时仍保持真实监测值。
            toggle.setOn(self.current && record.enabled, animated: false)
            self.togglePlugin(record, enabled: requested)
        }, for: .valueChanged)
        cell.accessoryView = toggle
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard !busy else { return }
        switch sections[indexPath.section] {
        case .runtime:
            if indexPath.row == 1 { prepareReloadRunning() }
        case .installed:
            guard current, visibleRecords.indices.contains(indexPath.row) else { return }
            openPage(PluginDetailController(record: visibleRecords[indexPath.row]))
        case .store:
            if !catalogLoading && items.isEmpty && !catalogWarnings.isEmpty {
                reloadPlugins(fetchStore: true)
                return
            }
            guard catalogFresh, visibleItems.indices.contains(indexPath.row) else { return }
            prepareCatalogItem(visibleItems[indexPath.row])
        }
    }

    private func togglePlugin(_ record: InstalledPlugin, enabled: Bool) {
        guard !busy, current, statusesCurrent else { return }
        if !enabled { prepareReview(record, action: .disable) }
        else if !record.enabled { prepareReview(record, action: .authorize) }
        else { confirmExecution([record], reload: false) }
    }
    private func prepareReview(_ record: InstalledPlugin, action: APPluginManagementAction) {
        guard !busy, current else { return }
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                let review = try await PluginManagementService.review(record, action: action)
                try Task.checkCancellation()
                guard let self, navigationController?.topViewController === self else { return }
                navigationController?.pushViewController(PluginReviewController(review: review), animated: !UIAccessibility.isReduceMotionEnabled)
            } catch {
                self?.current = false
                self?.presentNotice(title: "Plugin Error", message: error.localizedDescription)
            }
        }
    }
    private func prepareCatalogItem(_ item: PluginCatalogItem) {
        guard !busy, catalogFresh else { return }
        installingItemID = item.id
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.installingItemID = nil; self?.setBusy(false); self?.operation = nil }
            do {
                let prepared = try await PluginCatalogService.prepare(item)
                let review = try await PluginManagementService.reviewImport(prepared)
                try Task.checkCancellation()
                guard let self, navigationController?.topViewController === self else { return }
                navigationController?.pushViewController(PluginReviewController(review: review), animated: !UIAccessibility.isReduceMotionEnabled)
            } catch is CancellationError {
                self?.hint = "下载审核已取消，没有安装、授权或启动"
            } catch {
                self?.presentNotice(title: "Installation Failed", message: error.localizedDescription)
            }
        }
    }
    @objc private dynamic func prepareReloadRunning() {
        guard !busy else { return }
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                let statuses = await PluginSupervisor.shared.status()
                let catalog = try await PluginManagementService.listing()
                let runningIDs = Set(statuses.filter { $0.phase == "运行中" }.map(\.identifier))
                let running = catalog.records.filter { $0.enabled && runningIDs.contains($0.identifier) }
                try Task.checkCancellation()
                guard let self, navigationController?.topViewController === self else { return }
                guard !running.isEmpty else { hint = "当前没有可重载的已运行授权实例；没有扫描旧授权自动启动。"; return }
                confirmExecution(running, reload: true)
            } catch { self?.presentNotice(title: "Reload Failed", message: error.localizedDescription) }
        }
    }
    private func confirmExecution(_ snapshots: [InstalledPlugin], reload: Bool) {
        guard presentedViewController == nil, !snapshots.isEmpty else { return }
        let alert = UIAlertController(title: reload ? String(localized: "Reload All Plugins") : String(localized: "Hot Reload Plugin"), message: snapshots.map { "\($0.identifier) · \($0.version)\n\($0.reviewDigest)" }.joined(separator: "\n"), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: reload ? String(localized: "Reload All Plugins") : String(localized: "Hot Reload Plugin"), style: .default) { [weak self] _ in self?.runConfirmed(snapshots, reload: reload) })
        alert.loadViewIfNeeded()
        APPluginNativeSetProtectedRoot(alert.view, true)
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func runConfirmed(_ snapshots: [InstalledPlugin], reload: Bool) {
        guard !busy else { return }
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            var messages: [String] = []
            var failures: [String] = []
            for record in snapshots {
                do {
                    try Task.checkCancellation()
                    guard record.enabled else { continue }
                    let latest = await PluginSupervisor.shared.status()
                    if reload {
                        guard latest.contains(where: { $0.identifier == record.identifier && $0.phase == "运行中" }) else {
                            messages.append("\(record.identifier)：已非运行状态，跳过；不会重新启动已停止插件")
                            continue
                        }
                        try await PluginSupervisor.shared.stop(record.identifier)
                    } else if latest.contains(where: { $0.identifier == record.identifier }) {
                        messages.append("\(record.identifier)：监督器已持有实例，请查看当前状态")
                        continue
                    }
                    try Task.checkCancellation()
                    _ = try await PluginSupervisor.shared.start(record)
                    messages.append("\(record.identifier)：新实例报告就绪")
                } catch {
                    if !(error is CancellationError) { failures.append("\(record.identifier)：\(error.localizedDescription)") }
                    messages.append("\(record.identifier)：未确认就绪，未重试：\(error.localizedDescription)")
                    if error is CancellationError { break }
                }
            }
            self?.hint = messages.joined(separator: "\n")
            if !failures.isEmpty { self?.presentNotice(title: "Reload Failed", message: failures.joined(separator: "\n")) }
            await self?.readHostStatus()
        }
    }

    @objc private dynamic func pickDirectory() {
        guard !busy else { return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder, .zip], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        present(picker, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func prepareDirectory(_ url: URL) {
        guard !busy else { return }
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil; self?.tableView.refreshControl?.endRefreshing() }
            do {
                let prepared = try await SecurityScopedFileReader.coordinateRead(at: url) { local in try PreparedPluginImport.read(local) }
                let review = try await PluginManagementService.reviewImport(prepared)
                try Task.checkCancellation()
                guard let self, navigationController?.topViewController === self else { return }
                // 不把 URL 传给确认页；后续只提交已固定的两份字节和原生目标快照。
                navigationController?.pushViewController(PluginReviewController(review: review), animated: !UIAccessibility.isReduceMotionEnabled)
            } catch is CancellationError {
                self?.hint = "导入准备已取消，没有安装、授权或启动插件"
            } catch {
                self?.presentNotice(title: "Import Failed", message: error.localizedDescription)
            }
        }
    }
}

extension PluginManagerController: UIDocumentPickerDelegate {
    @objc dynamic func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard urls.count == 1, let url = urls.first else { return }
        prepareDirectory(url)
    }
}
