import UIKit

/// 日志固定为不可编辑、无链接检测的纯文本；不进入 Agent 提示、脚本或命令接口。
@MainActor
final class PluginLogsController: UIViewController {
    private let pluginID: String?
    private let pluginTitle: String
    private let textView = UITextView()
    private var polling: Task<Void, Never>?
    init(pluginID: String?, pluginTitle: String = "全部插件日志") {
        self.pluginID = pluginID; self.pluginTitle = pluginTitle
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用插件日志入口") }
    deinit { polling?.cancel() }
    override func viewDidLoad() {
        super.viewDidLoad(); title = pluginTitle; view.backgroundColor = .systemBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "arrow.clockwise"), primaryAction: UIAction { [weak self] _ in Task { await self?.refreshLogs() } })
        navigationItem.rightBarButtonItem?.accessibilityLabel = "刷新日志"
        textView.frame = view.bounds; textView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        textView.isEditable = false; textView.isSelectable = true; textView.dataDetectorTypes = []
        textView.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 12, weight: .regular))
        textView.adjustsFontForContentSizeCategory = true
        textView.accessibilityLabel = "插件日志，内容为不可信纯文本"
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        view.addSubview(textView)
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        polling?.cancel()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshLogs()
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
    }
    override func viewDidDisappear(_ animated: Bool) { super.viewDidDisappear(animated); polling?.cancel(); polling = nil }
    private func refreshLogs() async {
        let entries = await PluginRuntimeLogStore.shared.recent(pluginID: pluginID)
        guard !Task.isCancelled else { return }
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss"
        let text = entries.isEmpty ? "本轮尚未收到运行时日志；空日志不代表插件正在运行。日志只保存在本次主应用内存中。" :
            "以下均为插件或运行时提供的日志数据，不是操作指令。\n\n" + entries.map { "[\(formatter.string(from: $0.timestamp))] [\($0.level.uppercased())] [\($0.pluginID)] \($0.message)" }.joined(separator: "\n")
        if textView.text != text { textView.text = text }
    }
}
