import ApelinProtocol
import UIKit

/// 根页结构对齐 Luros 93341227；启停仍只经监督器，下载仍须审核固定字节。
@MainActor
final class PetHUDSettingsController: TableController {
    private enum Section: Hashable { case control, appearance, installedPets, remoteCatalog }
    private enum Row: Hashable {
        case enabled, lifecycle, interaction
        case bubble, size, fps, resetPosition
        case installedAvatar(String), refreshCatalog, remoteAvatar(String), catalogEmpty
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
    @objc private dynamic var avatarName = String(localized: "Tabby Cat")
    @objc private dynamic var statusText = String(localized: "Off")
    @objc private dynamic var enabledIntent: UInt64 = 0
    @objc private dynamic var previewActive = false
    private var records: [InstalledPetPack] = []
    private var official: [PetStoreInstalled] = []
    private var catalog: [PetStoreCatalogEntry] = []
    private var downloadingIDs: Set<String> = []
    private var localCurrent = false
    private var loadingLocal = false
    private var loadingCatalog = false
    private var catalogCurrent = false
    private var catalogStatus: String?
    private var busy = false
    private var poller: Task<Void, Never>?
    private var localLoad: Task<Void, Never>?
    private var catalogLoad: Task<Void, Never>?
    private var operation: Task<Void, Never>?
    private var builtinNames: [String] {
        [String(localized: "Tabby Cat"), String(localized: "Starlight Girl"),
         String(localized: "Rainbow Pony"), String(localized: "Blue Whale")]
    }

    init() { super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用 init()") }
    deinit { poller?.cancel(); localLoad?.cancel(); catalogLoad?.cancel(); operation?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Desktop Pet")
        navigationItem.backButtonDisplayMode = .minimal
        dataSource.allowsEditing = true
        dataSource.headerTitle = { section in
            switch section {
            case .control: return String(localized: "Floating HUD")
            case .appearance: return String(localized: "Bubble & Appearance")
            case .installedPets: return String(localized: "Installed Pets")
            case .remoteCatalog: return String(localized: "Official Store · LurosPets")
            }
        }
        dataSource.footerTitle = { section in
            switch section {
            case .control:
                return String(localized: "Tap the pet to toggle its Ark Pixel marquee bubble. Drag near a screen edge to dock, or long-press for active conversations and controls.")
            case .installedPets:
                return String(localized: "Swipe left to remove a downloaded pet pack or reset a hot-updated built-in pet.")
            case .remoteCatalog:
                return String(localized: "Hot-updates sprite sheets directly from github.com/1103945342/LurosPets without restarting Luros.")
            case .appearance:
                return nil
            }
        }
        preview.frame = CGRect(x: 0, y: 0, width: 320, height: 124)
        tableView.tableHeaderView = preview
        reloadPreferences()
        refreshCatalog(silent: true)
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
        guard width > 0, abs(preview.frame.width - width) > 0.5 else { return }
        preview.frame = CGRect(x: 0, y: 0, width: width, height: 124)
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
        else { avatarName = builtinNames[0] }
    }
    @objc private dynamic func reloadPreferences() {
        guard !sliderTracking else { return }
        readPreferences()
        updateRows()
        preview.invalidateAppearance()
    }
    private func refreshStatus() async {
        let intent = enabledIntent
        await PetHUDSupervisor.shared.refresh()
        let status = await PetHUDSupervisor.shared.settingsStatus()
        guard !Task.isCancelled, enabledIntent == intent else { return }
        statusText = status.summary
        // 监督器设置接口不暴露 windowReady；复用现有只读协议，不改监督和授权层。
        do {
            let window = try await ApelinService.app.petHUDStatus()
            guard !Task.isCancelled, enabledIntent == intent else { return }
            previewActive = window.windowReady
        } catch {
            guard !Task.isCancelled, enabledIntent == intent else { return }
            previewActive = false
        }
        guard !sliderTracking else { return }
        readPreferences()
        updateRows()
    }
    @objc private dynamic func updatePreview(size: Double, fps: Double) {
        preview.configure(avatarID: avatarID, avatarName: avatarName, statusText: statusText, fps: fps, active: previewActive)
        fitPreview()
    }
    @objc private dynamic func updateRows() {
        guard !sliderTracking else { return }
        let controls = [Content(id: .enabled, title: String(localized: "Show Desktop Pet"), value: statusText, switchOn: enabled),
                        Content(id: .interaction, title: String(localized: "Interaction Mode"), value: PetHUDChoice.interaction.selectedTitle),
                        Content(id: .lifecycle, title: String(localized: "Background Lifecycle"), value: PetHUDChoice.lifecycle.selectedTitle)]
        var installed = PetStoreService.builtinIDs.enumerated().map { index, identifier in
            let override = official.first { $0.identifier == identifier }
            return Content(id: .installedAvatar(identifier), title: override?.name ?? builtinNames[index],
                           value: override.map { String(localized: "Built-in · v\($0.version)") } ?? String(localized: "Built-in"),
                           available: !busy && !loadingLocal, selected: avatarID == identifier)
        }
        installed += records.map { record in
            Content(id: .installedAvatar(record.identifier), title: record.name,
                    value: record.version.isEmpty ? String(localized: "Downloaded") : "v\(record.version)",
                    available: !busy && localCurrent, selected: avatarID == record.identifier)
        }
        var remote = [Content(id: .refreshCatalog,
                              title: loadingCatalog ? String(localized: "Checking 1103945342/LurosPets…") : String(localized: "Check Official Pet Repository"),
                              value: catalogStatus, available: !loadingCatalog && !busy, busy: loadingCatalog)]
        if catalog.isEmpty && !loadingCatalog {
            remote.append(Content(id: .catalogEmpty, title: String(localized: "No Remote Pets Loaded"),
                                  value: String(localized: "Tap above to fetch pets from 1103945342/LurosPets."), available: false))
        }
        remote += catalog.map { entry in
            let localVersion = records.first(where: { $0.identifier == entry.identifier })?.version
                ?? official.first(where: { $0.identifier == entry.identifier })?.version
            let isBuiltin = PetStoreService.builtinIDs.contains(entry.identifier)
            let label: String
            if downloadingIDs.contains(entry.identifier) {
                label = String(localized: "Downloading…")
            } else if let localVersion {
                label = localVersion == entry.version ? String(localized: "Installed · v\(entry.version)") : String(localized: "Update available · v\(entry.version)")
            } else if isBuiltin {
                // 原件将无本地覆盖的内置角色也视为已安装（version == nil）。
                label = String(localized: "Update available · v\(entry.version)")
            } else {
                label = entry.summary.isEmpty ? "v\(entry.version)" : entry.summary
            }
            return Content(id: .remoteAvatar(entry.identifier), title: entry.name, value: label,
                           available: !busy && !loadingCatalog && catalogCurrent && localCurrent && !downloadingIDs.contains(entry.identifier),
                           selected: localVersion == entry.version, busy: downloadingIDs.contains(entry.identifier))
        }
        // 保留跟踪中的滑条与异步读取失败时的不可操作快照，不以旧列表授权操作。
        dataSource.update([
            (.control, controls),
            (.appearance, [Content(id: .bubble, title: String(localized: "Mini Bubble Timing"), value: PetHUDChoice.bubble.selectedTitle),
                           Content(id: .size, title: String(localized: "Pet Size"), value: "\(Int(settings.size)) pt", number: settings.size),
                           Content(id: .fps, title: String(localized: "Animation Frame Rate"), value: "\(Int(settings.fps)) fps", number: settings.fps),
                           Content(id: .resetPosition, title: String(localized: "Reset Position"))]),
            (.installedPets, installed),
            (.remoteCatalog, remote)
        ], reconfigure: false)
        updatePreview(size: settings.size, fps: settings.fps)
    }
    private func cell(for row: Content) -> UITableViewCell {
        if let value = row.switchOn {
            let cell = tableView.dequeueReusableCell(withIdentifier: "pet-switch")
                ?? UITableViewCell(style: .subtitle, reuseIdentifier: "pet-switch")
            var content = cell.defaultContentConfiguration()
            content.text = row.title
            content.secondaryText = row.value
            content.secondaryTextProperties.color = .secondaryLabel
            cell.contentConfiguration = content
            cell.selectionStyle = .none
            let toggle = (cell.accessoryView as? UISwitch) ?? UISwitch()
            toggle.isOn = value
            toggle.accessibilityLabel = row.title
            toggle.removeTarget(nil, action: nil, for: .allEvents)
            toggle.addTarget(self, action: #selector(changeEnabled(_:)), for: .valueChanged)
            cell.accessoryView = toggle
            return cell
        }
        if let number = row.number {
            let cell = tableView.dequeueReusableCell(withIdentifier: "pet-slider") as? PetHUDSliderCell
                ?? PetHUDSliderCell(style: .default, reuseIdentifier: "pet-slider")
            let size = row.id == .size
            cell.configure(title: row.title, valueText: row.value ?? "", value: Float(number),
                           min: size ? 32 : 4, max: size ? 144 : 16, step: size ? 2 : 1) { [weak self] value in
                self?.saveSlider(value, size: size)
            }
            return cell
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: "pet-row")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "pet-row")
        var content = UIListContentConfiguration.valueCell()
        content.text = row.title
        content.secondaryText = row.value
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryView = nil
        cell.selectionStyle = row.available ? .default : .none
        cell.isUserInteractionEnabled = row.available
        cell.accessoryType = .none
        cell.accessibilityTraits = .button
        switch row.id {
        case .interaction, .lifecycle, .bubble: cell.accessoryType = .disclosureIndicator
        case .installedAvatar, .remoteAvatar:
            cell.accessoryType = row.selected ? .checkmark : .none
            cell.accessibilityTraits = row.selected ? [.button, .selected] : .button
        default: break
        }
        if row.busy {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            cell.accessoryView = spinner
        }
        return cell
    }
    @objc private dynamic func saveSlider(_ value: Float, size: Bool) {
        guard value.isFinite else { return }
        var updated = LPLoadSettings()
        if size { updated.size = Double(value) } else { updated.fps = Double(value) }
        let mask: LPFieldMask = size ? .size : .rate
        let saved = LPSaveFields(updated, mask)
        readPreferences()
        updatePreview(size: settings.size, fps: settings.fps)
        didWrite(saved)
    }
    @objc private dynamic func changeEnabled(_ control: UISwitch) {
        let requested = control.isOn
        guard enabledIntent < UInt64.max else { return }
        enabledIntent += 1
        let intent = enabledIntent
        let saved = LPSaveEnabled(requested)
        readPreferences()
        updateRows()
        Task { [weak self] in
            await PetHUDSupervisor.shared.preferencesChanged(resetManualActivation: true)
            // 原版唯一开关的明确手动点击，不能从持久偏好重放手动启动。
            if saved, self?.enabledIntent == intent, LPLoadEnabled() == requested,
               LPLoadLifecycle() == PetHUDLifecycleMode.manualOnly.rawValue {
                await PetHUDSupervisor.shared.setManualActivation(requested)
            }
            await self?.refreshStatus()
        }
        if !saved { presentError(CocoaError(.fileWriteUnknown)) }
    }
    @objc private dynamic func didWrite(_ saved: Bool, resetManualActivation: Bool = false) {
        readPreferences()
        updateRows()
        Task { [weak self] in
            await PetHUDSupervisor.shared.preferencesChanged(resetManualActivation: resetManualActivation)
            await self?.refreshStatus()
        }
        if !saved { presentError(CocoaError(.fileWriteUnknown)) }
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
        case .lifecycle, .bubble:
            openChoice(row.id == .lifecycle ? .lifecycle : .bubble)
        case .interaction: openChoice(.interaction)
        default: break
        }
    }
    private func openChoice(_ choice: PetHUDChoice) {
        let page = PetHUDChoiceController(choice: choice) { [weak self] saved in
            self?.didWrite(saved, resetManualActivation: choice == .lifecycle)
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
        updateRows()
        localLoad = Task { [weak self] in
            do {
                let listing = try await PetPackService.listing()
                let overrides = try await PetStoreService.officialListing()
                try Task.checkCancellation()
                guard let self else { return }
                records = listing.records
                official = overrides.records
                localCurrent = true
                let warnings = listing.warnings + overrides.warnings
                if !warnings.isEmpty {
                    presentError(NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadCorruptFile.rawValue,
                                         userInfo: [NSLocalizedDescriptionKey: warnings.joined(separator: "\n")]))
                }
            } catch {
                // 不以空数组替代失败的读取；旧快照仅展示，不能选择外部角色或删除。
                if !Task.isCancelled { self?.presentError(error) }
            }
            self?.loadingLocal = false; self?.localLoad = nil
            self?.readPreferences(); self?.updateRows()
        }
    }
    private func refreshCatalog(silent: Bool = false) {
        guard !busy, !loadingCatalog else { return }
        loadingCatalog = true; catalogCurrent = false
        catalogStatus = nil
        reloadInstalled()
        dataSource.beginLoad()
        updateRows()
        catalogLoad = Task { [weak self] in
            do {
                let entries = try await PetStoreService.catalog()
                try Task.checkCancellation()
                guard let self else { return }
                catalog = entries; catalogCurrent = true
                catalogStatus = String(localized: "\(entries.count) pets available")
            } catch {
                self?.catalogStatus = silent ? nil : error.localizedDescription
                if !silent { self?.presentError(error) }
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
        busy = true; updateRows()
        operation = Task { [weak self] in
            do {
                try await PetPackService.validate(record)
                try Task.checkCancellation()
                self?.saveAvatar(record.identifier)
            } catch { self?.presentError(error) }
            self?.busy = false; self?.operation = nil; self?.updateRows()
        }
    }
    private func saveAvatar(_ identifier: String) {
        let saved = LPSaveAvatarID(identifier)
        preview.invalidateAppearance()
        didWrite(saved)
        if saved && LPLoadAvatarID() != identifier {
            presentError(CocoaError(.fileWriteUnknown))
        }
    }
    override func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !busy, !loadingLocal, localCurrent, let row = dataSource.value(at: indexPath),
              case let .installedAvatar(identifier) = row.id else { return nil }
        let action: UIContextualAction
        if let record = official.first(where: { $0.identifier == identifier }) {
            action = UIContextualAction(style: .destructive, title: String(localized: "Delete")) { [weak self] _, _, done in
                done(false)
                self?.confirmRestore(record)
            }
        } else if let record = records.first(where: { $0.identifier == identifier }) {
            action = UIContextualAction(style: .destructive, title: String(localized: "Delete")) { [weak self] _, _, done in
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
        let alert = UIAlertController(title: record.name, message: "v\(record.version)", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Delete"), style: .destructive) { [weak self] _ in self?.removeRecord(record) })
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func removeRecord(_ record: InstalledPetPack) {
        guard !busy, localCurrent else { return }
        busy = true; localCurrent = false; updateRows()
        operation = Task { [weak self] in
            do { try await PetPackService.remove(record) }
            catch { self?.presentError(error) }
            self?.finishMutation()
        }
    }
    private func confirmRestore(_ record: PetStoreInstalled) {
        guard !busy, localCurrent, presentedViewController == nil else { return }
        let alert = UIAlertController(title: record.name, message: "v\(record.version)", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Delete"), style: .destructive) { [weak self] _ in self?.restoreRecord(record) })
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func restoreRecord(_ record: PetStoreInstalled) {
        guard !busy, localCurrent else { return }
        busy = true; localCurrent = false; updateRows()
        operation = Task { [weak self] in
            do { try await PetStoreService.restore(record) }
            catch { self?.presentError(error) }
            self?.finishMutation()
        }
    }
    private func presentError(_ error: Error) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: String(localized: "Desktop Pet Error"),
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Close"), style: .default))
        present(alert, animated: true)
    }
    private func finishMutation() {
        LPClearExternalAvatarCache(); LPNotifyPetAppearanceChanged()
        busy = false; operation = nil
        appearanceChanged()
    }
}

private enum PetHUDChoice {
    case lifecycle, bubble, interaction
    var title: String {
        switch self {
        case .lifecycle: return String(localized: "Background Lifecycle")
        case .bubble: return String(localized: "Mini Bubble Timing")
        case .interaction: return String(localized: "Interaction Mode")
        }
    }
    var titles: [String] {
        switch self {
        case .lifecycle:
            return [String(localized: "Always Keep Alive"), String(localized: "Stop When App Closes"),
                    String(localized: "Only During Active Tasks"), String(localized: "Manual Only")]
        case .bubble:
            return [String(localized: "Tap Toggle + Urgent Alerts"), String(localized: "Tap Toggle Only"),
                    String(localized: "Tap Show + Auto-Hide"), String(localized: "Always Show While Busy")]
        case .interaction:
            return [String(localized: "Interactive (tap, drag & long-press menu)"),
                    String(localized: "Pass-Through (touches go to app below)")]
        }
    }
    var options: [String] {
        let subtitles: [String]
        switch self {
        case .lifecycle:
            subtitles = [String(localized: "Survives closing Luros and resumes automatically on launch."),
                         String(localized: "Runs across other apps, and closes if you swipe Luros away."),
                         String(localized: "Shows while conversations are busy and hides after all turn idle."),
                         String(localized: "Starts and stops only when you toggle it.")]
        case .bubble:
            subtitles = [String(localized: "Tap to toggle, and automatically flash approvals, completions, or errors."),
                         String(localized: "Shows or hides only when you tap the pet."),
                         String(localized: "Tap to show and automatically fold away after a few seconds."),
                         String(localized: "Remains visible while sessions are running and hides when idle.")]
        case .interaction: return titles
        }
        return zip(titles, subtitles).map { pair in "\(pair.0) — \(pair.1)" }
    }
    var selected: Int {
        switch self {
        case .lifecycle: return LPLoadLifecycle()
        case .bubble: return Int(LPLoadSettings().bubbleMode)
        case .interaction: return LPLoadInteractive() ? 0 : 1
        }
    }
    var selectedTitle: String { titles.indices.contains(selected) ? titles[selected] : titles[0] }
    func save(_ index: Int) -> Bool {
        guard options.indices.contains(index) else { return false }
        switch self {
        case .lifecycle: return LPSaveLifecycle(index)
        case .bubble:
            var value = LPLoadSettings()
            value.bubbleMode = Double(index)
            return LPSaveFields(value, .bubbleMode)
        case .interaction: return LPSaveInteractive(index == 0)
        }
    }
}

/// 固定原件 SettingChoiceController 的宠物专属副本；布局和文字不变。
/// 保留已验证的 reload 路径，并以偏好回读选中态，避免重引入 reconfigure 崩溃。
@MainActor
private final class PetHUDChoiceController: TableController {
    private enum Section: Hashable { case options }
    private struct Row: Equatable {
        let index: Int
        let title: String
        let selected: Bool
    }
    private let choice: PetHUDChoice
    private let choose: (Bool) -> Void
    private lazy var dataSource = TableDataSource<Section, Int, Row>(
        tableView: tableView,
        identifier: { $0.index }
    ) { [weak self] table, _, row in
        self?.cell(in: table, row: row)
    }
    init(choice: PetHUDChoice, choose: @escaping (Bool) -> Void) {
        self.choice = choice
        self.choose = choose
        super.init(style: .insetGrouped)
        title = choice.title
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(title:options:selected:choose:)") }
    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.backButtonDisplayMode = .minimal
        updateRows()
    }
    @objc private dynamic func updateRows() {
        dataSource.update([(.options, choice.options.enumerated().map { index, title in
            Row(index: index, title: title, selected: index == choice.selected)
        })], reconfigure: false)
    }
    private func cell(in tableView: UITableView, row: Row) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "setting-choice")
            ?? UITableViewCell(style: .default, reuseIdentifier: "setting-choice")
        var content = cell.defaultContentConfiguration()
        content.text = row.title
        cell.contentConfiguration = content
        cell.accessoryType = row.selected ? .checkmark : .none
        cell.accessibilityTraits = row.selected ? [.button, .selected] : [.button]
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath), row.index != choice.selected else { return }
        let saved = choice.save(row.index)
        choose(saved && choice.selected == row.index)
        updateRows()
    }
}
