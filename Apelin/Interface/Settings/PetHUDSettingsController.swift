import UIKit

/// 根页结构对齐 Luros 93341227；启停仍只经监督器，下载仍须审核固定字节。
@MainActor
final class PetHUDSettingsController: TableController {
    private enum Section: Hashable { case control, appearance, installedPets, remoteCatalog }
    private enum Row: Hashable {
        case enabled, lifecycle, interaction, manual
        case bubble, edge, size, fps, resetPosition
        case installedAvatar(String), refreshCatalog, remoteAvatar(String), catalogEmpty, localStatus
    }
    private struct Content: Equatable {
        let id: Row
        let title: String
        var value: String? = nil
        var switchOn: Bool? = nil
        var number: Double? = nil
        var available = true
        var selected = false
        var busy = false
    }
    private lazy var dataSource = TableDataSource<Section, Row, Content>(tableView: tableView, identifier: { $0.id }) { [weak self] _, _, row in
        self?.cell(for: row)
    }
    private let preview = PetHUDPreviewView(frame: .zero)
    @objc(apelin_petSettings) private dynamic var settings = LPLoadSettings()
    @objc private dynamic var enabled = false
    @objc private dynamic var interactive = true
    @objc private dynamic var lifecycle = 0
    @objc private dynamic var avatarID = "builtin.cat"
    @objc private dynamic var avatarName = "像素猫"
    @objc private dynamic var statusText = "正在核对桌宠状态"
    @objc private dynamic var manualActivation = false
    private var records: [InstalledPetPack] = []
    private var official: [PetStoreInstalled] = []
    private var catalog: [PetStoreCatalogEntry] = []
    private var downloadingIDs: Set<String> = []
    private var warnings: [String] = []
    private var localCurrent = false
    private var loadingLocal = false
    private var localStatus = "正在读取已安装角色"
    private var loadingCatalog = false
    private var catalogCurrent = false
    private var catalogStatus = "尚未读取官方目录"
    private var busy = false
    private var menuState: Int?
    private var poller: Task<Void, Never>?
    private var localLoad: Task<Void, Never>?
    private var catalogLoad: Task<Void, Never>?
    private var operation: Task<Void, Never>?
    private var builtinNames: [String] {
        [String(localized: "像素猫", table: "PetHUD"), String(localized: "像素少女", table: "PetHUD"),
         String(localized: "小马", table: "PetHUD"), String(localized: "鲸鱼", table: "PetHUD")]
    }

    init() { super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用 init()") }
    deinit { poller?.cancel(); localLoad?.cancel(); catalogLoad?.cancel(); operation?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "桌宠", table: "PetHUD")
        navigationItem.backButtonDisplayMode = .minimal
        dataSource.allowsEditing = true
        dataSource.headerTitle = { section in
            switch section {
            case .control: return String(localized: "运行方式", table: "PetHUD")
            case .appearance: return String(localized: "外观与位置", table: "PetHUD")
            case .installedPets: return "已安装" + String(localized: "角色", table: "PetHUD")
            case .remoteCatalog: return "官方商店 · LurosPets"
            }
        }
        dataSource.footerTitle = { [weak self] section in
            switch section {
            case .control: return "点按展开气泡，拖动可贴边，长按打开菜单。关闭交互后触摸穿透。独立运行不为主应用保活；随主应用退出指进程退出。本轮手动显示不持久化。锁屏、熄屏时隐藏。"
            case .appearance: return "滑条调整时先预览，松手后只保存本字段。重置仅恢复位置及自由放置，不改大小、帧率、角色或总开关。"
            case .installedPets:
                let warning = self?.warnings.joined(separator: "\n") ?? ""
                return "点选角色不会开启桌宠。左滑移除外部包或恢复内置原版，均须确认；当前角色选择不会自动回退。" + (warning.isEmpty ? "" : "\n保留的未载入条目：\n" + warning)
            case .remoteCatalog: return "同源目录：1103945342/LurosPets。下载及固定字节安装分别审核；不会自动选择或启用。官方源未提供签名或校验摘要，本地摘要不证明作者身份。"
            }
        }
        preview.frame = CGRect(x: 0, y: 0, width: 320, height: 124)
        tableView.tableHeaderView = preview
        reloadPreferences()
        refreshCatalog()
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        preview.resumePreview()
        reloadPreferences()
        reloadInstalled()
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshStatus()
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { break }
            }
        }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        poller?.cancel(); poller = nil
        preview.pausePreview()
        if isMovingFromParent || navigationController?.isBeingDismissed == true {
            localLoad?.cancel(); catalogLoad?.cancel()
            // 原子移除一旦开始就等待结果，不以界面退出冒充取消。
        }
    }
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); fitPreview() }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        fitPreview()
    }

    @objc private dynamic func fitPreview() {
        let width = tableView.bounds.width
        guard width > 0 else { return }
        let fitted = preview.systemLayoutSizeFitting(CGSize(width: width, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        let height = ceil(fitted.height)
        guard preview.frame.width != width || abs(preview.frame.height - height) > 0.5 else { return }
        preview.frame = CGRect(x: 0, y: 0, width: width, height: height)
        tableView.tableHeaderView = preview
    }
    @objc private dynamic var sliderTracking: Bool {
        tableView.visibleCells.contains { ($0 as? PetHUDSliderCell)?.isTrackingValue == true }
    }
    @objc private dynamic func readPreferences() {
        enabled = LPLoadEnabled()
        interactive = LPLoadInteractive()
        lifecycle = LPLoadLifecycle()
        avatarID = LPLoadAvatarID()
        settings = LPLoadSettings()
        if let record = records.first(where: { $0.identifier == avatarID }) { avatarName = record.name }
        else if let record = official.first(where: { $0.identifier == avatarID }) { avatarName = record.name }
        else if let index = PetStoreService.builtinIDs.firstIndex(of: avatarID) { avatarName = builtinNames[index] }
        else { avatarName = avatarID }
    }
    @objc private dynamic func reloadPreferences() {
        guard !sliderTracking else { return }
        readPreferences()
        updateRows()
        preview.invalidateAppearance()
    }
    private func refreshStatus() async {
        await PetHUDSupervisor.shared.refresh()
        let status = await PetHUDSupervisor.shared.settingsStatus()
        guard !Task.isCancelled else { return }
        statusText = status.summary
        manualActivation = status.manualActivation
        guard !sliderTracking else { return }
        readPreferences()
        updateRows()
    }
    @objc private dynamic func updatePreview(size: Double, fps: Double) {
        preview.configure(avatarID: avatarID, name: avatarName, status: statusText, size: size, fps: fps)
        fitPreview()
    }
    @objc private dynamic func updateRows() {
        guard !sliderTracking else { return }
        var controls = [Content(id: .enabled, title: String(localized: "启用桌宠", table: "PetHUD"), value: statusText, switchOn: enabled),
                        Content(id: .interaction, title: "交互模式", value: PetHUDChoice.interaction.selectedTitle),
                        Content(id: .lifecycle, title: "后台生命周期", value: PetHUDChoice.lifecycle.selectedTitle)]
        if lifecycle == PetHUDLifecycleMode.manualOnly.rawValue {
            controls.append(Content(id: .manual, title: String(localized: "本轮显示桌宠", table: "PetHUD"), switchOn: manualActivation, available: enabled))
        }
        var installed = PetStoreService.builtinIDs.enumerated().map { index, identifier in
            let override = official.first { $0.identifier == identifier }
            return Content(id: .installedAvatar(identifier), title: override?.name ?? builtinNames[index],
                           value: override.map { "内置 · 官方本地覆盖 \($0.version) · 可恢复原版" } ?? "内置 · 应用内原版",
                           available: !busy && !loadingLocal, selected: avatarID == identifier)
        }
        installed += records.map { record in
            Content(id: .installedAvatar(record.identifier), title: record.name, value: "\(record.identifier) · \(record.version)",
                    available: !busy && localCurrent, selected: avatarID == record.identifier)
        }
        if !localCurrent || loadingLocal || busy {
            installed.append(Content(id: .localStatus, title: localStatus, available: false, busy: loadingLocal || busy))
        }
        var remote = [Content(id: .refreshCatalog, title: loadingCatalog ? "正在检查 LurosPets…" : "检查官方角色仓库", value: catalogStatus,
                              available: !loadingCatalog && !busy, busy: loadingCatalog)]
        if catalog.isEmpty && !loadingCatalog {
            remote.append(Content(id: .catalogEmpty, title: catalogCurrent ? "官方目录暂无角色" : "尚未载入远程角色", value: "点上方刷新连接 1103945342/LurosPets；失败不改变本地角色。", available: false))
        }
        remote += catalog.map { entry in
            let localVersion = records.first(where: { $0.identifier == entry.identifier })?.version
                ?? official.first(where: { $0.identifier == entry.identifier })?.version
            let label: String
            if let localVersion {
                label = localVersion == entry.version ? "已安装 · \(entry.version)" : "不同版本：\(localVersion) → \(entry.version)"
            } else { label = entry.builtin ? "内置角色 · 可安装覆盖 \(entry.version)" : "可安装 · \(entry.version)" }
            return Content(id: .remoteAvatar(entry.identifier), title: entry.name,
                           value: [downloadingIDs.contains(entry.identifier) ? "正在下载与审核…" : label, entry.author, entry.summary].filter { !$0.isEmpty }.joined(separator: "\n"),
                           available: !busy && !loadingCatalog && catalogCurrent && localCurrent && !downloadingIDs.contains(entry.identifier),
                           selected: localVersion == entry.version, busy: downloadingIDs.contains(entry.identifier))
        }
        // provider 创建新 cell，必须重载；所有异步完成也经过拖动保护。
        dataSource.update([
            (.control, controls),
            (.appearance, [Content(id: .bubble, title: String(localized: "气泡显示", table: "PetHUD"), value: PetHUDChoice.bubble.selectedTitle),
                           Content(id: .size, title: String(localized: "角色大小", table: "PetHUD"), number: settings.size),
                           Content(id: .fps, title: String(localized: "动画帧率", table: "PetHUD"), number: settings.fps),
                           Content(id: .resetPosition, title: "重置位置")]),
            (.installedPets, installed),
            (.remoteCatalog, remote)
        ], reconfigure: false)
        updatePreview(size: settings.size, fps: settings.fps)
        updateMenu()
    }
    private func cell(for row: Content) -> UITableViewCell {
        if let number = row.number {
            let cell = tableView.dequeueReusableCell(withIdentifier: "pet-slider") as? PetHUDSliderCell
                ?? PetHUDSliderCell(style: .default, reuseIdentifier: "pet-slider")
            let size = row.id == .size
            cell.configure(title: row.title, value: Float(number), lower: size ? 32 : 4, upper: size ? 144 : 16,
                           step: size ? 2 : 1, unit: size ? "点" : "帧/秒", onChange: { [weak self] value in
                guard let self else { return }
                updatePreview(size: size ? Double(value) : settings.size, fps: size ? settings.fps : Double(value))
            }, onCommit: { [weak self] value in self?.saveSlider(value, size: size) })
            return cell
        }
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        content.secondaryText = row.value
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        cell.selectionStyle = row.available ? .default : .none
        cell.isUserInteractionEnabled = row.available
        if let value = row.switchOn {
            let control = UISwitch()
            control.isOn = value
            control.isEnabled = row.available
            control.accessibilityLabel = row.title
            control.addTarget(self, action: row.id == .enabled ? #selector(changeEnabled(_:)) : #selector(changeManual(_:)), for: .valueChanged)
            cell.accessoryView = control
            cell.selectionStyle = .none
        } else {
            switch row.id {
            case .interaction, .lifecycle, .bubble, .edge: cell.accessoryType = .disclosureIndicator
            case .installedAvatar, .remoteAvatar:
                cell.accessoryType = row.selected ? .checkmark : .none
                cell.isAccessibilityElement = true
                cell.accessibilityLabel = row.title
                cell.accessibilityValue = row.value
                cell.accessibilityTraits = row.selected ? [.button, .selected] : .button
            default: break
            }
            if row.busy {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessoryView = spinner
            }
        }
        cell.contentConfiguration = content
        return cell
    }
    @objc private dynamic func saveSlider(_ value: Float, size: Bool) {
        guard value.isFinite else { return }
        var updated = LPLoadSettings()
        if size { updated.size = Double(value) } else { updated.fps = Double(value) }
        let mask: LPFieldMask = size ? .size : .rate
        didWrite(LPSaveFields(updated, mask))
    }
    @objc private dynamic func changeEnabled(_ control: UISwitch) { didWrite(LPSaveEnabled(control.isOn), resetManualActivation: true) }
    @objc private dynamic func changeManual(_ control: UISwitch) {
        let requested = control.isOn
        Task { [weak self] in
            await PetHUDSupervisor.shared.setManualActivation(requested)
            await self?.refreshStatus()
        }
    }
    @objc private dynamic func didWrite(_ saved: Bool, resetManualActivation: Bool = false) {
        readPreferences()
        updateRows()
        Task { [weak self] in
            await PetHUDSupervisor.shared.preferencesChanged(resetManualActivation: resetManualActivation)
            await self?.refreshStatus()
        }
        if !saved { presentNotice(title: "未确认设置写入", message: "未确认偏好同步成功，已重新读取当前设置。实际窗口状态仍以监督器核验为准。") }
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard let row = dataSource.value(at: indexPath), row.available else { return }
        switch row.id {
        case .installedAvatar(let identifier): selectAvatar(identifier)
        case .remoteAvatar(let identifier):
            guard !busy, !loadingCatalog, catalogCurrent, localCurrent, !downloadingIDs.contains(identifier),
                  let entry = catalog.first(where: { $0.identifier == identifier }) else { return }
            downloadingIDs.insert(identifier)
            updateRows()
            PetStoreController.presentDownload(entry: entry, from: self) { [weak self] in
                self?.downloadingIDs.remove(identifier)
                self?.appearanceChanged()
            }
        case .refreshCatalog: refreshCatalog()
        case .resetPosition:
            let defaults = LPDefaultSettings()
            var updated = LPLoadSettings()
            updated.x = defaults.x; updated.y = defaults.y; updated.edge = defaults.edge
            didWrite(LPSaveFields(updated, [.position, .edge]))
        case .lifecycle, .bubble, .edge:
            openChoice(row.id == .lifecycle ? .lifecycle : row.id == .bubble ? .bubble : .edge)
        case .interaction: openChoice(.interaction)
        default: break
        }
    }
    private func openChoice(_ choice: PetHUDChoice) {
        let page = PetHUDChoiceController(choice: choice) { [weak self] in
            self?.didWrite(true, resetManualActivation: choice == .lifecycle)
        }
        navigationController?.pushViewController(page, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    @objc private dynamic func appearanceChanged() {
        preview.invalidateAppearance()
        didWrite(true)
        reloadInstalled()
    }
    private func reloadInstalled() {
        guard !busy, !loadingLocal else { return }
        loadingLocal = true; localCurrent = false
        localStatus = "正在核对已安装角色"
        updateRows()
        localLoad = Task { [weak self] in
            do {
                let listing = try await PetPackService.listing()
                let overrides = try await PetStoreService.officialListing()
                try Task.checkCancellation()
                guard let self else { return }
                records = listing.records
                official = overrides.records
                warnings = listing.warnings + overrides.warnings
                localCurrent = true
                localStatus = "已核对本地角色"
            } catch {
                // 不以空数组替代失败的读取；旧快照仅展示，不能选择外部角色或删除。
                self?.localStatus = "未能读取：\(error.localizedDescription)；旧记录仅供查看，请从菜单重新读取。"
            }
            self?.loadingLocal = false; self?.localLoad = nil
            self?.readPreferences(); self?.updateRows()
        }
    }
    private func refreshCatalog() {
        guard !busy, !loadingCatalog else { return }
        loadingCatalog = true; catalogCurrent = false
        catalogStatus = "正在读取官方目录"
        reloadInstalled()
        updateRows()
        catalogLoad = Task { [weak self] in
            do {
                let entries = try await PetStoreService.catalog()
                try Task.checkCancellation()
                guard let self else { return }
                catalog = entries; catalogCurrent = true
                catalogStatus = "官方目录共 \(entries.count) 个角色"
            } catch {
                self?.catalogStatus = "未能读取：\(error.localizedDescription)；旧目录仅供查看"
            }
            self?.loadingCatalog = false; self?.catalogLoad = nil; self?.updateRows()
        }
    }
    private func selectAvatar(_ identifier: String) {
        guard !busy, !loadingLocal else { return }
        if PetStoreService.builtinIDs.contains(identifier) {
            saveAvatar(identifier)
            return
        }
        guard localCurrent, let record = records.first(where: { $0.identifier == identifier }) else { return }
        busy = true; localStatus = "正在核对角色文件"; updateRows()
        operation = Task { [weak self] in
            do {
                try await PetPackService.validate(record)
                try Task.checkCancellation()
                self?.saveAvatar(record.identifier)
            } catch { self?.presentNotice(title: "未能选择角色", message: error.localizedDescription) }
            self?.busy = false; self?.operation = nil; self?.updateRows()
        }
    }
    private func saveAvatar(_ identifier: String) {
        let saved = LPSaveAvatarID(identifier)
        preview.invalidateAppearance()
        didWrite(saved)
        if saved && LPLoadAvatarID() != identifier {
            presentNotice(title: "未确认角色选择", message: "角色选择回读不一致，请重新读取。桌宠总开关未改变。")
        }
    }
    override func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !busy, !loadingLocal, localCurrent, let row = dataSource.value(at: indexPath),
              case let .installedAvatar(identifier) = row.id else { return nil }
        let action: UIContextualAction
        if let record = official.first(where: { $0.identifier == identifier }) {
            action = UIContextualAction(style: .destructive, title: "恢复原版") { [weak self] _, _, done in
                done(false)
                self?.confirmRestore(record)
            }
        } else if let record = records.first(where: { $0.identifier == identifier }) {
            action = UIContextualAction(style: .destructive, title: "移除") { [weak self] _, _, done in
                done(false)
                self?.confirmRemoval(record)
            }
        } else { return nil }
        let configuration = UISwipeActionsConfiguration(actions: [action])
        configuration.performsFirstActionWithFullSwipe = false
        return configuration
    }
    private func confirmRemoval(_ record: InstalledPetPack) {
        guard !busy, localCurrent, presentedViewController == nil else { return }
        let alert = UIAlertController(title: "移除角色包？", message: "将移除“\(record.name)”（\(record.version)）的本次确认文件。确认后目标变化会拒绝操作。当前角色选择不变，不自动回退；若仍选中它，请自行选择其它角色。不会开启桌宠。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "移除", style: .destructive) { [weak self] _ in self?.removeRecord(record) })
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func removeRecord(_ record: InstalledPetPack) {
        guard !busy, localCurrent else { return }
        busy = true; localCurrent = false; localStatus = "正在移除确认的角色包"; updateRows()
        operation = Task { [weak self] in
            do { try await PetPackService.remove(record) }
            catch { self?.presentNotice(title: "未能确认角色移除", message: "\(error.localizedDescription)\n结果须重新读取，不能按旧快照重试。") }
            self?.finishMutation()
        }
    }
    private func confirmRestore(_ record: PetStoreInstalled) {
        guard !busy, localCurrent, presentedViewController == nil else { return }
        let alert = UIAlertController(title: "恢复应用内原版？", message: "将移除“\(record.name)”的官方本地覆盖 \(record.version)。只操作本次确认的目录身份和固定内容；期间目标变化会拒绝。内建资源与其它角色包保持原样，当前角色选择不变。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "恢复原版", style: .destructive) { [weak self] _ in self?.restoreRecord(record) })
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func restoreRecord(_ record: PetStoreInstalled) {
        guard !busy, localCurrent else { return }
        busy = true; localCurrent = false; localStatus = "正在恢复内置原版"; updateRows()
        operation = Task { [weak self] in
            do { try await PetStoreService.restore(record) }
            catch { self?.presentNotice(title: "未能确认恢复", message: "\(error.localizedDescription)\n发布后的错误可能已改变覆盖，不能按旧快照重试。") }
            self?.finishMutation()
        }
    }
    private func finishMutation() {
        LPClearExternalAvatarCache(); LPNotifyPetAppearanceChanged()
        busy = false; operation = nil
        appearanceChanged()
    }
    private func updateMenu() {
        let state = (busy ? 1 : 0) | (loadingLocal ? 2 : 0)
        guard menuState != state else { return }
        menuState = state
        let reload = UIAction(title: "重新读取", attributes: busy || loadingLocal ? .disabled : []) { [weak self] _ in
            self?.reloadPreferences(); self?.reloadInstalled()
        }
        let manage = UIAction(title: "导入与分享角色包…", attributes: busy ? .disabled : []) { [weak self] _ in
            guard let self, !busy else { return }
            navigationController?.pushViewController(PetPackController { [weak self] in self?.appearanceChanged() }, animated: !UIAccessibility.isReduceMotionEnabled)
        }
        let edge = UIAction(title: String(localized: "贴边方式", table: "PetHUD")) { [weak self] _ in self?.openChoice(.edge) }
        let horizontal = UIAction(title: String(localized: "水平位置", table: "PetHUD")) { [weak self] _ in self?.editPosition(horizontal: true) }
        let vertical = UIAction(title: String(localized: "垂直位置", table: "PetHUD")) { [weak self] _ in self?.editPosition(horizontal: false) }
        let status = UIAction(title: String(localized: "实际运行状态", table: "PetHUD")) { [weak self] _ in
            guard let self else { return }
            let title = String.LocalizationValue(String(localized: "实际运行状态", table: "PetHUD"))
            let parts: [String] = [self.statusText, self.localStatus, self.catalogStatus]
            let message = parts.joined(separator: "\n")
            self.presentNotice(title: title, message: message)
        }
        let stop = UIAction(title: "关闭桌宠", attributes: .destructive) { [weak self] _ in
            self?.didWrite(LPSaveEnabled(false), resetManualActivation: true)
        }
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "更多", menu: UIMenu(children: [reload, manage, UIMenu(title: "位置设置", children: [edge, horizontal, vertical]), status, stop]))
    }
    @objc private dynamic func editPosition(horizontal: Bool) {
        let current = LPLoadSettings()
        let alert = UIAlertController(title: horizontal ? String(localized: "水平位置", table: "PetHUD") : String(localized: "垂直位置", table: "PetHUD"), message: "请输入 0 至 100 的整数。", preferredStyle: .alert)
        alert.addTextField { field in
            field.keyboardType = .numberPad
            field.text = String(Int(((horizontal ? current.x : current.y) * 100).rounded()))
            field.accessibilityLabel = horizontal ? "水平位置百分比" : "垂直位置百分比"
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let text = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let value = Double(text), value.isFinite, (0 ... 100).contains(value) else {
                presentNotice(title: "数值无效", message: "设置未写入。请输入 0 至 100 的整数。")
                return
            }
            var updated = LPLoadSettings()
            let mask: LPFieldMask
            if horizontal { updated.x = value / 100; updated.edge = 0; mask = [.horizontal, .edge] }
            else { updated.y = value / 100; mask = .vertical }
            didWrite(LPSaveFields(updated, mask))
        })
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
}

private enum PetHUDChoice {
    case lifecycle, bubble, edge, interaction
    var title: String {
        switch self {
        case .lifecycle: return String(localized: "生命周期", table: "PetHUD")
        case .bubble: return String(localized: "气泡显示", table: "PetHUD")
        case .edge: return String(localized: "贴边方式", table: "PetHUD")
        case .interaction: return String(localized: "允许桌宠交互", table: "PetHUD")
        }
    }
    var options: [String] {
        switch self {
        case .lifecycle: return [String(localized: "独立运行", table: "PetHUD"), String(localized: "随主应用退出", table: "PetHUD"), String(localized: "仅活动任务时显示", table: "PetHUD"), String(localized: "仅手动显示", table: "PetHUD")]
        case .bubble: return [String(localized: "智能点按", table: "PetHUD"), String(localized: "仅手动展开", table: "PetHUD"), String(localized: "点按后自动收起", table: "PetHUD"), String(localized: "工作时保持展开", table: "PetHUD")]
        case .edge: return [String(localized: "自由放置", table: "PetHUD"), String(localized: "贴靠左侧", table: "PetHUD"), String(localized: "贴靠右侧", table: "PetHUD")]
        case .interaction: return ["可交互（点按、拖动及长按菜单）", "触摸穿透（交给下方应用）"]
        }
    }
    var selected: Int {
        switch self {
        case .lifecycle: return LPLoadLifecycle()
        case .bubble: return Int(LPLoadSettings().bubbleMode)
        case .edge: return Int(LPLoadSettings().edge)
        case .interaction: return LPLoadInteractive() ? 0 : 1
        }
    }
    var selectedTitle: String { options.indices.contains(selected) ? options[selected] : "未知设置" }
    func save(_ index: Int) -> Bool {
        guard options.indices.contains(index) else { return false }
        switch self {
        case .lifecycle: return LPSaveLifecycle(index)
        case .bubble: var value = LPLoadSettings(); value.bubbleMode = Double(index); return LPSaveFields(value, .bubbleMode)
        case .edge: var value = LPLoadSettings(); value.edge = Double(index); return LPSaveFields(value, .edge)
        case .interaction: return LPSaveInteractive(index == 0)
        }
    }
}

@MainActor
private final class PetHUDChoiceController: TableController {
    private let choice: PetHUDChoice
    private let didUpdate: () -> Void
    private struct Row: Equatable { let id: Int; let title: String; let selected: Bool }
    private lazy var dataSource = TableDataSource<Int, Int, Row>(tableView: tableView, identifier: { $0.id }) { _, _, row in
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        var content = UIListContentConfiguration.cell()
        content.text = row.title
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
        cell.accessoryType = row.selected ? .checkmark : .none
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = row.title
        cell.accessibilityTraits = row.selected ? [.button, .selected] : .button
        return cell
    }
    init(choice: PetHUDChoice, didUpdate: @escaping () -> Void) {
        self.choice = choice; self.didUpdate = didUpdate
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定桌宠选项") }
    override func viewDidLoad() { super.viewDidLoad(); title = choice.title; reloadChoices() }
    @objc private dynamic func reloadChoices() {
        dataSource.update([(0, choice.options.enumerated().map { Row(id: $0.offset, title: $0.element, selected: choice.selected == $0.offset) })], reconfigure: false)
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard let row = dataSource.value(at: indexPath) else { return }
        let saved = choice.save(row.id)
        reloadChoices()
        didUpdate()
        if !saved || choice.selected != row.id { presentNotice(title: "未确认设置写入", message: "未确认偏好同步成功，已重新读取当前设置。") }
    }
}
