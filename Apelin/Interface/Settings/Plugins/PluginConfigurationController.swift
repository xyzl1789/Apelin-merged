import UIKit

/// 独立入口与详情页使用同一配置编辑器，避免复制保存和摘要校验逻辑。
@MainActor
final class PluginConfigurationController: TableController {
    private let record: InstalledPlugin
    private let editor: PluginConfigurationEditor

    init(record: InstalledPlugin) {
        self.record = record
        editor = PluginConfigurationEditor(record: record)
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定配置所属的固定插件快照") }

    override func viewDidLoad() {
        super.viewDidLoad()
        APPluginNativeSetProtectedRoot(view, true)
        title = "插件配置"
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "arrow.clockwise"), primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            editor.reload(record)
        })
        navigationItem.rightBarButtonItem?.accessibilityLabel = "重新读取配置"
        editor.onChange = { [weak self] in
            guard let self else { return }
            navigationItem.rightBarButtonItem?.isEnabled = !editor.busy
            tableView.reloadData()
        }
        editor.onError = { [weak self] message in self?.presentNotice(title: "Plugin Error", message: message) }
        editor.reload(record)
    }
    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { editor.rowCount }
    override func tableView(_: UITableView, titleForHeaderInSection _: Int) -> String? { String(localized: "Configuration") }
    override func tableView(_: UITableView, titleForFooterInSection _: Int) -> String? { nil }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        editor.cell(at: indexPath.row)
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        editor.select(at: indexPath.row, from: self, anchor: tableView.cellForRow(at: indexPath))
    }
}
