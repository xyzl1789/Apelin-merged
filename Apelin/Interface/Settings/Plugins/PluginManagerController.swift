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
        title = "JS 插件"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "重新读取", primaryAction: UIAction { [weak self] _ in self?.reloadPlugins() })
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
            defer { self?.setBusy(false); self?.operation = nil }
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
        case 0: return 2
        case 1: return max(1, records.count)
        default: return warnings.count
        }
    }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 1: return "本机插件"
        case 2: return "保留的未载入条目"
        default: return nil
        }
    }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0: return PluginManagementPresentation.boundary
        case 1: return "这里管理本机 JS 计算插件，与微信 ClawBot 渠道分开。点开可核对完整审核摘要、能力与真实监测状态。未知、损坏或旧暂存条目不会自动删除。"
        default: return "这些条目仍在原处；请自行检查，不会为了列表整齐而清除文件。"
        }
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch indexPath.section {
        case 0:
            return indexPath.row == 0 ? PluginManagementPresentation.cell("从目录或 ZIP 包导入插件…", action: true, enabled: !busy) : PluginManagementPresentation.cell("读取结果", detail: hint)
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
        if indexPath.section == 0 && indexPath.row == 0 { pickDirectory() }
        if indexPath.section == 1 && current && records.indices.contains(indexPath.row) {
            navigationController?.pushViewController(PluginDetailController(record: records[indexPath.row]), animated: !UIAccessibility.isReduceMotionEnabled)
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
            defer { self?.setBusy(false); self?.operation = nil }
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
