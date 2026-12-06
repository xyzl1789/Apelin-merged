import UIKit

/// 在线索引与本机导入是不同入口。索引名、描述和来源只作不可信数据展示。
@MainActor
final class PluginStoreController: TableController, UISearchResultsUpdating {
    private var items: [PluginCatalogItem] = []
    @objc private dynamic var warnings: [String] = []
    private var installed: [String: InstalledPlugin] = [:]
    @objc private dynamic var hint = "尚未读取在线索引"
    @objc private dynamic var busy = false
    @objc private dynamic var fresh = false
    private var operation: Task<Void, Never>?
    private let search = UISearchController(searchResultsController: nil)
    private let preferredSource: String?
    private let targetID: String?

    init(pluginID: String? = nil, sourceURL: String? = nil) {
        targetID = pluginID; preferredSource = sourceURL
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用在线商店入口") }
    deinit { operation?.cancel() }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = targetID == nil ? "插件商店" : "检查插件更新"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "刷新商店", primaryAction: UIAction { [weak self] _ in self?.reloadStore() })
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = "搜索名称、标识符或描述"
        navigationItem.searchController = search
        definesPresentationContext = true
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self] _ in self?.reloadStore() }, for: .valueChanged)
        tableView.refreshControl = refresh
        reloadStore()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard !busy else { return }
        operation = Task { [weak self] in
            guard let catalog = try? await PluginManagementService.listing(), !Task.isCancelled else { return }
            self?.installed = Dictionary(uniqueKeysWithValues: catalog.records.map { ($0.identifier, $0) })
            self?.tableView.reloadData()
        }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }
    private var visible: [PluginCatalogItem] {
        let text = search.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return items.filter { item in
            (targetID == nil || targetID == item.entry.id) &&
            (text.isEmpty || "\(item.entry.displayName) \(item.entry.id) \(item.entry.summary)".localizedCaseInsensitiveContains(text))
        }
    }
    @objc dynamic func updateSearchResults(for _: UISearchController) { tableView.reloadData() }
    @objc private dynamic func reloadStore() {
        guard !busy else { return }
        operation?.cancel(); busy = true; fresh = false
        navigationItem.rightBarButtonItem?.isEnabled = false
        hint = "正在读取真实源目录，旧显示不可用于下载"
        tableView.reloadData()
        operation = Task { [weak self] in
            defer {
                self?.busy = false; self?.operation = nil
                self?.navigationItem.rightBarButtonItem?.isEnabled = true
                self?.tableView.refreshControl?.endRefreshing(); self?.tableView.reloadData()
            }
            do {
                let sources = try await PluginStoreService.sources()
                let listing = try await PluginCatalogService.fetch(sources.sources)
                let local = try await PluginManagementService.listing()
                try Task.checkCancellation()
                guard let self else { return }
                warnings = sources.warnings + listing.warnings
                if listing.items.isEmpty && !listing.warnings.isEmpty {
                    hint = "各源未返回可用目录，保留上次显示但禁用下载；请查看各源读取结果后刷新。"
                    return
                }
                items = listing.items
                installed = Dictionary(uniqueKeysWithValues: local.records.map { ($0.identifier, $0) })
                fresh = true
                hint = "已从 \(sources.sources.count) 个真实源读取 \(items.count) 个条目；索引与插件自述不代表可信。"
                if let preferredSource { hint += " 更新优先核对原源：\(preferredSource)。不同源条目不会互相替代。" }
            } catch is CancellationError { self?.hint = "读取已取消，旧条目仅供查看" }
            catch { self?.hint = "在线索引读取失败：\(error.localizedDescription)；没有退回本机导入页。" }
        }
    }
    override func numberOfSections(in _: UITableView) -> Int { warnings.isEmpty ? 2 : 3 }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? 2 : section == 1 ? max(1, visible.count) : warnings.count
    }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 1 ? "在线插件目录" : section == 2 ? "各源读取结果" : nil
    }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 1 ? "点击条目先核对来源与 ZIP 摘要；下载后审核固定清单、源码和资源字节。任何安装或更新都清除旧授权并保持停用，不自动启动。不同版本仅表示版本文字不同，不推测高低。" : nil
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            if indexPath.row == 0 { return PluginManagementPresentation.cell("插件源…", detail: "LurosPlugins 官方源与自定义 index.json", action: true, enabled: !busy) }
            return PluginManagementPresentation.cell("商店状态", detail: hint)
        }
        if indexPath.section == 2 { return PluginManagementPresentation.cell("源诊断（纯文本）", detail: warnings[indexPath.row]) }
        guard !visible.isEmpty else { return PluginManagementPresentation.cell(busy ? "正在读取在线商店…" : "当前筛选没有在线插件", detail: "可刷新或检查插件源；不会将本机文件伪装成在线目录。") }
        let item = visible[indexPath.row]
        let label = installed[item.entry.id].map { $0.version == item.entry.version ? "已安装相同版本／可重审" : "有不同版本／可审核更新" } ?? "下载并审核"
        let sourceLabel = item.source.url == preferredSource ? "原安装源：" : "来源："
        return PluginManagementPresentation.cell(item.entry.displayName, detail: "\(item.entry.id) · \(item.entry.version) · \(label)\n\(item.entry.summary)\n\(sourceLabel)\(item.source.name)", action: true, enabled: fresh && !busy)
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard !busy else { return }
        if indexPath.section == 0, indexPath.row == 0 { navigationController?.pushViewController(PluginSourcesController(), animated: !UIAccessibility.isReduceMotionEnabled); return }
        guard indexPath.section == 1, fresh, visible.indices.contains(indexPath.row) else { return }
        navigationController?.pushViewController(PluginStoreItemController(item: visible[indexPath.row]), animated: !UIAccessibility.isReduceMotionEnabled)
    }
}

@MainActor
final class PluginStoreItemController: TableController {
    private let item: PluginCatalogItem
    @objc private dynamic var busy = false
    @objc private dynamic var hint = "没有下载、导入、授权或启动"
    private var operation: Task<Void, Never>?
    init(item: PluginCatalogItem) { self.item = item; super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定固定商店条目") }
    deinit { operation?.cancel() }
    override func viewDidLoad() { super.viewDidLoad(); title = item.entry.displayName }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }
    override func numberOfSections(in _: UITableView) -> Int { 3 }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int { section == 0 ? 5 : 2 }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? "索引自述（不代表可信）" : section == 1 ? "固定下载目标" : "人工下载审核"
    }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 1 ? "摘要由该源声明，只校验下载一致性，不构成签名或安全保证。未提供摘要时明确显示，仍需逐项人工审核。确认后不会再次联网取包。" : nil
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            switch indexPath.row {
            case 0: return PluginManagementPresentation.cell("名称", detail: item.entry.displayName)
            case 1: return PluginManagementPresentation.cell("标识与版本", detail: "\(item.entry.id) · \(item.entry.version)")
            case 2: return PluginManagementPresentation.cell("作者", detail: item.entry.author ?? "未提供")
            case 3: return PluginManagementPresentation.cell("描述", detail: item.entry.summary)
            default: return PluginManagementPresentation.cell("源目录", detail: "\(item.source.name)\n\(item.source.url)")
            }
        }
        if indexPath.section == 1 {
            return indexPath.row == 0 ? PluginManagementPresentation.cell("ZIP 下载地址", detail: item.entry.downloadURL) :
                PluginManagementPresentation.cell("索引声明的 ZIP SHA-256（完整）", detail: item.entry.sha256 ?? "该源未提供摘要：无法校验其声明一致性，请特别核查来源。", monospaced: true)
        }
        return indexPath.row == 0 ? PluginManagementPresentation.cell("下载并准备固定字节审核…", action: true, enabled: !busy) : PluginManagementPresentation.cell("下载／审核结果", detail: hint)
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard indexPath.section == 2, indexPath.row == 0, !busy else { return }
        busy = true; hint = "正在冻结 ZIP、核对摘要与清单身份；尚未安装"; tableView.reloadData()
        let item = item
        operation = Task { [weak self] in
            defer { self?.busy = false; self?.operation = nil; self?.tableView.reloadData() }
            do {
                let prepared = try await PluginCatalogService.prepare(item)
                let review = try await PluginManagementService.reviewImport(prepared)
                try Task.checkCancellation()
                guard let self, navigationController?.topViewController === self else { return }
                hint = "下载字节已冻结，请在下一页核对完整摘要和能力；返回即取消安装"
                navigationController?.pushViewController(PluginReviewController(review: review), animated: !UIAccessibility.isReduceMotionEnabled)
            } catch is CancellationError { self?.hint = "下载审核已取消，没有安装、授权或启动" }
            catch { self?.hint = "未准备导入：\(error.localizedDescription)" }
        }
    }
}
