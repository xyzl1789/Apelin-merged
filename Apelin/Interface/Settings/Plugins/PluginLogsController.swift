import UIKit

/// 日志只作为纯文本显示，不送入脚本或 Agent 输入。
@MainActor
final class PluginLogsController: UIViewController {
    private let pluginID: String?
    private let pluginTitle: String
    private let textView = UITextView()
    private var operation: Task<Void, Never>?

    init(pluginID: String?, pluginTitle: String = String(localized: "All Plugins")) {
        self.pluginID = pluginID
        self.pluginTitle = pluginTitle
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }
    deinit { operation?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = pluginTitle
        view.backgroundColor = .systemBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "arrow.clockwise"), primaryAction: UIAction { [weak self] _ in self?.refresh() })
        navigationItem.rightBarButtonItem?.accessibilityLabel = String(localized: "Refresh Logs")
        textView.frame = view.bounds
        textView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        textView.isEditable = false
        textView.dataDetectorTypes = []
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        view.addSubview(textView)
        refresh()
    }

    private func refresh() {
        operation?.cancel()
        operation = Task { [weak self] in
            guard let self else { return }
            let logs = await PluginRuntimeLogStore.shared.recent(pluginID: pluginID, limit: 200)
            guard !Task.isCancelled else { return }
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            textView.text = logs.isEmpty ? String(localized: "No logs recorded yet.") : logs.map { entry in
                let time = formatter.string(from: entry.timestamp)
                return "[\(time)] [\(entry.level.uppercased())] [\(entry.pluginID)] \(entry.message)"
            }.joined(separator: "\n")
        }
    }
}
