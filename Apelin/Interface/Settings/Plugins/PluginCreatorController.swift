import UIKit

/// 主UI只打开并填入未发送草稿，已有草稿由主UI确认，不授予执行权限。
@MainActor
enum PluginCreatorPresentation {
    static var openDraft: ((UIViewController, String) -> Bool)?
}

@MainActor
final class PluginCreatorController: TableController {
    @objc private dynamic var busy = false
    @objc private dynamic var hint = "可生成不启用的基础草稿，或准备给智能体的需求文字"
    private var operation: Task<Void, Never>?
    init() { super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用创建插件入口") }
    deinit { operation?.cancel() }
    override func viewDidLoad() { super.viewDidLoad(); title = "创建插件" }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }
    override func numberOfSections(in _: UITableView) -> Int { 2 }
    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int { section == 0 ? 2 : 1 }
    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 0 ? "基础草稿只有 manifest.json 与 backend.js，未经授权、不会启动，也不扩大任何权限。智能体需求只在明确点击后准备，不使用商店或日志的文字自动发任务。" : nil
    }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 1 { return PluginManagementPresentation.cell("创建结果", detail: hint) }
        return PluginManagementPresentation.cell(indexPath.row == 0 ? "创建基础插件草稿…" : "让智能体协助创建…", action: true, enabled: !busy)
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard indexPath.section == 0, !busy else { return }
        if indexPath.row == 0 { createDraft() } else { prepareAgentRequest() }
    }
    @objc private dynamic func createDraft() {
        let alert = UIAlertController(title: "新建基础草稿", message: "填写唯一的小写插件标识及中文显示名称；创建仍需下一页审核确认。", preferredStyle: .alert)
        alert.addTextField { $0.placeholder = "com.xyzl.my-plugin"; $0.autocapitalizationType = .none; $0.autocorrectionType = .no; $0.accessibilityLabel = "插件标识符" }
        alert.addTextField { $0.placeholder = "插件中文名称"; $0.accessibilityLabel = "插件显示名称" }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "准备审核", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let identifier = alert?.textFields?.first?.text ?? "", name = alert?.textFields?.last?.text ?? ""
            busy = true; tableView.reloadData()
            operation = Task { [weak self] in
                defer { self?.busy = false; self?.operation = nil; self?.tableView.reloadData() }
                do {
                    let review = try await PluginManagementService.create(identifier: identifier, name: name)
                    try Task.checkCancellation()
                    guard let self, navigationController?.topViewController === self else { return }
                    navigationController?.pushViewController(PluginReviewController(review: review), animated: !UIAccessibility.isReduceMotionEnabled)
                } catch { self?.hint = "未创建草稿：\(error.localizedDescription)" }
            }
        })
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    @objc private dynamic func prepareAgentRequest() {
        let alert = UIAlertController(title: "准备创建需求", message: "你希望插件增加什么能力？只准备文字，不自动执行、授权或启用。", preferredStyle: .alert)
        alert.addTextField { $0.placeholder = "描述所需功能"; $0.accessibilityLabel = "插件功能需求" }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "打开对话草稿", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let requirement = String((alert?.textFields?.first?.text ?? "").prefix(4096))
            let prompt = "请协助创建兼容 Luros v1.0.8 的 JS 插件。需求：\(requirement)\n先确认能力与安全边界，再写 manifest.json、backend.js 及可选 ui/ 资源。保持原有数据，不自动授予权限或启动插件；导入、摘要审核和启动由用户分别确认。"
            if PluginCreatorPresentation.openDraft?(self, prompt) == true {
                hint = "创建需求已交给未发送草稿入口；没有发送任务或授权插件。"
            } else {
                hint = "对话草稿入口未接纳本次需求，未发送任务；可用次级按钮复制需求。"
            }
            tableView.reloadData()
        })
        alert.addAction(UIAlertAction(title: "复制／分享需求文字", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let requirement = String((alert?.textFields?.first?.text ?? "").prefix(4096))
            let prompt = "请协助创建兼容 Luros v1.0.8 的 JS 插件。需求：\(requirement)\n先确认能力与安全边界，再写 manifest.json、backend.js 及可选 ui/ 资源。保持原有数据，不自动授予权限或启动插件；导入、摘要审核和启动由用户分别确认。"
            let sheet = UIActivityViewController(activityItems: [prompt], applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = view
            sheet.popoverPresentationController?.sourceRect = view.bounds
            present(sheet, animated: !UIAccessibility.isReduceMotionEnabled)
        })
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
}
