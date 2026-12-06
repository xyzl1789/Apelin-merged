import UIKit

/// 审核页只显示固定源字符串，不运行语法、HTML、链接或日志中的任何内容。
@MainActor
final class PluginReviewedTextController: UIViewController {
    private let source: String
    private let sourceTitle: String
    init(title: String, source: String) { sourceTitle = title; self.source = source; super.init(nibName: nil, bundle: nil) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定本次冻结原文") }
    override func viewDidLoad() {
        super.viewDidLoad(); title = sourceTitle; view.backgroundColor = .systemBackground
        let text = UITextView(frame: view.bounds)
        text.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        text.isEditable = false; text.isSelectable = true; text.dataDetectorTypes = []
        text.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
        text.adjustsFontForContentSizeCategory = true; text.text = source
        text.accessibilityLabel = "本次审核绑定的冻结原文，不会执行"
        text.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        view.addSubview(text)
    }
}
