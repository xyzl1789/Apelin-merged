import UIKit

/// 设置只改变桌宠偏好；启停始终交给唯一监督器，开关值不等同于窗口状态。
@MainActor
final class PetHUDSettingsController: TableController {
    private enum Row: Int {
        case enabled, status, lifecycle, interactive, manual
        case avatar, bubble, edge, size, fps, horizontal, vertical
    }

    @objc(apelin_petSettings) private dynamic var settings = LPLoadSettings()
    @objc private dynamic var enabled = false
    @objc private dynamic var interactive = true
    @objc private dynamic var lifecycle = 0
    @objc private dynamic var avatarID = "builtin.cat"
    @objc private dynamic var statusText = "正在核对桌宠状态"
    @objc private dynamic var manualActivation = false
    private var poller: Task<Void, Never>?

    init() { super.init(style: .insetGrouped) }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用 init()") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "桌宠", table: "PetHUD")
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "重新读取", primaryAction: UIAction { [weak self] _ in
            self?.readPreferences()
            self?.tableView.reloadData()
        })
        readPreferences()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        readPreferences()
        tableView.reloadData()
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshStatus()
                do { try await Task.sleep(nanoseconds: 2_000_000_000) }
                catch { break }
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        poller?.cancel()
        poller = nil
    }

    deinit { poller?.cancel() }

    @objc private dynamic func readPreferences() {
        // 不注册默认开启；与独立 HUD 使用同一套严格读取接口。
        enabled = LPLoadEnabled()
        interactive = LPLoadInteractive()
        lifecycle = LPLoadLifecycle()
        avatarID = LPLoadAvatarID()
        settings = LPLoadSettings()
    }

    private func refreshStatus() async {
        await PetHUDSupervisor.shared.refresh()
        let status = await PetHUDSupervisor.shared.settingsStatus()
        guard !Task.isCancelled else { return }
        let oldEnabled = enabled, oldInteractive = interactive, oldLifecycle = lifecycle
        let oldAvatar = avatarID, oldSettings = settings, oldManual = manualActivation
        readPreferences()
        manualActivation = status.manualActivation
        let changed = statusText != status.summary
        statusText = status.summary
        if enabled != oldEnabled || interactive != oldInteractive || lifecycle != oldLifecycle || avatarID != oldAvatar ||
            LPChangedFields(oldSettings, settings).rawValue != 0 || manualActivation != oldManual {
            tableView.reloadData()
        } else if changed {
            tableView.reloadRows(at: [IndexPath(row: 1, section: 0)], with: .none)
        }
    }

    private func rows(in section: Int) -> [Row] {
        switch section {
        case 0: return [.enabled, .status]
        case 1: return lifecycle == PetHUDLifecycleMode.manualOnly.rawValue ? [.lifecycle, .interactive, .manual] : [.lifecycle, .interactive]
        default: return [.avatar, .bubble, .edge, .size, .fps, .horizontal, .vertical]
        }
    }

    override func numberOfSections(in _: UITableView) -> Int { 3 }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int { rows(in: section).count }

    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 1: return String(localized: "运行方式", table: "PetHUD")
        case 2: return String(localized: "外观与位置", table: "PetHUD")
        default: return nil
        }
    }

    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0: return "默认关闭。这里只管理桌宠，不自动开启主应用后台保活，不修改通知或实时活动。窗口状态以下方核验结果为准。"
        case 1: return "独立运行不会为了桌宠保活主应用；随主应用退出指进程退出，不是退到后台。任务状态断联时不新建实例，也不把未知当成任务结束。仅手动显示须本轮明确点击，重开主应用不会恢复这次点击。关闭交互后触摸穿透，仍可在此关闭桌宠。"
        default: return "仅改变桌宠；外观在 HUD 回读后生效。水平位置写入会取消贴边。审批、问题和停止任务只能回到原会话处理；锁屏或熄屏时桌宠隐藏。此处可选择内置和外部角色，也可校验导入、替换、分享或移除角色包；选择和导入不会开启桌宠。"
        }
    }

    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = rows(in: indexPath.section)[indexPath.row]
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        var content = UIListContentConfiguration.valueCell()
        content.text = title(for: row)
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        cell.selectionStyle = .none
        switch row {
        case .enabled: cell.accessoryView = toggle(content.text!, value: enabled, action: #selector(changeEnabled(_:)))
        case .interactive: cell.accessoryView = toggle(content.text!, value: interactive, action: #selector(changeInteractive(_:)))
        case .manual:
            let control = toggle(content.text!, value: manualActivation, action: #selector(changeManual(_:)))
            control.isEnabled = enabled
            cell.accessoryView = control
        case .status: content.secondaryText = statusText
        case .lifecycle: content.secondaryText = PetHUDChoice.lifecycle.selectedTitle
        case .avatar: content.secondaryText = PetHUDChoice.avatar.selectedTitle
        case .bubble: content.secondaryText = PetHUDChoice.bubble.selectedTitle
        case .edge: content.secondaryText = PetHUDChoice.edge.selectedTitle
        case .size: content.secondaryText = "\(Int(settings.size)) 点"
        case .fps: content.secondaryText = "\(Int(settings.fps)) 帧/秒"
        case .horizontal: content.secondaryText = "\(Int((settings.x * 100).rounded()))%"
        case .vertical: content.secondaryText = "\(Int((settings.y * 100).rounded()))%"
        }
        if ![Row.enabled, .interactive, .manual, .status].contains(row) {
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
        }
        cell.contentConfiguration = content
        return cell
    }

    private func title(for row: Row) -> String {
        switch row {
        case .enabled: return String(localized: "启用桌宠", table: "PetHUD")
        case .status: return String(localized: "实际运行状态", table: "PetHUD")
        case .lifecycle: return String(localized: "生命周期", table: "PetHUD")
        case .interactive: return String(localized: "允许桌宠交互", table: "PetHUD")
        case .manual: return String(localized: "本轮显示桌宠", table: "PetHUD")
        case .avatar: return String(localized: "角色", table: "PetHUD")
        case .bubble: return String(localized: "气泡显示", table: "PetHUD")
        case .edge: return String(localized: "贴边方式", table: "PetHUD")
        case .size: return String(localized: "角色大小", table: "PetHUD")
        case .fps: return String(localized: "动画帧率", table: "PetHUD")
        case .horizontal: return String(localized: "水平位置", table: "PetHUD")
        case .vertical: return String(localized: "垂直位置", table: "PetHUD")
        }
    }

    @objc private dynamic func toggle(_ label: String, value: Bool, action: Selector) -> UISwitch {
        let control = UISwitch()
        control.isOn = value
        control.accessibilityLabel = label
        control.addTarget(self, action: action, for: .valueChanged)
        return control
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
        tableView.reloadData()
        Task { [weak self] in
            await PetHUDSupervisor.shared.preferencesChanged(resetManualActivation: resetManualActivation)
            await self?.refreshStatus()
        }
        if !saved { presentNotice(title: "未确认设置写入", message: "未确认偏好同步成功，已重新读取当前设置。实际窗口状态仍以监督器核验为准。") }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        let row = rows(in: indexPath.section)[indexPath.row]
        if row == .avatar {
            let page = PetPackController { [weak self] in self?.didWrite(true) }
            navigationController?.pushViewController(page, animated: !UIAccessibility.isReduceMotionEnabled)
            return
        }
        let choice: PetHUDChoice?
        switch row {
        case .lifecycle: choice = .lifecycle
        case .avatar: choice = .avatar
        case .bubble: choice = .bubble
        case .edge: choice = .edge
        default: choice = nil
        }
        if let choice {
            let page = PetHUDChoiceController(choice: choice) { [weak self] in
                self?.didWrite(true, resetManualActivation: choice == .lifecycle)
            }
            navigationController?.pushViewController(page, animated: !UIAccessibility.isReduceMotionEnabled)
        } else if [.size, .fps, .horizontal, .vertical].contains(row) {
            editNumber(row)
        }
    }

    private func editNumber(_ row: Row) {
        let lower: Double = row == .size ? 32 : row == .fps ? 4 : 0
        let upper: Double = row == .size ? 144 : row == .fps ? 16 : 100
        let value = row == .size ? settings.size : row == .fps ? settings.fps : (row == .horizontal ? settings.x : settings.y) * 100
        let alert = UIAlertController(title: title(for: row), message: "请输入 \(Int(lower)) 至 \(Int(upper)) 的整数。", preferredStyle: .alert)
        alert.addTextField { field in
            field.keyboardType = .numberPad
            field.text = String(Int(value.rounded()))
            field.accessibilityLabel = self.title(for: row)
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let text = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let number = Double(text), number.isFinite, number >= lower, number <= upper else {
                presentNotice(title: "数值无效", message: "设置未写入。请输入指定范围内的整数。")
                return
            }
            // 写入前重新读取；只提交选中字段，不覆盖 HUD 刚保存的拖动位置。
            var updated = LPLoadSettings()
            let mask: LPFieldMask
            switch row {
            case .size: updated.size = number; mask = .size
            case .fps: updated.fps = number; mask = .rate
            case .horizontal: updated.x = number / 100; updated.edge = 0; mask = [.horizontal, .edge]
            default: updated.y = number / 100; mask = .vertical
            }
            didWrite(LPSaveFields(updated, mask))
        })
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
}

/// 选择页只写本项；每次根据原生回读显示选中态，不借选项页开启总开关。
private enum PetHUDChoice {
    case lifecycle, avatar, bubble, edge

    var title: String {
        switch self {
        case .lifecycle: return String(localized: "生命周期", table: "PetHUD")
        case .avatar: return String(localized: "角色", table: "PetHUD")
        case .bubble: return String(localized: "气泡显示", table: "PetHUD")
        case .edge: return String(localized: "贴边方式", table: "PetHUD")
        }
    }

    var options: [String] {
        switch self {
        case .lifecycle: return [String(localized: "独立运行", table: "PetHUD"), String(localized: "随主应用退出", table: "PetHUD"), String(localized: "仅活动任务时显示", table: "PetHUD"), String(localized: "仅手动显示", table: "PetHUD")]
        case .avatar: return [String(localized: "像素猫", table: "PetHUD"), String(localized: "像素少女", table: "PetHUD"), String(localized: "小马", table: "PetHUD"), String(localized: "鲸鱼", table: "PetHUD")]
        case .bubble: return [String(localized: "智能点按", table: "PetHUD"), String(localized: "仅手动展开", table: "PetHUD"), String(localized: "点按后自动收起", table: "PetHUD"), String(localized: "工作时保持展开", table: "PetHUD")]
        case .edge: return [String(localized: "自由放置", table: "PetHUD"), String(localized: "贴靠左侧", table: "PetHUD"), String(localized: "贴靠右侧", table: "PetHUD")]
        }
    }

    private static let avatars = ["builtin.cat", "builtin.girl", "builtin.pony", "builtin.whale"]
    var selected: Int? {
        switch self {
        case .lifecycle: return LPLoadLifecycle()
        case .avatar: return Self.avatars.firstIndex(of: LPLoadAvatarID())
        case .bubble: return Int(LPLoadSettings().bubbleMode)
        case .edge: return Int(LPLoadSettings().edge)
        }
    }
    var selectedTitle: String {
        guard let selected, options.indices.contains(selected) else { return "外部角色" }
        return options[selected]
    }
    func save(_ index: Int) -> Bool {
        guard options.indices.contains(index) else { return false }
        switch self {
        case .lifecycle: return LPSaveLifecycle(index)
        case .avatar: return LPSaveAvatarID(Self.avatars[index])
        case .bubble:
            var settings = LPLoadSettings(); settings.bubbleMode = Double(index)
            return LPSaveFields(settings, .bubbleMode)
        case .edge:
            var settings = LPLoadSettings(); settings.edge = Double(index)
            return LPSaveFields(settings, .edge)
        }
    }
}

@MainActor
private final class PetHUDChoiceController: TableController {
    private let choice: PetHUDChoice
    private let didUpdate: () -> Void

    init(choice: PetHUDChoice, didUpdate: @escaping () -> Void) {
        self.choice = choice
        self.didUpdate = didUpdate
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定桌宠选项") }
    override func viewDidLoad() { super.viewDidLoad(); title = choice.title }
    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { choice.options.count }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        let selected = choice.selected == indexPath.row
        var content = UIListContentConfiguration.cell()
        content.text = choice.options[indexPath.row]
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
        cell.accessoryType = selected ? .checkmark : .none
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = content.text
        cell.accessibilityTraits = selected ? [.button, .selected] : .button
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        let saved = choice.save(indexPath.row)
        tableView.reloadData()
        didUpdate()
        if !saved || choice.selected != indexPath.row {
            presentNotice(title: "未确认设置写入", message: "未确认偏好同步成功，已重新读取当前设置。")
        }
    }
}
