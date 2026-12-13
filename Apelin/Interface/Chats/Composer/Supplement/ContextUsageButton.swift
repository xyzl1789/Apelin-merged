import UIKit

/// 上下文用量和工作指示共用固定位置，压缩期间仍可点开详情。
final class ContextUsageButton: UIControl {
    static let size: CGFloat = 24

    private let ring = ProgressRing()
    private let label = UILabel()
    private let working = ChatRowStatusView()
    private(set) var usage: ChatContextUsage?
    private(set) var compacting = false
    private(set) var failed = false
    private var isExpanded = false
    var tapAction: () -> Void = {}

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        ring.isUserInteractionEnabled = false
        addSubview(ring)
        label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.6
        label.isUserInteractionEnabled = false
        addSubview(label)
        // 24 pt 外圈内径为 18 pt，圆心的转圈与环线之间留 2 pt。
        let scale = 14 / working.bounds.width
        working.transform = CGAffineTransform(scaleX: scale, y: scale)
        addSubview(working)
        addTarget(self, action: #selector(tapped), for: .primaryActionTriggered)
        addTarget(self, action: #selector(tapped), for: .touchUpInside)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = String(localized: "Context")
        updateHint()
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: Self.size, height: Self.size)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ring.frame = bounds
        label.frame = bounds.insetBy(dx: 3, dy: 3)
        working.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    func setExpanded(_ expanded: Bool) {
        isExpanded = expanded
        updateHint()
    }

    private func updateHint() {
        accessibilityHint = isExpanded
            ? String(localized: "Folds the context details.")
            : String(localized: "Opens the context details.")
    }

    private var levelColor: UIColor {
        if failed { return .systemRed }
        switch usage?.fraction ?? 0 {
        case 0.9...: return .systemRed
        case 0.75...: return .systemOrange
        default: return .secondaryLabel
        }
    }

    func set(_ usage: ChatContextUsage?, compacting: Bool, failed: Bool) {
        let hadFigure = self.usage != nil
        self.usage = usage
        self.compacting = compacting
        self.failed = failed
        isHidden = usage == nil && !compacting && !failed
        ring.isHidden = usage == nil && !compacting
        ring.set(usage.map { .progress($0.fraction) } ?? .waiting, animated: hadFigure && usage != nil)
        label.isHidden = compacting
        working.show(compacting ? .working : nil)
        tintColor = levelColor
        label.textColor = levelColor
        label.text = usage?.percentText ?? "!"
        if compacting {
            let status = String(localized: "Compressing context")
            accessibilityValue = usage.map { "\(status)，\($0.spoken)" } ?? status
        } else if failed {
            accessibilityValue = "压缩失败，打开详情可重试"
        } else {
            accessibilityValue = usage?.spoken
        }
    }

    private var isTrackingTap = false

    @objc private func tapped() {
        // 同一次触摸可能同时收到主操作和抬手事件。
        guard !isHidden, !isTrackingTap else { return }
        isTrackingTap = true
        DispatchQueue.main.async { [weak self] in self?.isTrackingTap = false }
        tapAction()
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.4 : 1 }
    }

    override func accessibilityActivate() -> Bool {
        guard !isHidden else { return false }
        tapAction()
        return true
    }
}
