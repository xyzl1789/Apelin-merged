import UIKit

/// 同源目录只供浏览；下载、固定字节审核、提交各有明确的人工边界。
@MainActor
final class PetStoreController: TableController {
    private struct Row: Equatable {
        let id: String
        let title: String
        let detail: String
        var actionable = false
        var selected = false
    }
    private lazy var dataSource = TableDataSource<Int, String, Row>(tableView: tableView, identifier: { $0.id }) { _, _, row in
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        content.secondaryText = row.detail
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        cell.contentConfiguration = content
        cell.selectionStyle = row.actionable ? .default : .none
        cell.accessoryType = row.actionable ? .disclosureIndicator : .none
        if row.selected {
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = "\(row.title)，\(row.detail)"
            cell.accessibilityTraits = [.button, .selected]
        }
        return cell
    }
    private let didUpdate: () -> Void
    private var catalog: [PetStoreCatalogEntry] = []
    private var installed: [PetStoreInstalled] = []
    private var warnings: [String] = []
    @objc private dynamic var status = "正在读取官方目录"
    @objc private dynamic var busy = false
    @objc private dynamic var stale = false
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
        title = "官方商店 · LurosPets"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "重新读取", primaryAction: UIAction { [weak self] _ in self?.reloadCatalog() })
        dataSource.headerTitle = { section in section == 1 ? "1103945342/LurosPets" : section == 2 ? "保留的未载入条目" : nil }
        dataSource.footerTitle = { section in
            section == 1 ? "与原版使用同一官方源。目录不是安装授权；点开后先确认下载，再核对冻结包的完整摘要并确认安装。更新不会自动选择角色、开启桌宠或主应用保活。内置更新可从角色管理恢复。官方源目前不提供签名或校验摘要，本地摘要仅标识本次审核字节，不是作者身份证明。" : nil
        }
        reloadCatalog()
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }
    @objc private dynamic func updateBusy(_ value: Bool) {
        busy = value
        navigationItem.rightBarButtonItem?.isEnabled = !value
        updateRows()
    }
    @objc private dynamic func updateRows() {
        let byID = Dictionary(installed.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        var rows: [Row] = []
        for entry in catalog {
            let local = byID[entry.identifier]
            let label: String
            if let local { label = local.version == entry.version ? "已安装 · \(entry.version)" : "可更新：\(local.version) → \(entry.version)" }
            else { label = entry.builtin ? "内置角色 · 可下载覆盖 \(entry.version)" : "可下载 · \(entry.version)" }
            rows.append(Row(id: entry.identifier, title: entry.name,
                            detail: [label, entry.author, entry.summary].filter { !$0.isEmpty }.joined(separator: "\n"),
                            actionable: !busy && !stale, selected: local?.version == entry.version))
        }
        if rows.isEmpty { rows = [Row(id: "_empty", title: "尚未载入远程角色", detail: "可点“重新读取”连接官方目录；失败不会改动本地角色。")] }
        var sections = [(0, [Row(id: "_status", title: status, detail: PetStoreService.source)]), (1, rows)]
        if !warnings.isEmpty { sections.append((2, warnings.enumerated().map { Row(id: "_warning\($0.offset)", title: $0.element, detail: "原文件保留，未自动清理。") })) }
        // provider 会创建新 cell；状态与操作变化用重载，不要求返回旧实例。
        dataSource.update(sections, reconfigure: false)
    }
    @objc private dynamic func reloadCatalog() {
        guard !busy else { return }
        status = "正在读取官方目录"
        dataSource.beginLoad()
        updateBusy(true)
        operation = Task { [weak self] in
            do {
                let entries = try await PetStoreService.catalog()
                let listing = try await PetStoreService.listing()
                try Task.checkCancellation()
                guard let self else { return }
                catalog = entries
                installed = listing.records
                warnings = listing.warnings
                stale = false
                status = "官方目录共 \(entries.count) 个角色"
            } catch is CancellationError { self?.stale = true; self?.status = "读取已取消，旧目录仅供查看" }
            catch { self?.stale = true; self?.status = "未能重新读取：\(error.localizedDescription)；旧目录仅供查看" }
            self?.operation = nil
            self?.updateBusy(false)
        }
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard !busy, !stale, let row = dataSource.value(at: indexPath), row.actionable,
              let entry = catalog.first(where: { $0.identifier == row.id }) else { return }
        updateBusy(true)
        Self.presentDownload(entry: entry, from: self) { [weak self] in
            self?.updateBusy(false)
            self?.didUpdate()
            self?.reloadCatalog()
        }
    }

    /// 设置首页与独立目录复用同一个确认链，不需要再打开一个商店详情页。
    static func presentDownload(entry: PetStoreCatalogEntry, from presenter: UIViewController, didFinish: @escaping () -> Void) {
        PetStoreDownloadFlow(entry: entry, presenter: presenter, didFinish: didFinish).begin()
    }
}

/// 仅由当前确认框或进行中的任务持有；不持有来源 URL，不替换角色选择或开关。
@MainActor
private final class PetStoreDownloadFlow {
    private let entry: PetStoreCatalogEntry
    private weak var presenter: UIViewController?
    private let didFinish: () -> Void
    private weak var prompt: UIAlertController?
    private var operation: Task<Void, Never>?
    private var busy = false
    private var finished = false

    init(entry: PetStoreCatalogEntry, presenter: UIViewController, didFinish: @escaping () -> Void) {
        self.entry = entry
        self.presenter = presenter
        self.didFinish = didFinish
    }
    deinit { operation?.cancel() }

    private var canPresent: Bool {
        guard let presenter, presenter.viewIfLoaded?.window != nil,
              !presenter.isBeingDismissed, presenter.presentedViewController == nil else { return false }
        return presenter.navigationController.map { $0.topViewController === presenter } ?? true
    }
    private func finish() {
        guard !finished else { return }
        finished = true
        operation = nil
        didFinish()
    }
    private func show(_ alert: UIAlertController) {
        guard canPresent else { finish(); return }
        prompt = alert
        presenter?.present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func dismissPrompt() async {
        guard let alert = prompt, alert.presentingViewController != nil else { prompt = nil; return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            alert.dismiss(animated: false) { continuation.resume() }
        }
        prompt = nil
    }
    func begin() {
        let message = "\(entry.name)\n\(entry.identifier) · \(entry.version)\n\(entry.summary)\n\n来源：\(PetStoreService.source)\n最多 32 MiB，只读取 PNG/JPEG 和清单；下载结束后仍须核对固定摘要并确认安装。本地已有角色的替换也会再次确认。"
        let alert = UIAlertController(title: "下载并审核角色？", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [self] _ in finish() })
        // 确认框持有这次流程；任务开始后由任务持有，避免页面保留临时下载对象。
        alert.addAction(UIAlertAction(title: "下载并审核", style: .default) { [self] _ in self.download(entry) })
        show(alert)
    }
    private func download(_ entry: PetStoreCatalogEntry) {
        guard !busy, !finished else { return }
        busy = true
        operation = Task { [self] in
            await dismissPrompt()
            guard canPresent else { finish(); return }
            let loading = UIAlertController(title: "正在下载并审核", message: entry.name, preferredStyle: .alert)
            loading.addAction(UIAlertAction(title: "取消下载", style: .cancel) { [weak self] _ in self?.operation?.cancel() })
            show(loading)
            do {
                let review = try await PetStoreService.prepare(entry)
                try Task.checkCancellation()
                await dismissPrompt()
                busy = false
                guard canPresent else { finish(); return }
                confirm(review, name: entry.name)
            } catch {
                await dismissPrompt()
                busy = false
                if Task.isCancelled { finish() }
                else { notice("未能准备角色包", error.localizedDescription) }
            }
        }
    }
    private func confirm(_ review: PetStoreReview, name: String) {
        let target = review.replacing.map { "将替换当前本地版本 \($0.version) 的完整包。" }
            ?? (review.builtin ? "将新增内置角色的本地覆盖；应用内原版保持不变。" : "将新增一个外部角色包。")
        let size = ByteCountFormatter.string(fromByteCount: Int64(review.totalBytes), countStyle: .file)
        let alert = UIAlertController(title: review.replacing == nil ? "安装已审核角色？" : "更新已审核角色？",
                                      message: "\(name)\n\(review.identifier) · \(review.version) · \(size)\n\(target)\n来源：\(review.source)\n\n本次审核 SHA-256：\n\(review.digest)\n\n只提交这些固定字节，不重新联网；确认后目标变化会拒绝。不会自动选择或启用桌宠。",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [self] _ in finish() })
        alert.addAction(UIAlertAction(title: review.replacing == nil ? "安装" : "确认更新", style: .default) { [self] _ in self.install(review) })
        show(alert)
    }
    private func install(_ review: PetStoreReview) {
        guard !busy, !finished else { return }
        busy = true
        operation = Task { [self] in
            await dismissPrompt()
            // 原子提交开始后不提供抢先取消；等待提交、回读及刷新通知结束。
            if canPresent { show(UIAlertController(title: "正在安装已审核角色", message: entry.name, preferredStyle: .alert)) }
            var failure: String?
            do {
                try await PetStoreService.install(review)
                _ = try await PetStoreService.listing()
            } catch {
                failure = "\(error.localizedDescription)\n发布后故障可能已更新，请重新读取；不会自动重试或开启桌宠。"
            }
            await dismissPrompt()
            LPClearExternalAvatarCache()
            LPNotifyPetAppearanceChanged()
            busy = false
            if let failure { notice("未能确认角色更新", failure) }
            else { finish() }
        }
    }
    private func notice(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "知道了", style: .cancel) { [self] _ in finish() })
        show(alert)
    }
}
