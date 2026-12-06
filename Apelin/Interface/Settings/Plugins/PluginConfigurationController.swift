import ApelinCore
import UIKit

@MainActor
final class PluginConfigurationController: TableController {
    private let record: InstalledPlugin
    private var snapshot: PluginConfigurationSnapshot?
    @objc private dynamic var hint = "正在核对清单与配置"
    @objc private dynamic var busy = false
    private var operation: Task<Void, Never>?
    init(record: InstalledPlugin) { self.record = record; super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定配置所属的固定插件快照") }
    deinit { operation?.cancel() }
    override func viewDidLoad() {
        super.viewDidLoad(); title = "插件配置"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "重新读取", primaryAction: UIAction { [weak self] _ in self?.reloadConfiguration() })
        reloadConfiguration()
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }
    @objc private dynamic func reloadConfiguration() {
        guard !busy else { return }
        busy = true; snapshot = nil; tableView.reloadData()
        let record = record
        operation = Task { [weak self] in
            defer { self?.busy = false; self?.operation = nil; self?.tableView.reloadData() }
            do {
                let result = try await PluginManagementService.configuration(record)
                try Task.checkCancellation()
                self?.snapshot = result
                self?.hint = "只编辑本摘要声明的配置；保存不改变权限，也不启动插件。"
            } catch { self?.hint = "配置不可编辑：\(error.localizedDescription)" }
        }
    }
    override func numberOfSections(in _: UITableView) -> Int { 2 }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int { section == 0 ? 1 : max(1, snapshot?.descriptors.count ?? 0) }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? { section == 1 ? "清单声明的配置" : nil }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 1 ? "配置按插件标识及原始审核摘要分开保存；新摘要不自动沿用旧值。未知历史字段和其他摘要保留。变更只通知现有实例重新读取，不自动重载或启动。" : nil
    }
    private func display(_ value: JSONValue?) -> String {
        switch value {
        case let .string(text): return text
        case let .number(number): return String(number)
        case let .bool(value): return value ? "开启" : "关闭"
        default: return "未设置"
        }
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard indexPath.section == 1 else { return PluginManagementPresentation.cell("配置状态", detail: hint) }
        guard let snapshot, snapshot.descriptors.indices.contains(indexPath.row) else { return PluginManagementPresentation.cell("此插件没有可编辑的清单配置") }
        let descriptor = snapshot.descriptors[indexPath.row]
        let value = snapshot.values[descriptor.key] ?? descriptor.defaultValue
        if descriptor.type == .boolean {
            let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
            var content = UIListContentConfiguration.subtitleCell()
            content.text = descriptor.displayTitle; content.secondaryText = descriptor.summary
            content.textProperties.numberOfLines = 0; content.secondaryTextProperties.numberOfLines = 0
            cell.contentConfiguration = content; cell.selectionStyle = .none
            let toggle = UISwitch(); toggle.isOn = value?.boolValue ?? false; toggle.isEnabled = !busy
            toggle.accessibilityLabel = descriptor.displayTitle
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                guard let toggle else { return }
                self?.save(snapshot, key: descriptor.key, value: .bool(toggle.isOn))
            }, for: .valueChanged)
            cell.accessoryView = toggle
            return cell
        }
        return PluginManagementPresentation.cell(descriptor.displayTitle, detail: "\(display(value))\n\(descriptor.summary)", action: true, enabled: !busy)
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard indexPath.section == 1, !busy, let snapshot, snapshot.descriptors.indices.contains(indexPath.row) else { return }
        let descriptor = snapshot.descriptors[indexPath.row]
        guard descriptor.type != .boolean else { return }
        if descriptor.type == .select {
            let sheet = UIAlertController(title: descriptor.displayTitle, message: descriptor.summary, preferredStyle: .actionSheet)
            for option in descriptor.options ?? [] {
                sheet.addAction(UIAlertAction(title: option.title, style: .default) { [weak self] _ in self?.save(snapshot, key: descriptor.key, value: .string(option.value)) })
            }
            sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
            sheet.popoverPresentationController?.sourceView = tableView.cellForRow(at: indexPath) ?? view
            sheet.popoverPresentationController?.sourceRect = tableView.cellForRow(at: indexPath)?.bounds ?? view.bounds
            present(sheet, animated: !UIAccessibility.isReduceMotionEnabled)
            return
        }
        let alert = UIAlertController(title: descriptor.displayTitle, message: descriptor.summary, preferredStyle: .alert)
        alert.addTextField {
            $0.text = self.display(snapshot.values[descriptor.key] ?? descriptor.defaultValue)
            $0.accessibilityLabel = descriptor.displayTitle; $0.autocorrectionType = .no
            if descriptor.type == .number { $0.keyboardType = .numbersAndPunctuation }
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
            let text = alert?.textFields?.first?.text ?? ""
            if descriptor.type == .number {
                guard let value = Double(text), value.isFinite else {
                    self?.hint = "请输入有限数字；没有把无效数字保存成文本。"; self?.tableView.reloadData(); return
                }
                self?.save(snapshot, key: descriptor.key, value: .number(value))
            } else { self?.save(snapshot, key: descriptor.key, value: .string(text)) }
        })
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func save(_ snapshot: PluginConfigurationSnapshot, key: String, value: JSONValue) {
        guard !busy else { return }
        busy = true; tableView.reloadData()
        operation = Task { [weak self] in
            defer { self?.busy = false; self?.operation = nil; self?.tableView.reloadData() }
            do {
                let result = try await PluginManagementService.saveConfiguration(snapshot, key: key, value: value)
                self?.snapshot = result; self?.hint = "配置写后回读已确认；未改变授权或启动插件。"
            } catch {
                self?.snapshot = nil; self?.hint = "保存未确认：\(error.localizedDescription)；请重新读取实际配置。"
            }
        }
    }
}
