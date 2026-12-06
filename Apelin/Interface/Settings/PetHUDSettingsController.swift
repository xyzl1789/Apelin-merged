import UIKit

/// 设置只改变桌宠偏好；启停始终交给唯一监督器，开关值不等同于窗口状态。
@MainActor
final class PetHUDSettingsController: TableController {
    private enum Row: Hashable {
        case enabled, status, lifecycle, interactive, manual
        case avatar, store, bubble, edge, size, fps, horizontal, vertical, resetPosition
    }
    private struct Content: Equatable {
        let id: Row
        let title: String
        var value: String? = nil
        var switchOn: Bool? = nil
        var number: Double? = nil
        var available = true
    }
    private lazy var dataSource = TableDataSource<Int, Row, Content>(tableView: tableView, identifier: { $0.id }) { [weak self] _, _, row in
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
    private var poller: Task<Void, Never>?
    private var nameLoad: Task<Void, Never>?

    init() { super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用 init()") }
    deinit { poller?.cancel(); nameLoad?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "桌宠", table: "PetHUD")
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "重新读取", primaryAction: UIAction { [weak self] _ in
            self?.reloadPreferences()
        })
        dataSource.headerTitle = { section in
            switch section { case 1: return String(localized: "运行方式", table: "PetHUD"); case 2: return String(localized: "外观与位置", table: "PetHUD"); default: return nil }
        }
        dataSource.footerTitle = { section in
            switch section {
            case 0: return "默认关闭。预览只在本页播放，不代表桌宠窗口已经就绪，也不自动开启桌宠或主应用保活。"
            case 1: return "独立运行不为主应用保活；随主应用退出指进程退出，不是退到后台。任务状态未知时不新建实例。本轮手动显示不持久化。关闭交互后触摸穿透，仍可在此关闭桌宠。"
            default: return "滑条调整时先预览，松手后保存并回读，只写本字段；水平位置会取消贴边。重置仅恢复默认位置及自由放置，不改变大小、帧率、角色或总开关。锁屏、熄屏时隐藏；审批、问题和停止任务回到原会话处理。"
            }
        }
        preview.frame = CGRect(x: 0, y: 0, width: 320, height: 260)
        tableView.tableHeaderView = preview
        reloadPreferences()
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        preview.resumePreview()
        reloadPreferences()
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
        nameLoad?.cancel(); nameLoad = nil
        preview.pausePreview()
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
    }
    @objc private dynamic func reloadPreferences() {
        readPreferences()
        updateRows()
        preview.invalidateAppearance()
        loadAvatarName()
    }
    @objc private dynamic func loadAvatarName() {
        let identifier = avatarID
        let builtins = ["builtin.cat": String(localized: "像素猫", table: "PetHUD"), "builtin.girl": String(localized: "像素少女", table: "PetHUD"),
                        "builtin.pony": String(localized: "小马", table: "PetHUD"), "builtin.whale": String(localized: "鲸鱼", table: "PetHUD")]
        avatarName = builtins[identifier] ?? identifier
        updatePreview(size: settings.size, fps: settings.fps)
        nameLoad?.cancel()
        nameLoad = Task { [weak self] in
            do {
                let listing = try await PetStoreService.listing()
                try Task.checkCancellation()
                guard let self, avatarID == identifier else { return }
                if let record = listing.records.first(where: { $0.identifier == identifier }) { avatarName = record.name }
                updateRows()
            } catch { /* 名称读取失败不改选择，不将目录解释为空。 */ }
        }
    }
    private func refreshStatus() async {
        await PetHUDSupervisor.shared.refresh()
        let status = await PetHUDSupervisor.shared.settingsStatus()
        guard !Task.isCancelled else { return }
        statusText = status.summary
        manualActivation = status.manualActivation
        guard !sliderTracking else { return }
        let previousAvatar = avatarID
        readPreferences()
        updateRows()
        if previousAvatar != avatarID { loadAvatarName() }
    }
    @objc private dynamic func updatePreview(size: Double, fps: Double) {
        preview.configure(avatarID: avatarID, name: avatarName, status: statusText, size: size, fps: fps)
        fitPreview()
    }
    @objc private dynamic func updateRows() {
        guard !sliderTracking else { return }
        var running = [Content(id: .lifecycle, title: String(localized: "生命周期", table: "PetHUD"), value: PetHUDChoice.lifecycle.selectedTitle),
                       Content(id: .interactive, title: String(localized: "允许桌宠交互", table: "PetHUD"), switchOn: interactive)]
        if lifecycle == PetHUDLifecycleMode.manualOnly.rawValue {
            running.append(Content(id: .manual, title: String(localized: "本轮显示桌宠", table: "PetHUD"), switchOn: manualActivation, available: enabled))
        }
        // 普通行会创建新 cell；变化行必须重载，不能走要求同一实例的重配置。
        dataSource.update([
            (0, [Content(id: .enabled, title: String(localized: "启用桌宠", table: "PetHUD"), switchOn: enabled), Content(id: .status, title: String(localized: "实际运行状态", table: "PetHUD"), value: statusText)]),
            (1, running),
            (2, [Content(id: .avatar, title: String(localized: "角色", table: "PetHUD"), value: avatarName),
                 Content(id: .store, title: "官方商店 · LurosPets", value: "1103945342/LurosPets"),
                 Content(id: .bubble, title: String(localized: "气泡显示", table: "PetHUD"), value: PetHUDChoice.bubble.selectedTitle),
                 Content(id: .size, title: String(localized: "角色大小", table: "PetHUD"), number: settings.size),
                 Content(id: .fps, title: String(localized: "动画帧率", table: "PetHUD"), number: settings.fps),
                 Content(id: .edge, title: String(localized: "贴边方式", table: "PetHUD"), value: PetHUDChoice.edge.selectedTitle),
                 Content(id: .horizontal, title: String(localized: "水平位置", table: "PetHUD"), value: "\(Int((settings.x * 100).rounded()))%"),
                 Content(id: .vertical, title: String(localized: "垂直位置", table: "PetHUD"), value: "\(Int((settings.y * 100).rounded()))%"),
                 Content(id: .resetPosition, title: "重置位置")])
        ], reconfigure: false)
        updatePreview(size: settings.size, fps: settings.fps)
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
        var content = UIListContentConfiguration.valueCell()
        content.text = row.title
        content.secondaryText = row.value
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        if let value = row.switchOn {
            let action = row.id == .enabled ? #selector(changeEnabled(_:)) : row.id == .interactive ? #selector(changeInteractive(_:)) : #selector(changeManual(_:))
            let control = UISwitch()
            control.isOn = value
            control.isEnabled = row.available
            control.accessibilityLabel = row.title
            control.addTarget(self, action: action, for: .valueChanged)
            cell.accessoryView = control
            cell.selectionStyle = .none
        } else if row.id == .status { cell.selectionStyle = .none }
        else { cell.accessoryType = row.id == .resetPosition ? .none : .disclosureIndicator }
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
    @objc private dynamic func changeInteractive(_ control: UISwitch) { didWrite(LPSaveInteractive(control.isOn)) }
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
        guard let row = dataSource.value(at: indexPath) else { return }
        switch row.id {
        case .avatar:
            navigationController?.pushViewController(PetPackController { [weak self] in self?.appearanceChanged() }, animated: !UIAccessibility.isReduceMotionEnabled)
        case .store:
            navigationController?.pushViewController(PetStoreController { [weak self] in self?.appearanceChanged() }, animated: !UIAccessibility.isReduceMotionEnabled)
        case .resetPosition:
            let defaults = LPDefaultSettings()
            var updated = LPLoadSettings()
            updated.x = defaults.x; updated.y = defaults.y; updated.edge = defaults.edge
            didWrite(LPSaveFields(updated, [.position, .edge]))
        case .lifecycle, .bubble, .edge:
            let choice: PetHUDChoice = row.id == .lifecycle ? .lifecycle : row.id == .bubble ? .bubble : .edge
            let page = PetHUDChoiceController(choice: choice) { [weak self] in
                self?.didWrite(true, resetManualActivation: choice == .lifecycle)
            }
            navigationController?.pushViewController(page, animated: !UIAccessibility.isReduceMotionEnabled)
        case .horizontal, .vertical: editPosition(horizontal: row.id == .horizontal)
        default: break
        }
    }
    @objc private dynamic func appearanceChanged() {
        preview.invalidateAppearance()
        didWrite(true)
        loadAvatarName()
    }
    @objc private dynamic func editPosition(horizontal: Bool) {
        let current = LPLoadSettings()
        let alert = UIAlertController(title: horizontal ? "水平位置" : "垂直位置", message: "请输入 0 至 100 的整数。", preferredStyle: .alert)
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
    case lifecycle, bubble, edge
    var title: String {
        switch self { case .lifecycle: return String(localized: "生命周期", table: "PetHUD"); case .bubble: return String(localized: "气泡显示", table: "PetHUD"); case .edge: return String(localized: "贴边方式", table: "PetHUD") }
    }
    var options: [String] {
        switch self {
        case .lifecycle: return [String(localized: "独立运行", table: "PetHUD"), String(localized: "随主应用退出", table: "PetHUD"), String(localized: "仅活动任务时显示", table: "PetHUD"), String(localized: "仅手动显示", table: "PetHUD")]
        case .bubble: return [String(localized: "智能点按", table: "PetHUD"), String(localized: "仅手动展开", table: "PetHUD"), String(localized: "点按后自动收起", table: "PetHUD"), String(localized: "工作时保持展开", table: "PetHUD")]
        case .edge: return [String(localized: "自由放置", table: "PetHUD"), String(localized: "贴靠左侧", table: "PetHUD"), String(localized: "贴靠右侧", table: "PetHUD")]
        }
    }
    var selected: Int {
        switch self { case .lifecycle: return LPLoadLifecycle(); case .bubble: return Int(LPLoadSettings().bubbleMode); case .edge: return Int(LPLoadSettings().edge) }
    }
    var selectedTitle: String { options.indices.contains(selected) ? options[selected] : "未知设置" }
    func save(_ index: Int) -> Bool {
        guard options.indices.contains(index) else { return false }
        switch self {
        case .lifecycle: return LPSaveLifecycle(index)
        case .bubble: var value = LPLoadSettings(); value.bubbleMode = Double(index); return LPSaveFields(value, .bubbleMode)
        case .edge: var value = LPLoadSettings(); value.edge = Double(index); return LPSaveFields(value, .edge)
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
