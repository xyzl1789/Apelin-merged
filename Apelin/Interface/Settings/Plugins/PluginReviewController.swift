import UIKit

/// 一次确认只提交本页持有的原生对象；页面文字不回传成摘要或权限参数。
@MainActor
final class PluginReviewController: TableController {
    private let review: PluginManagementReview
    private var busy = false
    private var attempted = false
    private var message = "请核对本次操作、完整审核摘要及全部能力；返回即取消确认"
    private var operation: Task<Void, Never>?

    init(review: PluginManagementReview) { self.review = review; super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定本次原生确认对象") }
    deinit { operation?.cancel() }
    override func viewDidLoad() {
        super.viewDidLoad()
        APPluginNativeSetProtectedRoot(view, true)
        title = "确认插件操作"
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }

    private var actionTitle: String {
        switch review.action {
        case .install: return review.previous == nil ? "确认导入（保持停用）" : "确认替换并清除旧授权"
        case .authorize: return "确认保存本摘要及完整能力授权（不启动）"
        case .disable: return "确认撤销授权并停用"
        case .remove: return "确认移除插件"
        @unknown default: return "不支持的操作"
        }
    }
    private var effect: String {
        switch review.action {
        case .install:
            return review.previous == nil ? "新增本次已校验的固定字节，不授权、不启动。" : "先停止原宿主，再替换同一标识符的全部固定文件；即使版本或字节相同，也清除旧授权并保持停用。"
        case .authorize: return "先确认旧宿主已回收，仅为本页固定摘要及完整能力保存新授权；不会启动宿主。授权不等于安全审计通过，也不批准任何工具调用。"
        case .disable: return "先撤销并确认原宿主回收，再持久化停用并回读；任一步失败都不会自动重启。停止成功但写入失败时，磁盘旧授权可能仍在。"
        case .remove: return "先撤销并确认原宿主回收，再移除本次核验的目录文件。未知替换对象不会获得删除授权；失败可能已发生部分变更，必须回读。"
        @unknown default: return "此操作不可提交。"
        }
    }
    override func numberOfSections(in _: UITableView) -> Int { 4 }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return review.previous == nil ? 3 : 5
        case 1: return 4
        case 2: return max(1, review.capabilities.count)
        default: return 2
        }
    }
    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: return "本次固定快照"
        case 1: return "本次审核摘要（完整）"
        case 2: return "本次完整能力集"
        default: return "人工确认"
        }
    }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0: return effect
        case 1: return "摘要绑定原始清单、入口及面板资源（如有）的固定字节，不是安全证明。名称、版本与作者自述不授予权限；请先自行审阅来源。确认后目标变化会拒绝操作，不重新读取原始文件提供者 URL。"
        case 2: return PluginManagementPresentation.runtimeBoundary
        default: return attempted ? "本次确认已结束，不可再次提交。返回详情或列表重新读取；失败不表示磁盘未变，也不会恢复旧实例。" : "不支持部分授权、默认授权或更新后继承授权；确认后仍需单独点击启动。"
        }
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch indexPath.section {
        case 0:
            switch indexPath.row {
            case 0: return PluginManagementPresentation.cell("插件自述名称", detail: review.name)
            case 1: return PluginManagementPresentation.cell("标识符", detail: review.identifier)
            case 2: return PluginManagementPresentation.cell("本次版本自述", detail: review.version)
            case 3: return PluginManagementPresentation.cell("原版本与授权", detail: review.previous.map { "\($0.version) · \($0.enabled ? "授权已保存" : "未授权／已停用")" })
            default: return PluginManagementPresentation.cell("原审核摘要", detail: review.previous?.reviewDigest, monospaced: true)
            }
        case 1:
            switch indexPath.row {
            case 0: return PluginManagementPresentation.cell("清单、入口与面板资源的固定字节摘要", detail: review.digest, monospaced: true)
            case 1: return PluginManagementPresentation.cell("查看本次 manifest.json 原文", action: true, enabled: !busy)
            case 2: return PluginManagementPresentation.cell("查看本次 backend.js 原文", action: true, enabled: !busy)
            default: return PluginManagementPresentation.cell("固定面板资源", detail: review.resourcePaths.isEmpty ? "没有面板资源" : review.resourcePaths.joined(separator: "\n"), monospaced: true)
            }
        case 2:
            guard !review.capabilities.isEmpty else { return PluginManagementPresentation.cell("无声明能力") }
            let value = review.capabilities[indexPath.row]
            return PluginManagementPresentation.cell(value, detail: PluginManagementPresentation.capability(value))
        default:
            if indexPath.row == 0 { return PluginManagementPresentation.cell("操作结果", detail: message) }
            return PluginManagementPresentation.cell(actionTitle, action: true, enabled: !busy && !attempted, destructive: review.action != .authorize)
        }
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        if indexPath.section == 1, !busy, indexPath.row == 1 || indexPath.row == 2 {
            let manifest = indexPath.row == 1
            navigationController?.pushViewController(PluginReviewedTextController(title: manifest ? "固定清单原文" : "固定源码原文", source: manifest ? review.manifestJSON : review.entrySource), animated: !UIAccessibility.isReduceMotionEnabled)
            return
        }
        guard indexPath.section == 3, indexPath.row == 1, !busy, !attempted else { return }
        confirmCommit()
    }
    @objc private dynamic func confirmCommit() {
        guard !busy, !attempted, presentedViewController == nil else { return }
        let capabilities = review.capabilities.isEmpty ? "无声明能力" : review.capabilities.joined(separator: "\n")
        let alert = UIAlertController(title: "确认本次插件操作？", message: "插件：\(review.identifier)\n审核摘要：\(review.digest)\n完整能力：\n\(capabilities)\n\n\(effect)", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: actionTitle, style: review.action == .authorize ? .default : .destructive) { [weak self] _ in self?.commit() })
        alert.loadViewIfNeeded()
        APPluginNativeSetProtectedRoot(alert.view, true)
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func commit() {
        guard !busy, !attempted else { return }
        attempted = true
        busy = true
        message = "正在撤销旧宿主、等待回收并提交回读；不自动重启"
        tableView.reloadData()
        let pending = review
        operation = Task { [weak self] in
            defer { self?.busy = false; self?.operation = nil; self?.tableView.reloadData() }
            do {
                let result = try await PluginManagementService.commit(pending)
                // 不在成功回读后抛 CancellationError，避免把已经发生的修改说成“已取消”。
                if result.removed { self?.message = "已确认移除；没有自动启动任何插件" }
                else if let record = result.record {
                    self?.message = record.enabled ? "已回读确认本摘要与完整能力授权已保存；宿主未启动" : "已回读确认当前记录停用；宿主未启动"
                }
                if !result.warnings.isEmpty { self?.message += "\n" + result.warnings.joined(separator: "\n") }
            } catch {
                self?.message = "未能确认本次操作：\(error.localizedDescription)\n请返回重新读取。旧宿主不会自动恢复；磁盘可能仍是旧状态，也可能已经变更。"
            }
        }
    }
}
