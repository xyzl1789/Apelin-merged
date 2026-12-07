import UIKit
import UniformTypeIdentifiers

/// 布局对齐 Luros 93341227：同页运行状态、已安装与在线商店；授权仍走固定字节审核。
@MainActor
final class PluginManagerController: TableController, UISearchResultsUpdating {
    private enum Section { case runtime, installed, store, warnings }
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
    private let search = UISearchController(searchResultsController: nil)

    init() { super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用插件管理入口") }
    deinit { operation?.cancel(); observer?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        APPluginNativeSetProtectedRoot(view, true)
        title = "JS 插件"
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: buildBarMenu())
        navigationItem.rightBarButtonItem?.accessibilityLabel = "插件操作"
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = "搜索已安装及在线插件"
        navigationItem.searchController = search
        definesPresentationContext = true
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self] _ in self?.reloadPlugins(fetchStore: true) }, for: .valueChanged)
        tableView.refreshControl = refresh
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !busy { reloadPlugins(fetchStore: true) }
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
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }

    @objc private dynamic func buildBarMenu() -> UIMenu {
        UIMenu(children: [
            UIAction(title: "创建插件…", image: UIImage(systemName: "sparkles")) { [weak self] _ in self?.openPage(PluginCreatorController()) },
            UIAction(title: "从目录或 ZIP 包导入…", image: UIImage(systemName: "square.and.arrow.down")) { [weak self] _ in self?.pickDirectory() },
            UIAction(title: "插件源…", image: UIImage(systemName: "globe")) { [weak self] _ in self?.openPage(PluginSourcesController()) },
            UIAction(title: "查看全部插件日志", image: UIImage(systemName: "doc.text.magnifyingglass")) { [weak self] _ in self?.openPage(PluginLogsController(pluginID: nil)) },
            UIAction(title: "刷新列表与商店", image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in self?.reloadPlugins(fetchStore: true) },
            UIAction(title: "重载已运行插件…", image: UIImage(systemName: "arrow.triangle.2.circlepath")) { [weak self] _ in self?.prepareReloadRunning() },
            UIAction(title: "原生能力授权…", image: UIImage(systemName: "hand.raised")) { [weak self] _ in self?.openPage(PluginNativePermissionController()) },
            UIAction(title: "单独查看商店…", image: UIImage(systemName: "puzzlepiece.extension")) { [weak self] _ in self?.openPage(PluginStoreController()) },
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
        if fetchStore { catalogFresh = false }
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
                hint = result ?? "已校验 \(records.count) 个插件；运行状态来自监督器，不由磁盘授权推测。"
            } catch is CancellationError {
                self?.hint = "读取已取消，请重新读取"
            } catch {
                self?.hint = "读取失败，保留上次显示但不提供操作：\(error.localizedDescription)"
            }
            guard !Task.isCancelled else { return }
            await self?.readHostStatus()
            if fetchStore { await self?.fetchCatalog() }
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
    private func fetchCatalog() async {
        catalogFresh = false
        catalogHint = "正在读取在线商店；旧条目仅供查看"
        tableView.reloadData()
        do {
            let sources = try await PluginStoreService.sources()
            let listing = try await PluginCatalogService.fetch(sources.sources)
            try Task.checkCancellation()
            catalogWarnings = sources.warnings + listing.warnings
            // 包括部分源失败：不以不完整网络结果覆盖旧列表，不放行旧下载目标。
            guard catalogWarnings.isEmpty else {
                catalogHint = "源读取未完整成功，保留上次目录但禁用下载；请检查插件源后刷新。"
                return
            }
            items = listing.items
            catalogFresh = true
            catalogHint = "已读取 \(items.count) 个在线条目；点击下载后审核固定字节，安装与更新均不授权、不启动。"
        } catch is CancellationError {
            catalogHint = "商店读取已取消，旧条目仅供查看"
        } catch {
            catalogHint = "在线商店读取失败，保留上次目录但禁用下载：\(error.localizedDescription)"
        }
    }

    @objc private dynamic var query: String { search.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
    private var visibleRecords: [InstalledPlugin] {
        records.filter { query.isEmpty || "\($0.name) \($0.identifier) \($0.summary)".localizedCaseInsensitiveContains(query) }
    }
    private var visibleItems: [PluginCatalogItem] {
        items.filter { query.isEmpty || "\($0.entry.displayName) \($0.entry.id) \($0.entry.summary) \($0.source.name)".localizedCaseInsensitiveContains(query) }
    }
    private var sections: [Section] { warnings.isEmpty && catalogWarnings.isEmpty ? [.runtime, .installed, .store] : [.runtime, .installed, .store, .warnings] }
    @objc dynamic func updateSearchResults(for _: UISearchController) { tableView.reloadData() }
    private func statusText(_ record: InstalledPlugin) -> String {
        guard statusesCurrent else { return "运行状态尚未确认" }
        guard let value = statuses.first(where: { $0.identifier == record.identifier }) else { return "最近监测无运行实例" }
        return [value.phase, value.message].filter { !$0.isEmpty }.joined(separator: "：")
    }
    @objc private dynamic var hostSummary: String {
        guard statusesCurrent else { return "运行状态尚未确认；不推测已停止或正在运行" }
        guard !statuses.isEmpty else { return "最近监测无运行实例；不会自动启动旧授权插件" }
        return statuses.map { "\($0.identifier)：\($0.phase)\($0.message.isEmpty ? "" : " · " + $0.message)" }.joined(separator: "\n")
    }
    override func numberOfSections(in _: UITableView) -> Int { sections.count }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sections[section] {
        case .runtime: return 3
        case .installed: return max(1, visibleRecords.count)
        case .store: return max(1, visibleItems.count)
        case .warnings: return warnings.count + catalogWarnings.count
        }
    }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sections[section] {
        case .runtime: return "插件运行状态"
        case .installed: return "已安装插件"
        case .store: return "在线插件商店"
        case .warnings: return "目录与源读取结果"
        }
    }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch sections[section] {
        case .runtime: return hint
        case .installed: return "点按行查看详情、配置、日志与导出。开关显示最近监测的运行状态：开启先审核未授权摘要，已有授权仍须单独确认启动；关闭须人工确认撤销授权并停用。保存授权不自动启动。"
        case .store: return catalogHint + " 不同源同名条目不互相替代，版本文字不同不代表版本更高。"
        case .warnings: return "保留的本机条目不会删除；网络异常时旧商店目录不可用于下载。"
        }
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch sections[indexPath.section] {
        case .runtime:
            switch indexPath.row {
            case 0: return PluginManagementPresentation.cell("宿主最近监测", detail: hostSummary)
            case 1: return PluginManagementPresentation.cell("重载已运行插件…", action: true, enabled: !busy && current && statusesCurrent)
            default: return nativeMasterCell()
            }
        case .installed:
            guard !visibleRecords.isEmpty else { return PluginManagementPresentation.cell(query.isEmpty ? "尚未安装插件" : "没有匹配的已安装插件", detail: "可从下方商店安装，或从右上角菜单创建及导入。") }
            return installedCell(visibleRecords[indexPath.row])
        case .store:
            guard !visibleItems.isEmpty else { return PluginManagementPresentation.cell(busy ? "正在读取在线商店…" : "没有匹配的在线插件", detail: catalogHint) }
            let item = visibleItems[indexPath.row]
            let installed = records.first { $0.identifier == item.entry.id }
            let badge = installed.map { $0.version == item.entry.version ? "已安装／可重审" : "不同版本／审核更新" } ?? "下载并审核"
            let cell = PluginManagementPresentation.cell(item.entry.displayName, detail: "\(item.entry.version) · \(badge)\n\(item.entry.summary)\n来源：\(item.source.name)\n\(item.source.url)", action: true, enabled: catalogFresh && !busy)
            var content = cell.contentConfiguration as? UIListContentConfiguration
            content?.image = UIImage(systemName: "arrow.down.circle")
            cell.contentConfiguration = content
            return cell
        case .warnings:
            return PluginManagementPresentation.cell("读取诊断（纯文本）", detail: (warnings + catalogWarnings)[indexPath.row])
        }
    }
    private func nativeMasterCell() -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = "允许插件使用原生能力"
        content.secondaryText = "总开关；每个插件仍须单独授权，不会自动启动。"
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        cell.isAccessibilityElement = false
        let toggle = UISwitch()
        let permissions = PluginNativeCoordinator.shared.permissions
        toggle.isOn = permissions.isMasterEnabled
        toggle.isEnabled = !busy
        toggle.accessibilityLabel = "允许插件使用原生能力"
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
        let authorization = current ? (record.enabled ? "本摘要授权已保存" : "未授权／已停用") : "授权尚未复核，旧显示仅供查看"
        content.secondaryText = "\(record.version) · \(statusText(record))\n\(authorization) · \(record.identifier)\n\(record.summary)"
        content.secondaryTextProperties.numberOfLines = 0
        content.image = UIImage(systemName: "puzzlepiece.extension")
        cell.contentConfiguration = content
        // 保持子控件可访问；不能把整行设为单一无障碍元素而藏掉开关。
        cell.isAccessibilityElement = false
        cell.selectionStyle = !busy && current ? .default : .none
        let toggle = UISwitch()
        let phase = statuses.first { $0.identifier == record.identifier }?.phase
        toggle.isOn = statusesCurrent && phase == "运行中"
        toggle.isEnabled = !busy && current && statusesCurrent && (phase == nil || phase == "运行中")
        toggle.accessibilityLabel = "运行 \(record.name)"
        toggle.addAction(UIAction { [weak self, weak toggle] _ in
            guard let self, let toggle else { return }
            let requested = toggle.isOn
            // 开关不乐观提交；取消审核／启动确认时仍保持真实监测值。
            toggle.setOn(self.statusesCurrent && self.statuses.contains { $0.identifier == record.identifier && $0.phase == "运行中" }, animated: false)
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
            guard catalogFresh, visibleItems.indices.contains(indexPath.row) else { return }
            prepareCatalogItem(visibleItems[indexPath.row])
        case .warnings: break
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
                self?.hint = "未能准备审核，请重新读取：\(error.localizedDescription)"
            }
        }
    }
    private func prepareCatalogItem(_ item: PluginCatalogItem) {
        guard !busy, catalogFresh else { return }
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                let prepared = try await PluginCatalogService.prepare(item)
                let review = try await PluginManagementService.reviewImport(prepared)
                try Task.checkCancellation()
                guard let self, navigationController?.topViewController === self else { return }
                navigationController?.pushViewController(PluginReviewController(review: review), animated: !UIAccessibility.isReduceMotionEnabled)
            } catch is CancellationError {
                self?.hint = "下载审核已取消，没有安装、授权或启动"
            } catch {
                self?.hint = "未能准备在线插件审核：\(error.localizedDescription)"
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
            } catch { self?.hint = "无法准备重载：\(error.localizedDescription)" }
        }
    }
    private func confirmExecution(_ snapshots: [InstalledPlugin], reload: Bool) {
        guard presentedViewController == nil, !snapshots.isEmpty else { return }
        let alert = UIAlertController(title: reload ? "重载已运行的 \(snapshots.count) 个插件？" : "启动本轮独立宿主？", message: snapshots.map { "\($0.identifier) · \($0.version)\n摘要：\($0.reviewDigest)" }.joined(separator: "\n") + "\n只启动本次已核验且已授权的摘要；重载先确认原实例仍在运行并等待回收。未授权插件不启动，失败不自动重试；工具与钩子仍走原会话审批。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: reload ? "确认逐项重载" : "启动本轮", style: .default) { [weak self] _ in self?.runConfirmed(snapshots, reload: reload) })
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
                    messages.append("\(record.identifier)：未确认就绪，未重试：\(error.localizedDescription)")
                    if error is CancellationError { break }
                }
            }
            self?.hint = messages.joined(separator: "\n")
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
                self?.hint = "未能准备插件：\(error.localizedDescription)"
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
