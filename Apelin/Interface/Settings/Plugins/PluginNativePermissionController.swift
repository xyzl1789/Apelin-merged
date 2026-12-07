import UIKit

/// 人工原生授权页及可复用确认入口；脚本、商店与运行日志不能改变这些开关。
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
        APPluginNativeSetProtectedRoot(view, true)
        title = "原生能力授权"
        // 整棵授权树不得被其他插件枚举、覆盖、订阅或 hook。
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
    @objc private dynamic func reloadPermissions(result: String? = nil) {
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
                hint = result ?? "额外授权绑定完整审核摘要和本次启用修订；保存授权不会启动插件。"
            } catch {
                self?.hint = (result.map { $0 + "\n" } ?? "") + "读取未确认，旧列表只供查看：\(error.localizedDescription)"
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
        changeGrant(record.enabled && !permissions.hasGrant(for: record.native), record: record)
    }
    @objc private dynamic func changeMaster(_ enabled: Bool) {
        guard !busy else { return }
        setBusy(true)
        Self.presentMasterChange(enabled, from: self) { [weak self] message in self?.finishPresentation(message) }
    }
    private func changeGrant(_ granted: Bool, record: InstalledPlugin) {
        guard !busy, current else { return }
        setBusy(true)
        Self.presentGrantChange(granted, record: record, from: self) { [weak self] message in self?.finishPresentation(message) }
    }
    @objc private dynamic func finishPresentation(_ message: String) {
        hint = message
        current = false
        setBusy(false)
        reloadPermissions(result: message)
    }

    /// 主开关的唯一 UI 写入口；开启、关闭均先由受保护确认框取得本次人工操作。
    @objc dynamic static func presentMasterChange(_ enabled: Bool, from presenter: UIViewController, didFinish: @escaping (String) -> Void) {
        presentChange(
            title: String(localized: "Native Capability"),
            message: String(localized: "Allow granted plugins to inspect and modify the interface"),
            actionTitle: enabled ? String(localized: "On") : String(localized: "Off"),
            destructive: !enabled, from: presenter, didFinish: didFinish
        ) { await performMasterChange(enabled) }
    }

    /// 单项授权唯一 UI 写入口；调用者不能传入另一份摘要或启用修订代替原生记录。
    static func presentGrantChange(_ granted: Bool, record: InstalledPlugin, from presenter: UIViewController, didFinish: @escaping (String) -> Void) {
        presentChange(
            title: String(localized: "Grant Native Access"),
            message: "\(record.name)\n\(record.identifier) · \(record.version)\n\(record.reviewDigest)\n\(record.native.authorizationRevision)\n\n" + String(localized: "Inspect, modify, animate and hook. Revoking restores everything."),
            actionTitle: granted ? String(localized: "On") : String(localized: "Off"),
            destructive: !granted, from: presenter, didFinish: didFinish
        ) { await performGrantChange(granted, record: record) }
    }

    private static func presentChange(title: String, message: String, actionTitle: String, destructive: Bool, from presenter: UIViewController, didFinish: @escaping (String) -> Void, perform: @escaping @MainActor () async -> (message: String, error: String?)) {
        let pending = PluginNativePermissionPresentation(didFinish: didFinish, onError: { [weak presenter] message in
            presenter?.presentNotice(title: "Plugin Error", message: message)
        })
        guard presenter.isViewLoaded, presenter.viewIfLoaded?.window != nil,
              !presenter.isBeingDismissed, !presenter.isMovingFromParent,
              presenter.presentedViewController == nil else {
            pending.cancel("无法显示原生授权确认，请返回可见页面再试；未修改权限。")
            return
        }
        // 行内入口不要求 presenter 是本页，但必须同样保护整棵授权树。
        APPluginNativeSetProtectedRoot(presenter.view, true)
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in
            pending.cancel("已取消原生授权变更；未修改权限，也未启动插件。")
        })
        alert.addAction(UIAlertAction(title: actionTitle, style: destructive ? .destructive : .default) { [weak alert] _ in
            guard let alert else { pending.cancel(""); return }
            pending.begin {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    alert.dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { continuation.resume() }
                }
                return await perform()
            }
        })
        alert.loadViewIfNeeded()
        APPluginNativeSetProtectedRoot(alert.view, true)
        presenter.present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
        // UIKit 未完成呈现、父页面退出或外部关闭时也结束一次；不把关闭当成确认。
        // 确认后监测立即退出，事务独立完成回读，页面消失不提前报告取消。
        Task { @MainActor [weak presenter, weak alert] in
            while pending.awaitingConfirmation {
                do { try await Task.sleep(for: .milliseconds(400)) }
                catch {
                    if pending.awaitingConfirmation { pending.cancel("授权确认等待已取消；未修改权限。") }
                    return
                }
                guard pending.awaitingConfirmation else { return }
                guard let presenter, let alert, presenter.viewIfLoaded?.window != nil,
                      !presenter.isBeingDismissed,
                      presenter.presentedViewController === alert || alert.presentingViewController != nil || alert.isBeingPresented else {
                    pending.cancel("原生授权确认已关闭或未能显示；未修改权限。")
                    return
                }
            }
        }
    }

    // 以下是原权限页迁出的单一事务实现；私有且只能从确认框的操作闭包进入。
    private static func performMasterChange(_ enabled: Bool) async -> (message: String, error: String?) {
        // 先关闭所有旧 gate；失败也不把已回滚实例自动恢复。
        PluginNativeCoordinator.shared.revokeAll()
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
            if failures.isEmpty { return ("总开关写后回读已确认；旧原生实例已撤销，没有自动启动。", nil) }
            let details = failures.joined(separator: "；")
            return ("总开关已保存，原生修改已撤销；以下宿主回收尚未确认：\(details)", details)
        } catch { return ("总开关写入或核对未确认，旧原生实例不会恢复：\(error.localizedDescription)", error.localizedDescription) }
    }
    private static func performGrantChange(_ granted: Bool, record: InstalledPlugin) async -> (message: String, error: String?) {
        PluginNativeCoordinator.shared.revoke(identifier: record.identifier)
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
                    do {
                        guard let verified = try await PluginManagementService.snapshot(record.identifier),
                              verified.enabled, verified.reviewDigest == actual.reviewDigest,
                              verified.native.authorizationRevision == actual.native.authorizationRevision else {
                            throw PluginManagementDataFailure.missingRecord
                        }
                    } catch {
                        // 二次核验抛错也撤销刚写的授权，不只处理不匹配的正常返回。
                        try await MainActor.run { try PluginNativeCoordinator.shared.permissions.removeGrant(for: record.identifier) }
                        throw error
                    }
                } else {
                    try await MainActor.run { try PluginNativeCoordinator.shared.permissions.removeGrant(for: record.identifier) }
                }
            }
            return (granted ? "本摘要及启用修订的原生授权已保存；插件没有自动启动。" : "此插件原生授权已撤销，旧实例已回收；没有删除插件或私有数据。", nil)
        } catch { return ("操作未确认，原实例保持撤销且不会自动恢复：\(error.localizedDescription)", error.localizedDescription) }
    }
}

/// 呈现与确认的单次门闩；只在主线程改变状态，不把取消当成保存，也不重复完成。
@MainActor
private final class PluginNativePermissionPresentation: NSObject {
    private enum Phase { case waiting, running, finished }
    private var phase: Phase = .waiting
    @objc private dynamic var didFinish: ((String) -> Void)?
    private var onError: ((String) -> Void)?
    @objc dynamic var awaitingConfirmation: Bool { phase == .waiting }

    init(didFinish: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
        self.didFinish = didFinish
        self.onError = onError
        super.init()
    }
    func begin(_ perform: @escaping @MainActor () async -> (message: String, error: String?)) {
        guard phase == .waiting, didFinish != nil else { return }
        phase = .running
        Task { @MainActor in
            let result = await perform()
            let reportError = onError
            finish(result.message)
            if let error = result.error { reportError?(error) }
        }
    }
    @objc dynamic func cancel(_ message: String) {
        guard phase == .waiting else { return }
        finish(message)
    }
    @objc private dynamic func finish(_ message: String) {
        guard let callback = didFinish else { return }
        didFinish = nil
        onError = nil
        phase = .finished
        callback(message)
    }
}
