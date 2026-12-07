import UIKit

@MainActor
final class PluginSourcesController: TableController {
    private var sources: [PluginCatalogSource] = []
    @objc private dynamic var hint = "正在读取插件源"
    @objc private dynamic var busy = false
    @objc private dynamic var current = false
    private var operation: Task<Void, Never>?
    init() { super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用源管理入口") }
    deinit { operation?.cancel() }
    override func viewDidLoad() {
        super.viewDidLoad()
        APPluginNativeSetProtectedRoot(view, true)
        title = "插件源"
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "plus"), primaryAction: UIAction { [weak self] _ in self?.addSource() })
        navigationItem.rightBarButtonItem?.accessibilityLabel = "添加插件源"
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self] _ in self?.reloadSources() }, for: .valueChanged)
        tableView.refreshControl = refresh
        reloadSources()
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }
    private func load(_ action: @escaping @Sendable () async throws -> PluginSourceListing) {
        guard !busy else { return }
        busy = true; current = false
        navigationItem.rightBarButtonItem?.isEnabled = false
        operation = Task { [weak self] in
            defer {
                self?.busy = false; self?.operation = nil; self?.tableView.reloadData()
                self?.navigationItem.rightBarButtonItem?.isEnabled = true
                self?.tableView.refreshControl?.endRefreshing()
            }
            do {
                let result = try await action()
                try Task.checkCancellation()
                guard let self else { return }
                sources = result.sources; current = true
                hint = result.warnings.isEmpty ? "已读取 \(sources.count) 个源；源的内容不构成插件授权" : result.warnings.joined(separator: "\n")
            } catch { self?.hint = "源管理未确认：\(error.localizedDescription)；原数据未用空列表覆盖，请重新读取。" }
        }
    }
    @objc private dynamic func reloadSources() { load { try await PluginStoreService.sources() } }
    @objc private dynamic func addSource() {
        guard !busy, current else { return }
        let alert = UIAlertController(title: "添加插件源", message: "填写源的名称及 HTTPS index.json 地址。索引只作为不可信目录读取，不会启用插件。", preferredStyle: .alert)
        alert.addTextField { $0.placeholder = "源名称"; $0.accessibilityLabel = "插件源名称" }
        alert.addTextField {
            $0.placeholder = "https://raw.githubusercontent.com/用户/仓库/main/index.json"
            $0.keyboardType = .URL; $0.autocapitalizationType = .none; $0.autocorrectionType = .no; $0.accessibilityLabel = "插件索引地址"
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "添加", style: .default) { [weak self, weak alert] _ in
            let name = alert?.textFields?.first?.text ?? ""
            let url = alert?.textFields?.last?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self?.load { try await PluginStoreService.addSource(name: name, url: url) }
        })
        alert.loadViewIfNeeded()
        APPluginNativeSetProtectedRoot(alert.view, true)
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    override func numberOfSections(in _: UITableView) -> Int { 1 }
    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { sources.count }
    override func tableView(_: UITableView, titleForFooterInSection _: Int) -> String? {
        hint + "\n官方源与 Luros v1.0.8 使用相同地址，不可删除。自定义源左滑可移除；坏条目与未知字段保留，不覆盖原插件、授权或私有数据。下拉重新读取，返回插件首页后自动刷新。"
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let source = sources[indexPath.row]
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = source.name
        content.secondaryText = source.url
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.numberOfLines = 2
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        cell.isUserInteractionEnabled = current && !busy
        if source.isDefault { cell.accessibilityHint = "官方源，不可移除" }
        return cell
    }
    override func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard sources.indices.contains(indexPath.row), !busy, current else { return nil }
        let source = sources[indexPath.row]
        guard !source.isDefault else { return nil }
        let action = UIContextualAction(style: .destructive, title: "移除源") { [weak self] _, _, done in
            guard let self else { done(false); return }
            let alert = UIAlertController(title: "移除此插件源？", message: "\(source.name)\n\(source.url)\n只移除目录订阅，不删除任何已安装插件或配置。", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in done(false) })
            alert.addAction(UIAlertAction(title: "移除源", style: .destructive) { [weak self] _ in
                done(true)
                self?.load { try await PluginStoreService.removeSource(source) }
            })
            alert.loadViewIfNeeded()
            APPluginNativeSetProtectedRoot(alert.view, true)
            present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
        }
        let configuration = UISwipeActionsConfiguration(actions: [action]); configuration.performsFirstActionWithFullSwipe = false
        return configuration
    }
}
