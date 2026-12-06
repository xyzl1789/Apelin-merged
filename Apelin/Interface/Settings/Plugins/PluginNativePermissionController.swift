import UIKit

/// 原生授权只由本页人工操作；脚本、商店与运行日志不能改变这些开关。
@MainActor
final class PluginNativePermissionController: TableController {
    private var records: [InstalledPlugin] = []
    private var warnings: [String] = []
    private var hint = "正在核对声明原生能力的插件"
    private var current = false
    private var busy = false
    private var operation: Task<Void, Never>?
    private var permissions: APPluginNativePermissions { PluginNativeCoordinator.shared.permissions }

    init() { super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用插件原生授权入口") }
    deinit { operation?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "原生能力授权"
        // 整棵授权树不得被其他插件枚举、覆盖、订阅或 hook。
        APPluginNativeSetProtectedRoot(view, true)
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "重新读取", primaryAction: UIAction { [weak self] _ in self?.reloadPermissions() })
        reloadPermissions()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if current && !busy { reloadPermissions() }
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
    private func reloadPermissions() {
        guard !busy else { return }
        current = false
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                let listing = try await PluginManagementService.listing()
                try Task.checkCancellation()
                guard let self else { return }
                records = listing.records.filter { $0.capabilities.contains("native") }
                warnings = listing.warnings
                current = true
                hint = "额外授权绑定完整审核摘要和本次启用修订；保存授权不会启动插件。"
            } catch {
                self?.hint = "读取未确认，旧列表只供查看：\(error.localizedDescription)"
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
        case 1: return "逐插件人工授权"
        case 2: return "保留的未载入条目"
        default: return nil
        }
    }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0:
            return "原生能力允许插件读取本应用允许的界面树、修改视图或图层，并注册事件与受限视觉方法 hook。认证、密码和批准界面不开放。总开关默认关闭，关闭会立即撤销并回滚现有原生修改，不会清空其他插件的数据。"
        case 1:
            return "插件须先经过固定字节审核并启用，再单独确认本页原生授权。换包、摘要或启用修订变化不继承旧授权。开启总开关不等于批量授权；授权后仍须人工启动插件。撤权先关闭实例栅栏并回滚，再回收原宿主。"
        default:
            return "未识别记录保留在原处；不会为得到整齐列表而重写或删除。"
        }
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            guard indexPath.row == 0 else { return PluginManagementPresentation.cell("授权状态", detail: hint) }
            let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
            var content = UIListContentConfiguration.subtitleCell()
            content.text = "允许插件使用原生能力"
            content.secondaryText = "总开关；不授予任何单项权限，也不启动插件"
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.numberOfLines = 0
            cell.contentConfiguration = content
            cell.selectionStyle = .none
            let toggle = UISwitch()
            toggle.isOn = permissions.isMasterEnabled
            toggle.isEnabled = !busy
            toggle.accessibilityLabel = "允许插件使用原生能力"
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                guard let self, let toggle else { return }
                let enabled = toggle.isOn
                toggle.setOn(permissions.isMasterEnabled, animated: !UIAccessibility.isReduceMotionEnabled)
                changeMaster(enabled)
            }, for: .valueChanged)
            cell.accessoryView = toggle
            return cell
        }
        if indexPath.section == 2 { return PluginManagementPresentation.cell("未载入", detail: warnings[indexPath.row]) }
        guard !records.isEmpty else { return PluginManagementPresentation.cell("尚无声明 native 能力的插件") }
        let record = records[indexPath.row]
        let granted = permissions.hasGrant(for: record.native)
        let state = !record.enabled ? "请先审核并启用当前版本" : granted ? "本摘要、本次启用修订已获原生授权" : "当前无有效原生授权"
        return PluginManagementPresentation.cell(record.name, detail: "\(record.identifier) · \(record.version)\n\(state)", action: true, enabled: current && !busy)
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard indexPath.section == 1, current, !busy, records.indices.contains(indexPath.row) else { return }
        let record = records[indexPath.row]
        let alert = UIAlertController(title: record.name, message: "\(record.identifier) · \(record.version)\n完整审核摘要：\n\(record.reviewDigest)\n启用修订：\(record.native.authorizationRevision)\n原生授权不是运行授权，提交前会回收原实例并再次核对真实记录。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        if record.enabled {
            alert.addAction(UIAlertAction(title: "单独授权此摘要", style: .default) { [weak self] _ in self?.changeGrant(true, record: record) })
        }
        alert.addAction(UIAlertAction(title: "撤销此插件原生授权", style: .destructive) { [weak self] _ in self?.changeGrant(false, record: record) })
        presentProtected(alert)
    }
    private func presentProtected(_ alert: UIAlertController) {
        alert.loadViewIfNeeded()
        APPluginNativeSetProtectedRoot(alert.view, true)
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func changeMaster(_ enabled: Bool) {
        guard !busy else { return }
        if enabled {
            let alert = UIAlertController(title: "开启原生能力总开关？", message: "只允许已单独确认的当前摘要使用受限原生能力；不授权其他插件、不启动任何实例。授权与认证页面始终不开放。", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel))
            alert.addAction(UIAlertAction(title: "确认开启总开关", style: .default) { [weak self] _ in self?.saveMaster(true) })
            presentProtected(alert)
        } else { saveMaster(false) }
    }
    private func saveMaster(_ enabled: Bool) {
        guard !busy else { return }
        // 先关闭所有旧 gate；失败也不把已回滚实例自动恢复。
        PluginNativeCoordinator.shared.revokeAll()
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                try PluginNativeCoordinator.shared.permissions.setMasterEnabled(enabled)
                let statuses = await PluginSupervisor.shared.status()
                let catalog = try await PluginManagementService.listing()
                let identifiers = Set(catalog.records.filter { $0.capabilities.contains("native") }.map(\.identifier))
                var failures: [String] = []
                for status in statuses where identifiers.contains(status.identifier) {
                    do { try await PluginSupervisor.shared.stop(status.identifier) }
                    catch { failures.append("\(status.identifier)：\(error.localizedDescription)") }
                }
                self?.hint = failures.isEmpty ? "总开关写后回读已确认；旧原生实例已撤销，没有自动启动。" : "总开关已保存，原生修改已撤销；以下宿主回收尚未确认：\(failures.joined(separator: "；"))"
            } catch { self?.hint = "总开关写入或核对未确认，旧原生实例不会恢复：\(error.localizedDescription)" }
        }
    }
    private func changeGrant(_ granted: Bool, record: InstalledPlugin) {
        guard !busy, current else { return }
        PluginNativeCoordinator.shared.revoke(identifier: record.identifier)
        setBusy(true)
        operation = Task { [weak self] in
            defer { self?.setBusy(false); self?.operation = nil }
            do {
                // 撤权不以成功回收子进程为前提；停止失败也不能保留可重新使用的授权。
                if !granted { try PluginNativeCoordinator.shared.permissions.removeGrant(for: record.identifier) }
                try await PluginSupervisor.shared.withStoppedPlugin(record.identifier) {
                    if granted {
                        guard let actual = try await PluginManagementService.snapshot(record.identifier),
                              actual.enabled, actual.reviewDigest == record.reviewDigest,
                              actual.native.authorizationRevision == record.native.authorizationRevision,
                              actual.capabilities.contains("native") else { throw PluginManagementDataFailure.missingRecord }
                        try Task.checkCancellation()
                        try await MainActor.run { try PluginNativeCoordinator.shared.permissions.setGranted(true, for: actual.native) }
                        guard let verified = try await PluginManagementService.snapshot(record.identifier),
                              verified.enabled, verified.reviewDigest == actual.reviewDigest,
                              verified.native.authorizationRevision == actual.native.authorizationRevision else {
                            try await MainActor.run { try PluginNativeCoordinator.shared.permissions.removeGrant(for: record.identifier) }
                            throw PluginManagementDataFailure.missingRecord
                        }
                    } else {
                        try await MainActor.run { try PluginNativeCoordinator.shared.permissions.removeGrant(for: record.identifier) }
                    }
                }
                self?.hint = granted ? "本摘要及启用修订的原生授权已保存；插件没有自动启动。" : "此插件原生授权已撤销，旧实例已回收；没有删除插件或私有数据。"
            } catch { self?.hint = "操作未确认，原实例保持撤销且不会自动恢复：\(error.localizedDescription)" }
        }
    }
}
