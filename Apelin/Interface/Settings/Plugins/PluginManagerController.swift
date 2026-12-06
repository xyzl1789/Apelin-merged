import UIKit
import UniformTypeIdentifiers

/// 列表失败保留旧结果供查看，但不能把旧结果当成当前授权或可操作状态。
@MainActor
final class PluginManagerController: TableController {
    private var records: [InstalledPlugin] = []
    private var warnings: [String] = []
    private var hint = "正在读取插件目录"
    private var busy = false
    private var current = false
    private var operation: Task<Void, Never>?

    init() { super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用插件管理入口") }
    deinit { operation?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        APPluginNativeSetProtectedRoot(view, true)
        title = "JS 插件"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "重新读取", primaryAction: UIAction { [weak self] _ in self?.reloadPlugins() })
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self] _ in self?.reloadPlugins() }, for: .valueChanged)
        tableView.refreshControl = refresh
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !busy { reloadPlugins() }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }

    private func setBusy(_ value: Bool) {
        busy = value
        navigationItem.rightBarButtonItem?.isEnabled = !value
        tableView.reloadData()
    }

    private func reloadPlugins() {
        guard !busy else { return }
        current = false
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
                hint = records.isEmpty ? "尚无已载入的插件" : "已校验 \(records.count) 个插件；授权状态不代表宿主正在运行"
            } catch is CancellationError {
                self?.hint = "读取已取消，请重新读取"
            } catch {
                self?.hint = "读取失败，保留上次显示但不提供操作：\(error.localizedDescription)"
            }
        }
    }

    override func numberOfSections(in _: UITableView) -> Int { warnings.isEmpty ? 2 : 3 }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 8
        case 1: return max(1, records.count)
        default: return warnings.count
        }
    }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 1: return "已安装插件"
        case 2: return "保留的未载入条目"
        default: return nil
        }
    }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0: return PluginManagementPresentation.boundary
        case 1: return "已安装插件与微信 ClawBot 渠道分开。插件商店是 LurosPlugins 同源在线目录，不是本机导入。点开可核对完整审核摘要、配置、日志、导出与真实监测状态。"
        default: return "这些条目仍在原处；请自行检查，不会为了列表整齐而清除文件。"
        }
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch indexPath.section {
        case 0:
            let titles = ["插件商店…", "从目录或 ZIP 包导入插件…", "插件源…", "创建插件…", "查看全部插件日志", "原生能力授权…", "重载已运行插件…"]
            if indexPath.row < titles.count {
                return PluginManagementPresentation.cell(titles[indexPath.row], action: true, enabled: !busy)
            }
            return PluginManagementPresentation.cell("读取结果", detail: hint)
        case 1:
            guard !records.isEmpty else { return PluginManagementPresentation.cell("没有可显示的插件") }
            let record = records[indexPath.row]
            let state = record.enabled ? "本摘要授权已保存" : "未授权／已停用"
            let cell = PluginManagementPresentation.cell(record.name, detail: "\(record.identifier) · \(record.version)\n\(state)", action: true, enabled: !busy && current)
            cell.accessoryType = .disclosureIndicator
            return cell
        default: return PluginManagementPresentation.cell("未载入", detail: warnings[indexPath.row])
        }
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard !busy else { return }
        if indexPath.section == 0 {
            let page: UIViewController
            switch indexPath.row {
            case 0: page = PluginStoreController()
            case 1: pickDirectory(); return
            case 2: page = PluginSourcesController()
            case 3: page = PluginCreatorController()
            case 4: page = PluginLogsController(pluginID: nil)
            case 5: page = PluginNativePermissionController()
            case 6: prepareReloadRunning(); return
            default: return
            }
            navigationController?.pushViewController(page, animated: !UIAccessibility.isReduceMotionEnabled)
            return
        }
        if indexPath.section == 1 && current && records.indices.contains(indexPath.row) {
            navigationController?.pushViewController(PluginDetailController(record: records[indexPath.row]), animated: !UIAccessibility.isReduceMotionEnabled)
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
                let alert = UIAlertController(title: "重载已运行的 \(running.count) 个插件？", message: running.map { "\($0.identifier) · \($0.version)" }.joined(separator: "\n") + "\n先回收每个旧实例，再只启动本次已核验摘要。停用插件不启动；个别失败不盲目重试。", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "取消", style: .cancel))
                alert.addAction(UIAlertAction(title: "确认逐项重载", style: .default) { [weak self] _ in self?.reloadRunning(running) })
                alert.loadViewIfNeeded()
                APPluginNativeSetProtectedRoot(alert.view, true)
                present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
            } catch { self?.hint = "无法准备重载：\(error.localizedDescription)" }
        }
    }
    private func reloadRunning(_ snapshots: [InstalledPlugin]) {
        guard !busy else { return }
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            var messages: [String] = []
            for record in snapshots {
                do {
                    try Task.checkCancellation()
                    try await PluginSupervisor.shared.stop(record.identifier)
                    try Task.checkCancellation()
                    _ = try await PluginSupervisor.shared.start(record)
                    messages.append("\(record.identifier)：新实例报告就绪")
                } catch {
                    messages.append("\(record.identifier)：未确认就绪，未重试：\(error.localizedDescription)")
                    if error is CancellationError { break }
                }
            }
            self?.hint = messages.joined(separator: "\n")
        }
    }

    private func pickDirectory() {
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
