import UIKit

/// 内置资源始终保留；恢复只删除经确认的官方覆盖快照，不迁移或清理用户角色。
@MainActor
final class PetBuiltinController: TableController {
    private struct Row: Equatable { let id: Int; let title: String; let value: String; var actionable = false; var selected = false }
    private lazy var dataSource = TableDataSource<Int, Int, Row>(tableView: tableView, identifier: { $0.id }) { _, _, row in
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title; content.secondaryText = row.value
        content.textProperties.numberOfLines = 0; content.secondaryTextProperties.numberOfLines = 0
        if row.id == 2 { content.textProperties.color = .systemRed }
        cell.contentConfiguration = content
        cell.selectionStyle = row.actionable ? .default : .none
        cell.accessoryType = row.id == 3 && row.actionable ? .disclosureIndicator : row.selected ? .checkmark : .none
        cell.isUserInteractionEnabled = row.actionable
        if row.id == 1 {
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = row.title
            cell.accessibilityValue = row.value
            cell.accessibilityTraits = row.selected ? [.button, .selected] : .button
        }
        return cell
    }
    private let identifier: String
    private let name: String
    private let didUpdate: () -> Void
    private var record: PetStoreInstalled?
    @objc private dynamic var current = false
    @objc private dynamic var busy = false
    @objc private dynamic var hint = "正在核对官方覆盖"
    private var operation: Task<Void, Never>?

    init(identifier: String, name: String, didUpdate: @escaping () -> Void) {
        self.identifier = identifier; self.name = name; self.didUpdate = didUpdate
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定内置角色") }
    deinit { operation?.cancel() }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = name
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "重新读取", primaryAction: UIAction { [weak self] _ in self?.reloadRecord() })
        dataSource.footerTitle = { _ in "官方覆盖与普通外部角色分开审核和保存。恢复后仍选中同一内置角色，只改用应用内资源；不删除旧外部角色、不改总开关、不自动开启主应用保活。" }
    }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); if !busy { reloadRecord() } }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }
    @objc private dynamic func updateRows() {
        dataSource.update([(0, [
            Row(id: 0, title: identifier, value: hint),
            Row(id: 1, title: "使用此角色", value: "不改变桌宠总开关", actionable: !busy && current, selected: LPLoadAvatarID() == identifier),
            Row(id: 2, title: "恢复应用内原版…", value: record.map { "移除本地官方覆盖 \($0.version)" } ?? "当前使用应用内原版，无覆盖可移除", actionable: !busy && current && record != nil),
            Row(id: 3, title: "在 LurosPets 检查更新", value: "下载和安装分别确认", actionable: !busy)
        ])], reconfigure: false)
        navigationItem.rightBarButtonItem?.isEnabled = !busy
    }
    @objc private dynamic func reloadRecord() {
        guard !busy else { return }
        busy = true; updateRows()
        operation = Task { [weak self, identifier] in
            do {
                let listing = try await PetStoreService.officialListing()
                try Task.checkCancellation()
                guard let self else { return }
                record = listing.records.first { $0.identifier == identifier }
                current = true
                hint = record.map { "官方本地覆盖 · \($0.version)" } ?? "应用内原版"
                if !listing.warnings.isEmpty { hint += "\n" + listing.warnings.joined(separator: "\n") }
            } catch {
                self?.current = false
                self?.hint = "未能核对：\(error.localizedDescription)。旧快照不可用于恢复，请重新读取。"
            }
            self?.operation = nil; self?.busy = false; self?.updateRows()
        }
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard !busy, let row = dataSource.value(at: indexPath), row.actionable else { return }
        switch row.id {
        case 1:
            let saved = LPSaveAvatarID(identifier)
            didUpdate(); updateRows()
            if !saved || LPLoadAvatarID() != identifier { presentNotice(title: "未确认角色选择", message: "偏好同步未确认成功，请重新读取。桌宠总开关未改变。") }
        case 2: if let record { confirmRestore(record) }
        case 3: navigationController?.pushViewController(PetStoreController(didUpdate: didUpdate), animated: !UIAccessibility.isReduceMotionEnabled)
        default: break
        }
    }
    private func confirmRestore(_ record: PetStoreInstalled) {
        let alert = UIAlertController(title: "恢复应用内原版？", message: "将移除“\(record.name)”的官方本地覆盖 \(record.version)。只操作本次确认的目录身份和固定内容；期间目标变化会拒绝。\n内建角色与其它角色包保持原样，当前角色选择不变。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "恢复原版", style: .destructive) { [weak self] _ in self?.restore(record) })
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func restore(_ record: PetStoreInstalled) {
        guard !busy, current else { return }
        busy = true; current = false; updateRows()
        operation = Task { [weak self] in
            do {
                try await PetStoreService.restore(record)
                self?.hint = "官方覆盖已移除并回读，恢复应用内原版"
            } catch {
                self?.hint = "恢复结果未确认，请重新读取"
                self?.presentNotice(title: "未能确认恢复", message: "\(error.localizedDescription)\n发布后的错误可能已改变覆盖，不能按旧快照重试。")
            }
            LPClearExternalAvatarCache(); LPNotifyPetAppearanceChanged()
            self?.didUpdate()
            self?.operation = nil; self?.busy = false
            self?.reloadRecord()
        }
    }
}
