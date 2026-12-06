import UIKit
import UniformTypeIdentifiers

/// 选择与导入均不打开桌宠总开关。列表读取失败保留上一份结果，写操作再核对目标。
@MainActor
final class PetPackController: TableController {
    private static let builtinIDs = ["builtin.cat", "builtin.girl", "builtin.pony", "builtin.whale"]
    private static let builtinNames = ["像素猫", "像素少女", "小马", "鲸鱼"]
    private let didUpdate: () -> Void
    private var records: [InstalledPetPack] = []
    private var builtinOverrides: [PetStoreInstalled] = []
    @objc private dynamic var warnings: [String] = []
    @objc private dynamic var hint = "正在读取角色包"
    @objc private dynamic var busy = false
    private var operation: Task<Void, Never>?

    init(didUpdate: @escaping () -> Void) {
        self.didUpdate = didUpdate
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定角色更新回调") }
    deinit { operation?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "角色与角色包"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "重新读取", primaryAction: UIAction { [weak self] _ in self?.loadPacks() })
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !busy { loadPacks() }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }

    @objc(apelin_setPetBusy:) private dynamic func setBusy(_ value: Bool) {
        busy = value
        navigationItem.rightBarButtonItem?.isEnabled = !value
        tableView.reloadData()
    }
    @objc private dynamic func loadPacks() {
        guard !busy else { return }
        setBusy(true)
        operation = Task { [weak self] in
            do {
                let listing = try await PetPackService.listing()
                let official = try await PetStoreService.officialListing()
                try Task.checkCancellation()
                guard let self else { return }
                records = listing.records
                builtinOverrides = official.records
                warnings = listing.warnings + official.warnings
                hint = records.isEmpty ? "尚未导入角色包" : "已校验 \(records.count) 个外部角色"
            } catch is CancellationError {
                self?.hint = "读取已取消，请重新读取"
            } catch {
                // 失败不清空 records；旧快照只能展示，执行时仍需重新验证。
                self?.hint = "未能重新读取：\(error.localizedDescription)"
            }
            self?.setBusy(false)
            self?.operation = nil
        }
    }

    override func numberOfSections(in _: UITableView) -> Int { warnings.isEmpty ? 3 : 4 }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 3
        case 1: return Self.builtinIDs.count
        case 2: return records.count
        default: return warnings.count
        }
    }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 1: return "内置角色"
        case 2: return "外部角色包"
        case 3: return "保留的未载入条目"
        default: return nil
        }
    }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0: return "选择只含 manifest.json 和 PNG/JPEG 的单层目录或 ZIP。单包最多 17 个文件、32 MiB，单图最多 8 MiB。先校验固定字节，再确认导入；不联网、不执行包内代码。"
        case 1: return "选择或点开内置角色；本地官方覆盖可人工确认恢复应用内原版。只保存角色选择，不会开启桌宠或修改主应用后台、通知与实时活动。"
        case 2: return "点开角色可选择、分享 ZIP 或移除。替换和移除都须确认；确认后目标发生变化会拒绝操作。普通文件导入不能覆盖内置角色；内置更新只从官方商店进入，原版始终保留。"
        default: return "无效、未知或上次中断的暂存条目保留原处，不会因列表读取失败被清空。"
        }
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = UIListContentConfiguration.subtitleCell()
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        cell.selectionStyle = .none
        var selected = false
        switch indexPath.section {
        case 0:
            content.text = indexPath.row == 0 ? "从文件导入角色包…" : indexPath.row == 1 ? "官方商店 · LurosPets" : hint
            if indexPath.row < 2 { content.textProperties.color = .tintColor; cell.selectionStyle = .default }
        case 1:
            let override = builtinOverrides.first { $0.identifier == Self.builtinIDs[indexPath.row] }
            content.text = override?.name ?? Self.builtinNames[indexPath.row]
            content.secondaryText = override.map { "官方本地覆盖 · \($0.version) · 可恢复原版" } ?? "应用内原版"
            selected = LPLoadAvatarID() == Self.builtinIDs[indexPath.row]
            cell.accessoryType = selected ? .checkmark : .none
            cell.selectionStyle = .default
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = content.text
            cell.accessibilityTraits = selected ? [.button, .selected] : .button
        case 2:
            let record = records[indexPath.row]
            content.text = record.name
            content.secondaryText = "\(record.identifier) · \(record.version)"
            selected = LPLoadAvatarID() == record.identifier
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = "\(record.name)，\(record.identifier)，版本 \(record.version)"
            cell.accessibilityTraits = selected ? [.button, .selected] : .button
        default: content.text = warnings[indexPath.row]
        }
        cell.contentConfiguration = content
        cell.isUserInteractionEnabled = !busy
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard !busy else { return }
        switch indexPath.section {
        case 0:
            if indexPath.row == 0 { pickPack() }
            else if indexPath.row == 1 { navigationController?.pushViewController(PetStoreController(didUpdate: didUpdate), animated: !UIAccessibility.isReduceMotionEnabled) }
        case 1:
            let identifier = Self.builtinIDs[indexPath.row]
            let page = PetBuiltinController(identifier: identifier, name: Self.builtinNames[indexPath.row], didUpdate: didUpdate)
            navigationController?.pushViewController(page, animated: !UIAccessibility.isReduceMotionEnabled)
        case 2:
            let page = PetPackDetailController(record: records[indexPath.row], didUpdate: didUpdate)
            navigationController?.pushViewController(page, animated: !UIAccessibility.isReduceMotionEnabled)
        default: break
        }
    }

    @objc private dynamic func showFailure(_ title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "知道了", style: .cancel))
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    @objc private dynamic func pickPack() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder, .zip], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        present(picker, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    @objc private dynamic func preparePick(_ url: URL) {
        guard !busy else { return }
        setBusy(true)
        operation = Task { [weak self] in
            do {
                let prepared = try await SecurityScopedFileReader.coordinateRead(at: url) { local in try PreparedPetPack.read(local) }
                let pending = try await PetPackService.prepareImport(prepared)
                try Task.checkCancellation()
                guard let self else { return }
                setBusy(false)
                confirmImport(pending)
            } catch is CancellationError {
                self?.setBusy(false)
            } catch {
                self?.setBusy(false)
                self?.showFailure("未能准备角色包", message: error.localizedDescription)
            }
            self?.operation = nil
        }
    }
    private func confirmImport(_ pending: PetPackImport) {
        let replacing = pending.replacing != nil
        let size = ByteCountFormatter.string(fromByteCount: Int64(pending.totalBytes), countStyle: .file)
        let target = pending.replacing.map { "将替换“\($0.name)”（\($0.version)）的全部文件。" } ?? "将新增一个外部角色。"
        let alert = UIAlertController(title: replacing ? "替换同名角色包？" : "导入角色包？", message: "\(pending.name)\n\(pending.identifier) · \(size)\n\(target)\n只导入本次已校验的固定字节，不重新读取来源；不会自动选择或启用桌宠。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: replacing ? "替换" : "导入", style: replacing ? .destructive : .default) { [weak self] _ in
            self?.commitImport(pending)
        })
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func commitImport(_ pending: PetPackImport) {
        guard !busy else { return }
        setBusy(true)
        operation = Task { [weak self] in
            do {
                try await PetPackService.install(pending)
                // 不重写头像偏好来刷新同 ID 替换；否则可能覆盖另一界面刚选的角色。
                LPNotifyPetAppearanceChanged()
                self?.didUpdate()
            } catch {
                // 发布后持久化未确认也必须让已运行 HUD 回读，不能误报“原文件未变”。
                LPNotifyPetAppearanceChanged()
                self?.showFailure("未能确认角色包导入", message: error.localizedDescription)
            }
            self?.setBusy(false)
            self?.operation = nil
            self?.loadPacks()
        }
    }
}

extension PetPackController: UIDocumentPickerDelegate {
    @objc dynamic func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard urls.count == 1, let url = urls.first else { return }
        preparePick(url)
    }
}

@MainActor
private final class PetPackDetailController: TableController {
    private let record: InstalledPetPack
    private let didUpdate: () -> Void
    @objc private dynamic var busy = false
    @objc private dynamic var removed = false
    private var operation: Task<Void, Never>?

    init(record: InstalledPetPack, didUpdate: @escaping () -> Void) {
        self.record = record; self.didUpdate = didUpdate
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定角色记录") }
    deinit { operation?.cancel() }
    override func viewDidLoad() { super.viewDidLoad(); title = record.name }
    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { 4 }
    override func tableView(_: UITableView, titleForFooterInSection _: Int) -> String? {
        removed ? "角色包已移除，返回后重新读取列表。" : "选择不会开启桌宠。操作前复核当前角色的目录身份、文件身份及内容；有变化时须返回并重新读取。"
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = UIListContentConfiguration.subtitleCell()
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        switch indexPath.row {
        case 0:
            content.text = "\(record.identifier) · \(record.version)"
            content.secondaryText = [record.author, record.summary, ByteCountFormatter.string(fromByteCount: Int64(record.totalBytes), countStyle: .file)].filter { !$0.isEmpty }.joined(separator: "\n")
            cell.selectionStyle = .none
        case 1:
            content.text = "使用此角色"
            let selected = LPLoadAvatarID() == record.identifier
            cell.accessoryType = selected ? .checkmark : .none
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = content.text
            cell.accessibilityTraits = selected ? [.button, .selected] : .button
        case 2: content.text = "分享角色包 ZIP…"
        default: content.text = "移除角色包…"; content.textProperties.color = .systemRed
        }
        cell.contentConfiguration = content
        cell.isUserInteractionEnabled = !busy && !removed
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard !busy && !removed else { return }
        switch indexPath.row {
        case 1: selectRecord()
        case 2: shareRecord(anchor: indexPath)
        case 3: confirmRemoval()
        default: break
        }
    }
    @objc(apelin_setPetBusy:) private dynamic func setBusy(_ value: Bool) { busy = value; tableView.reloadData() }
    @objc private dynamic func notice(_ title: String, _ message: String) {
        guard viewIfLoaded?.window != nil, presentedViewController == nil else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "知道了", style: .cancel))
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    @objc private dynamic func selectRecord() {
        setBusy(true)
        let record = record
        operation = Task { [weak self] in
            do {
                try await PetPackService.validate(record)
                try Task.checkCancellation()
                let saved = LPSaveAvatarID(record.identifier)
                self?.didUpdate()
                if !saved || LPLoadAvatarID() != record.identifier { self?.notice("未确认角色选择", "偏好同步未确认成功，请返回重新读取。桌宠总开关未改变。") }
            } catch { self?.notice("未能选择角色", error.localizedDescription) }
            self?.setBusy(false)
            self?.operation = nil
        }
    }
    @objc private dynamic func confirmRemoval() {
        let alert = UIAlertController(title: "移除角色包？", message: "将移除“\(record.name)”的已确认文件。若它仍是当前选择，成功移除后改用像素猫，不开启桌宠。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "移除", style: .destructive) { [weak self] _ in self?.removeRecord() })
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    @objc private dynamic func removeRecord() {
        setBusy(true)
        let record = record
        operation = Task { [weak self] in
            do {
                try await PetPackService.remove(record)
                self?.removed = true
                if LPLoadAvatarID() == record.identifier {
                    let saved = LPSaveAvatarID("builtin.cat")
                    if !saved || LPLoadAvatarID() != "builtin.cat" { self?.notice("角色已移除，选择未确认", "未确认回退角色保存成功，请返回选择内置角色。") }
                }
                LPNotifyPetAppearanceChanged()
                self?.didUpdate()
            } catch {
                LPNotifyPetAppearanceChanged()
                self?.notice("未能确认角色移除", error.localizedDescription)
            }
            self?.setBusy(false)
            self?.operation = nil
        }
    }
    @objc private dynamic func shareRecord(anchor: IndexPath) {
        setBusy(true)
        let record = record
        operation = Task { [weak self] in
            do {
                let export = try await PetPackService.export(record)
                guard !Task.isCancelled, let self, viewIfLoaded?.window != nil, presentedViewController == nil else {
                    _ = await PetPackService.finish(export)
                    self?.setBusy(false)
                    self?.operation = nil
                    return
                }
                let sheet = UIActivityViewController(activityItems: [export.fileURL], applicationActivities: nil)
                sheet.popoverPresentationController?.sourceView = tableView
                sheet.popoverPresentationController?.sourceRect = tableView.rectForRow(at: anchor)
                sheet.completionWithItemsHandler = { [weak self] _, _, _, _ in
                    Task { @MainActor [weak self] in
                        let cleaned = await PetPackService.finish(export)
                        self?.setBusy(false)
                        if !cleaned { self?.notice("临时导出已保留", "分享文件或目录身份已改变，未自动删除。不会递归清理未知文件。") }
                    }
                }
                present(sheet, animated: !UIAccessibility.isReduceMotionEnabled)
            } catch {
                self?.setBusy(false)
                self?.notice("未能分享角色包", error.localizedDescription)
            }
            self?.operation = nil
        }
    }
}
