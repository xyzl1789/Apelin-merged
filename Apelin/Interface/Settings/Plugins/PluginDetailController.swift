import UIKit

@MainActor
final class PluginDetailController: TableController {
    private var record: InstalledPlugin
    private var current = false
    private var busy = false
    private var hint = "正在复核目录与授权"
    private var hostStatus = "尚未读取监督状态"
    private var operation: Task<Void, Never>?
    private var observer: Task<Void, Never>?

    init(record: InstalledPlugin) { self.record = record; super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定插件快照") }
    deinit { operation?.cancel(); observer?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        APPluginNativeSetProtectedRoot(view, true)
        title = "插件详情"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "重新读取", primaryAction: UIAction { [weak self] _ in self?.reloadRecord() })
        NotificationCenter.default.addObserver(self, selector: #selector(reloadPluginInterfaceEntry), name: .apelinPluginUIChanged, object: nil)
    }
    @objc(apelin_reloadPluginInterfaceEntry) private dynamic func reloadPluginInterfaceEntry() {
        if isViewLoaded { tableView.reloadData() }
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !busy { reloadRecord() }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        observer?.cancel()
        observer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.readHostStatus()
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        observer?.cancel(); observer = nil
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }
    private func setBusy(_ value: Bool) {
        busy = value
        navigationItem.rightBarButtonItem?.isEnabled = !value
        tableView.reloadData()
    }
    private func readHostStatus() async {
        let statuses = await PluginSupervisor.shared.status()
        guard !Task.isCancelled else { return }
        let value = statuses.first { $0.identifier == record.identifier }
        let message = value.map { [$0.phase, $0.message].filter { !$0.isEmpty }.joined(separator: "：") } ?? "最近监测未持有运行实例；不会自动启动"
        if hostStatus != message { hostStatus = message; tableView.reloadData() }
    }
    private func reloadRecord() {
        guard !busy else { return }
        current = false
        let identifier = record.identifier
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                let value = try await PluginManagementService.snapshot(identifier)
                try Task.checkCancellation()
                guard let self else { return }
                if let value { record = value; current = true; hint = "已重新校验当前快照" }
                else { hint = "该插件已经不存在，原快照仅供查看；仍可停止遗留宿主" }
                await readHostStatus()
            } catch is CancellationError {
                self?.hint = "读取已取消，请重新读取"
            } catch {
                self?.hint = "回读失败，原快照仅供查看：\(error.localizedDescription)"
            }
        }
    }

    override func numberOfSections(in _: UITableView) -> Int { 6 }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 4
        case 1: return 3
        case 2: return max(1, record.capabilities.count)
        case 3: return 2
        case 5: return record.native.manifest["ui"] == nil ? 1 : 2
        default: return 10
        }
    }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: return "插件自述（不代表可信）"
        case 1: return "当前原生授权快照"
        case 2: return "声明的完整能力集"
        case 3: return "监督与回读结果"
        case 5: return "当前实例的插件界面"
        default: return "人工操作"
        }
    }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 1: return "审核摘要绑定本次原始清单、入口及面板资源（如有）字节，不是安全证明。授权已保存不等于正在运行。"
        case 2: return "请先自行审阅来源代码。工具和钩子仍须走原会话审批，不能因这里保存授权跳过。"
        case 4: return PluginManagementPresentation.runtimeBoundary + " 停止本轮宿主不撤销磁盘授权；永久停用请单独确认。"
        default: return nil
        }
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch indexPath.section {
        case 0:
            switch indexPath.row {
            case 0: return PluginManagementPresentation.cell("名称", detail: record.name)
            case 1: return PluginManagementPresentation.cell("标识符与版本", detail: "\(record.identifier) · \(record.version)")
            case 2: return PluginManagementPresentation.cell("作者自述", detail: record.author.isEmpty ? "未提供" : record.author)
            default: return PluginManagementPresentation.cell("描述自述", detail: record.summary.isEmpty ? "未提供" : record.summary)
            }
        case 1:
            switch indexPath.row {
            case 0: return PluginManagementPresentation.cell("审核摘要（完整）", detail: record.reviewDigest, monospaced: true)
            case 1: return PluginManagementPresentation.cell("授权修订", detail: record.native.authorizationRevision, monospaced: true)
            default: return PluginManagementPresentation.cell("磁盘授权", detail: current ? (record.enabled ? "本摘要及完整能力授权已保存" : "未授权／已停用") : "尚未确认；旧显示不能用作授权")
            }
        case 2:
            guard !record.capabilities.isEmpty else { return PluginManagementPresentation.cell("无声明能力") }
            let value = record.capabilities[indexPath.row]
            return PluginManagementPresentation.cell(value, detail: PluginManagementPresentation.capability(value))
        case 3:
            return indexPath.row == 0 ? PluginManagementPresentation.cell("宿主最近监测", detail: hostStatus) : PluginManagementPresentation.cell("回读／操作结果", detail: hint)
        case 5:
            let available = PluginUISlotManager.shared.instances.contains { $0.binding.pluginID == record.identifier }
            if indexPath.row == 0 {
                return PluginManagementPresentation.cell("打开插件原生界面", detail: "只查看和操作本次实例自有控件；不会启动宿主。", action: true, enabled: available && !busy && PluginUISlotManager.shared.canInteract)
            }
            return PluginManagementPresentation.cell("打开固定 HTML 面板", detail: "只读审核过的面板资源；WebView 不读取来源目录或访问外站。", action: true, enabled: available && !busy && PluginUISlotManager.shared.canInteract)
        default:
            let titles = ["审核并保存本摘要授权…", "本轮启动宿主…", "停止本轮宿主", "撤销授权并停用…", "移除插件…", "插件配置…", "查看插件日志", "导出插件 ZIP…", "检查在线更新…", "热重载本摘要宿主…"]
            let enabled = !busy && (indexPath.row == 2 || indexPath.row == 6 || current) && (!(indexPath.row == 1 || indexPath.row == 9) || record.enabled)
            return PluginManagementPresentation.cell(titles[indexPath.row], action: true, enabled: enabled, destructive: indexPath.row == 3 || indexPath.row == 4)
        }
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        if indexPath.section == 5, !busy {
            if indexPath.row == 0 { PluginUISlotManager.shared.openPanel(pluginID: record.identifier, from: self) }
            else if let instance = PluginUISlotManager.shared.instances.first(where: { $0.binding.pluginID == record.identifier }) {
                PluginUISlotManager.shared.openHTMLPanel(binding: instance.binding, from: self)
            }
            return
        }
        guard !busy, indexPath.section == 4 else { return }
        switch indexPath.row {
        case 0: if current { prepareReview(.authorize) }
        case 1: if current && record.enabled { confirmStart() }
        case 2: stopHost()
        case 3: if current { prepareReview(.disable) }
        case 4: if current { prepareReview(.remove) }
        case 5: if current { navigationController?.pushViewController(PluginConfigurationController(record: record), animated: !UIAccessibility.isReduceMotionEnabled) }
        case 6: navigationController?.pushViewController(PluginLogsController(pluginID: record.identifier, pluginTitle: record.name), animated: !UIAccessibility.isReduceMotionEnabled)
        case 7: if current { exportPlugin() }
        case 8: if current { openUpdates() }
        case 9: if current && record.enabled { confirmReload() }
        default: break
        }
    }

    private func prepareReview(_ action: APPluginManagementAction) {
        let snapshot = record
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                let review = try await PluginManagementService.review(snapshot, action: action)
                try Task.checkCancellation()
                guard let self, navigationController?.topViewController === self else { return }
                navigationController?.pushViewController(PluginReviewController(review: review), animated: !UIAccessibility.isReduceMotionEnabled)
            } catch {
                self?.current = false
                self?.hint = "未能准备确认，请重新读取：\(error.localizedDescription)"
            }
        }
    }
    private func confirmStart() {
        let snapshot = record
        let alert = UIAlertController(title: "启动本轮独立宿主？", message: "插件：\(snapshot.identifier)\n只运行当前已保存授权的固定摘要。隔离失败会拒绝执行；最多三十秒，不自动重启。生产工具和钩子始终逐次走原会话审批；界面交互只传本控件数据。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "启动本轮", style: .default) { [weak self] _ in self?.startHost(snapshot) })
        alert.loadViewIfNeeded()
        APPluginNativeSetProtectedRoot(alert.view, true)
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func startHost(_ snapshot: InstalledPlugin) {
        guard !busy else { return }
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                _ = try await PluginSupervisor.shared.start(snapshot)
                try Task.checkCancellation()
                self?.hint = "本轮宿主已就绪；工具与钩子仍须原会话逐次审批，原生界面只响应明确点击"
            } catch {
                self?.hint = "宿主未就绪或已撤销，不会自动重启：\(error.localizedDescription)"
            }
            await self?.readHostStatus()
        }
    }
    private func stopHost() {
        let identifier = record.identifier
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                try await PluginSupervisor.shared.stop(identifier)
                self?.hint = "本轮宿主已停止或没有实例；磁盘授权没有改变"
            } catch {
                self?.hint = "未确认原实例已回收；请重试停止，不能据此另建实例：\(error.localizedDescription)"
            }
            await self?.readHostStatus()
        }
    }
    @objc private dynamic func exportPlugin() {
        let snapshot = record
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                let artifact = try await PluginManagementService.export(snapshot)
                guard let self, !Task.isCancelled, navigationController?.topViewController === self else {
                    try await artifact.finish(); return
                }
                let sheet = UIActivityViewController(activityItems: [artifact.url], applicationActivities: nil)
                let anchor: UIView = tableView.cellForRow(at: IndexPath(row: 7, section: 4)) ?? self.view!
                sheet.popoverPresentationController?.sourceView = anchor
                sheet.popoverPresentationController?.sourceRect = anchor.bounds
                sheet.completionWithItemsHandler = { [weak self] _, _, _, _ in
                    Task { @MainActor in
                        do { try await artifact.finish() }
                        catch { self?.hint = "分享已结束，但本次导出回收未确认：\(error.localizedDescription)"; self?.tableView.reloadData() }
                    }
                }
                present(sheet, animated: !UIAccessibility.isReduceMotionEnabled)
                hint = "已导出本次校验的清单、脚本与面板原字节；不含授权、配置、私有数据或日志。"
            } catch { self?.hint = "未能导出：\(error.localizedDescription)" }
        }
    }
    @objc private dynamic func openUpdates() {
        let snapshot = record
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                let sourceURL = try await PluginStoreService.sourceURL(for: snapshot)
                try Task.checkCancellation()
                guard let self, navigationController?.topViewController === self else { return }
                navigationController?.pushViewController(PluginStoreController(pluginID: snapshot.identifier, sourceURL: sourceURL), animated: !UIAccessibility.isReduceMotionEnabled)
            } catch { self?.hint = "无法核对原安装源：\(error.localizedDescription)" }
        }
    }
    @objc private dynamic func confirmReload() {
        let snapshot = record
        let alert = UIAlertController(title: "热重载本摘要宿主？", message: "只针对当前已授权摘要 \(snapshot.reviewDigest)。先等待旧实例确认回收，再人工启动同一原生快照；清单或授权发生变化时拒绝，不自动重试。配置按本摘要重新读取。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "停止并重载本摘要", style: .default) { [weak self] _ in
            guard let self, !busy else { return }
            setBusy(true)
            operation = Task { [weak self] in
                defer { self?.setBusy(false); self?.operation = nil }
                do {
                    try await PluginSupervisor.shared.stop(snapshot.identifier)
                    try Task.checkCancellation()
                    _ = try await PluginSupervisor.shared.start(snapshot)
                    self?.hint = "本摘要新宿主已报告就绪；运行结果仍须查看真实日志，不改变磁盘授权。"
                } catch { self?.hint = "重载未就绪：\(error.localizedDescription)；不恢复或重试旧实例。" }
                await self?.readHostStatus()
            }
        })
        alert.loadViewIfNeeded()
        APPluginNativeSetProtectedRoot(alert.view, true)
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
}
