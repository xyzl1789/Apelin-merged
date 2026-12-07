import UIKit

@MainActor
final class PluginDetailController: TableController {
    private enum Section { case overview, settings, native, actions }
    private enum Action { case panel, htmlPanel, reload, logs, export, remove }
    private var record: InstalledPlugin
    private let editor: PluginConfigurationEditor
    private var toolsText = "运行状态尚未确认"
    private var hooksText = "运行状态尚未确认"
    private var lastError: String?
    private var current = false
    private var busy = false
    private var hint = "正在复核目录与授权"
    private var hostStatus = "尚未读取监督状态"
    private var operation: Task<Void, Never>?
    private var observer: Task<Void, Never>?

    init(record: InstalledPlugin) {
        self.record = record
        editor = PluginConfigurationEditor(record: record)
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定插件快照") }
    deinit { operation?.cancel(); observer?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        APPluginNativeSetProtectedRoot(view, true)
        title = record.name
        navigationItem.backButtonDisplayMode = .minimal
        editor.onChange = { [weak self] in
            guard let self else { return }
            updateMenu()
            tableView.reloadData()
        }
        updateMenu()
        NotificationCenter.default.addObserver(self, selector: #selector(reloadPluginInterfaceEntry), name: .apelinPluginUIChanged, object: nil)
    }
    @objc(apelin_reloadPluginInterfaceEntry) private dynamic func reloadPluginInterfaceEntry() {
        if isViewLoaded { tableView.reloadData() }
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !busy && !editor.busy { reloadRecord() }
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
        updateMenu()
        tableView.reloadData()
    }
    private func readHostStatus() async {
        let statuses = await PluginSupervisor.shared.status()
        let instances = await PluginSupervisor.shared.runningInstances()
        guard !Task.isCancelled else { return }
        let value = statuses.first { $0.identifier == record.identifier }
        let message = value.map { [$0.phase, $0.message].filter { !$0.isEmpty }.joined(separator: "：") } ?? "最近监测未持有运行实例；不会自动启动"
        var tools = "最近监测无运行实例"
        var hooks = "最近监测无运行实例"
        if let instance = instances.first(where: { $0.binding.pluginID == record.identifier && $0.binding.reviewDigest == record.reviewDigest && $0.binding.version == record.version }) {
            do {
                let names = try instance.tools().compactMap { $0["localName"]?.stringValue }
                tools = names.isEmpty ? "无" : names.joined(separator: ", ")
            } catch { tools = "工具描述未通过校验" }
            hooks = instance.hooks.isEmpty ? "无" : instance.hooks.map(\.rawValue).joined(separator: ", ")
        }
        let error = value?.phase == "等待回收" ? value?.message : nil
        if hostStatus != message || toolsText != tools || hooksText != hooks || lastError != error {
            hostStatus = message; toolsText = tools; hooksText = hooks; lastError = error
            tableView.reloadData()
        }
    }
    private func reloadRecord(result: String? = nil) {
        guard !busy, !editor.busy else { return }
        current = false
        let identifier = record.identifier
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                let value = try await PluginManagementService.snapshot(identifier)
                try Task.checkCancellation()
                guard let self else { return }
                if let value {
                    record = value; current = true; hint = result ?? "已重新校验当前快照"
                    title = value.name
                    editor.reload(value)
                } else { hint = result.map { $0 + "\n" } ?? ""; hint += "该插件已经不存在，原快照仅供查看；仍可停止遗留宿主" }
                await readHostStatus()
            } catch is CancellationError {
                self?.hint = "读取已取消，请重新读取"
            } catch {
                self?.hint = "回读失败，原快照仅供查看：\(error.localizedDescription)"
            }
        }
    }

    private var sections: [Section] {
        var values: [Section] = [.overview]
        if editor.hasSettings { values.append(.settings) }
        if record.capabilities.contains("native") { values.append(.native) }
        values.append(.actions)
        return values
    }
    private var actions: [Action] {
        var values: [Action] = []
        if record.capabilities.contains("ui.register") { values.append(.panel) }
        if record.native.manifest["ui"] != nil { values.append(.htmlPanel) }
        values += [.reload, .logs, .export, .remove]
        return values
    }
    override func numberOfSections(in _: UITableView) -> Int { sections.count }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sections[section] {
        case .overview: return lastError == nil ? 4 : 5
        case .settings: return editor.rowCount
        case .native: return 1
        case .actions: return actions.count
        }
    }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sections[section] {
        case .overview: return "信息"
        case .settings: return "配置"
        case .native: return "原生能力"
        case .actions: return "操作"
        }
    }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch sections[section] {
        case .overview:
            let capabilities = record.capabilities.map { "\($0)：\(PluginManagementPresentation.capability($0))" }.joined(separator: "\n")
            return "作者自述：\(record.author.isEmpty ? "未提供" : record.author)\n\(record.summary)\n完整审核摘要：\n\(record.reviewDigest)\n授权修订：\(record.native.authorizationRevision)\n\(current ? (record.enabled ? "本摘要及完整能力授权已保存" : "未授权／已停用") : "旧快照仅供查看，不能用作授权")\n声明能力（不代表可信）：\n\(capabilities.isEmpty ? "无" : capabilities)\n\(hostStatus)\n\(hint)"
        case .settings: return editor.hint
        case .native: return "总开关\(PluginNativeCoordinator.shared.permissions.isMasterEnabled ? "已开启" : "已关闭")；本行授权绑定上方完整摘要及启用修订。变更必须再次确认，并先撤销、回滚和回收旧实例；失败不恢复旧实例，也不自动启动。"
        case .actions: return PluginManagementPresentation.runtimeBoundary + " 停止本轮宿主不撤销磁盘授权；额外审核及启停操作位于右上菜单。"
        }
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch sections[indexPath.section] {
        case .overview:
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            var content = UIListContentConfiguration.valueCell()
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.numberOfLines = 0
            switch indexPath.row {
            case 0: content.text = "标识符"; content.secondaryText = record.identifier
            case 1: content.text = "版本"; content.secondaryText = record.version
            case 2: content.text = "工具"; content.secondaryText = toolsText
            case 3: content.text = "钩子"; content.secondaryText = hooksText
            default: content.text = "最近错误"; content.secondaryText = lastError; content.secondaryTextProperties.color = .systemRed
            }
            cell.contentConfiguration = content
            cell.selectionStyle = .none
            return cell
        case .settings: return editor.cell(at: indexPath.row, enabled: current && !busy)
        case .native: return nativePermissionCell()
        case .actions:
            let action = actions[indexPath.row]
            let title: String
            let symbol: String
            let enabled: Bool
            switch action {
            case .panel: title = "打开插件原生界面"; symbol = "rectangle.on.rectangle"; enabled = PluginUISlotManager.shared.canInteract
            case .htmlPanel: title = "打开插件面板"; symbol = "rectangle.on.rectangle"; enabled = PluginUISlotManager.shared.canInteract && PluginUISlotManager.shared.instances.contains { $0.binding.pluginID == record.identifier }
            case .reload: title = "热重载插件…"; symbol = "arrow.clockwise"; enabled = current && record.enabled
            case .logs: title = "查看插件日志"; symbol = "doc.text.magnifyingglass"; enabled = true
            case .export: title = "导出插件 ZIP…"; symbol = "square.and.arrow.up"; enabled = current
            case .remove: title = "卸载插件…"; symbol = "trash"; enabled = current
            }
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            var content = UIListContentConfiguration.cell()
            content.text = title; content.image = UIImage(systemName: symbol)
            content.textProperties.numberOfLines = 0
            if action == .remove { content.textProperties.color = .systemRed; content.imageProperties.tintColor = .systemRed }
            else if action == .panel || action == .htmlPanel || action == .reload { content.textProperties.color = .tintColor }
            cell.contentConfiguration = content
            cell.isUserInteractionEnabled = enabled && !busy && !editor.busy
            cell.selectionStyle = cell.isUserInteractionEnabled ? .default : .none
            return cell
        }
    }
    private func nativePermissionCell() -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        var content = UIListContentConfiguration.cell()
        content.text = "授予原生能力"
        content.secondaryText = "检查、修改、动画与受限钩子；撤权先回滚全部修改。"
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        cell.isAccessibilityElement = false
        let toggle = UISwitch()
        let permissions = PluginNativeCoordinator.shared.permissions
        toggle.isOn = current && permissions.hasGrant(for: record.native)
        toggle.isEnabled = current && record.enabled && !busy && !editor.busy
        toggle.accessibilityLabel = "授予原生能力"
        toggle.addAction(UIAction { [weak self, weak toggle] _ in
            guard let self, let toggle, current, !busy, !editor.busy else { return }
            let granted = toggle.isOn
            toggle.setOn(permissions.hasGrant(for: record.native), animated: !UIAccessibility.isReduceMotionEnabled)
            let snapshot = record
            setBusy(true)
            PluginNativePermissionController.presentGrantChange(granted, record: snapshot, from: self) { [weak self] message in
                guard let self else { return }
                hint = message
                current = false
                setBusy(false)
                reloadRecord(result: message)
            }
        }, for: .valueChanged)
        cell.accessoryView = toggle
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard !busy, !editor.busy else { return }
        switch sections[indexPath.section] {
        case .overview, .native: break
        case .settings:
            guard current else { return }
            editor.select(at: indexPath.row, from: self, anchor: tableView.cellForRow(at: indexPath))
        case .actions:
            switch actions[indexPath.row] {
            case .panel: PluginUISlotManager.shared.openPanel(pluginID: record.identifier, from: self)
            case .htmlPanel:
                if let instance = PluginUISlotManager.shared.instances.first(where: { $0.binding.pluginID == record.identifier }) {
                    PluginUISlotManager.shared.openHTMLPanel(binding: instance.binding, from: self)
                }
            case .reload: if current && record.enabled { confirmReload() }
            case .logs: navigationController?.pushViewController(PluginLogsController(pluginID: record.identifier, pluginTitle: record.name), animated: !UIAccessibility.isReduceMotionEnabled)
            case .export: if current { exportPlugin() }
            case .remove: if current { prepareReview(.remove) }
            }
        }
    }
    private func updateMenu() {
        let unavailable: UIMenuElement.Attributes = busy || editor.busy ? [.disabled] : []
        let editable: UIMenuElement.Attributes = busy || editor.busy || !current ? [.disabled] : []
        let runnable: UIMenuElement.Attributes = busy || editor.busy || !current || !record.enabled ? [.disabled] : []
        let menu = UIMenu(children: [
            UIAction(title: "重新读取", image: UIImage(systemName: "arrow.clockwise"), attributes: unavailable) { [weak self] _ in self?.reloadRecord() },
            UIAction(title: "审核并保存本摘要授权…", attributes: editable) { [weak self] _ in self?.prepareReview(.authorize) },
            UIAction(title: "本轮启动宿主…", attributes: runnable) { [weak self] _ in self?.confirmStart() },
            UIAction(title: "停止本轮宿主", attributes: unavailable) { [weak self] _ in self?.stopHost() },
            UIAction(title: "撤销授权并停用…", attributes: editable.union(.destructive)) { [weak self] _ in self?.prepareReview(.disable) },
            UIAction(title: "独立配置页", attributes: editable) { [weak self] _ in
                guard let self else { return }
                navigationController?.pushViewController(PluginConfigurationController(record: record), animated: !UIAccessibility.isReduceMotionEnabled)
            },
            UIAction(title: "检查在线更新…", attributes: editable) { [weak self] _ in self?.openUpdates() }
        ])
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: menu)
        navigationItem.rightBarButtonItem?.accessibilityLabel = "插件详情操作"
    }

    private func prepareReview(_ action: APPluginManagementAction) {
        guard !busy, !editor.busy, current else { return }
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
        guard !busy, !editor.busy, current, record.enabled else { return }
        let snapshot = record
        let alert = UIAlertController(title: "启动本轮独立宿主？", message: "插件：\(snapshot.identifier)\n只运行当前已保存授权的固定摘要。隔离失败会拒绝执行；持续实例由监督器管理，每次执行保留硬预算，失败不自动重启。生产工具和钩子始终逐次走原会话审批；界面交互只传本控件数据。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "启动本轮", style: .default) { [weak self] _ in self?.startHost(snapshot) })
        alert.loadViewIfNeeded()
        APPluginNativeSetProtectedRoot(alert.view, true)
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func startHost(_ snapshot: InstalledPlugin) {
        guard !busy, !editor.busy else { return }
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
        guard !busy, !editor.busy else { return }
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
        guard !busy, !editor.busy, current else { return }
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
                let anchor: UIView = self.view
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
        guard !busy, !editor.busy, current else { return }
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
        guard !busy, !editor.busy, current, record.enabled else { return }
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
