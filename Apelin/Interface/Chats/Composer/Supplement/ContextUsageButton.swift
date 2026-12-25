import UIKit

/// 上下文用量和工作指示共用固定位置，压缩期间仍可点开详情。
final class ContextUsageButton: UIControl {
    static let size: CGFloat = 24

    private let ring = ContextGlowRing()
    private let label = UILabel()
    private let chevron = UIImageView(image: UIImage(systemName: "chevron.down"))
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
        chevron.contentMode = .scaleAspectFit
        chevron.isUserInteractionEnabled = false
        addSubview(chevron)
        // 24 pt 外圈内径为 18 pt，圆心的转圈与环线之间留 2 pt。
        let scale = 14 / working.bounds.width
        working.transform = CGAffineTransform(scaleX: scale, y: scale)
        addSubview(working)
        addTarget(self, action: #selector(tapped), for: .primaryActionTriggered)
        addTarget(self, action: #selector(tapped), for: .touchUpInside)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = String(localized: "Context")
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(refreshGlow), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(refreshGlow), name: ChatMotion.changed, object: nil)
        center.addObserver(self, selector: #selector(refreshGlow), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(pauseGlow), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(checkGlowVisibility), name: ForegroundBackground.changed, object: nil)
        updateIndicator()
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
        chevron.frame = bounds.insetBy(dx: bounds.width / 4, dy: bounds.height / 4)
        working.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    func setExpanded(_ expanded: Bool) {
        guard isExpanded != expanded else { return }
        isExpanded = expanded
        updateIndicator()
    }

    private func updateIndicator() {
        // 详情展开时优先显示收起箭头，用量刷新也不能覆盖它。
        chevron.isHidden = !isExpanded
        let needsSpinner = compacting && usage == nil && canMove
        label.isHidden = isExpanded || needsSpinner
        working.show(needsSpinner && !isExpanded ? .working : nil)
        var values = [isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed")]
        if compacting {
            values.append(String(localized: "Compressing context"))
        } else if failed {
            values.append(isExpanded ? "压缩失败" : "压缩失败，打开详情可重试")
        }
        if let usage { values.append(usage.spoken) }
        accessibilityValue = values.joined(separator: "，")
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

    private var canMove: Bool {
        window != nil && UIApplication.shared.applicationState == .active && ChatMotion.allows(.ring)
            && ForegroundBackground.isActuallyVisible
    }

    @objc dynamic private func checkGlowVisibility() {
        guard window != nil, !isHidden else { return }
        if !canMove { pauseGlow() }
        else if compacting { refreshGlow() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refreshGlow()
    }

    @objc dynamic private func pauseGlow() {
        working.show(nil)
        label.isHidden = isExpanded
        label.layer.removeAnimation(forKey: "percent")
        ring.show(usage?.fraction ?? 0, compacting: compacting, animated: false, settle: false)
    }

    @objc dynamic private func refreshGlow() {
        guard canMove else { pauseGlow(); return }
        updateIndicator()
        ring.show(usage?.fraction ?? 0, compacting: compacting, animated: true, settle: false)
    }

    func set(_ usage: ChatContextUsage?, compacting: Bool, failed: Bool) {
        let old = self.usage
        let flash = self.compacting && !compacting && failed && canMove
        let settled = self.compacting && !compacting && !failed
        self.usage = usage
        self.compacting = compacting
        self.failed = failed
        isHidden = usage == nil && !compacting && !failed
        ring.isHidden = usage == nil && !compacting
        let animate = canMove && !failed && old != nil && old?.window == usage?.window
        ring.show(usage?.fraction ?? 0, compacting: compacting, animated: animate || (canMove && compacting), settle: settled)
        tintColor = levelColor
        if flash { ring.flashFailure() }
        label.textColor = levelColor
        let next = usage?.percentText ?? (compacting ? "…" : "!")
        if animate, !isExpanded, let old, let usage, label.text != next {
            let roll = CATransition()
            roll.type = .push
            roll.subtype = usage.fraction < old.fraction ? .fromBottom : .fromTop
            roll.duration = settled ? 0.32 : 0.23
            roll.timingFunction = CAMediaTimingFunction(name: .easeOut)
            label.layer.add(roll, forKey: "percent")
        } else if !animate { label.layer.removeAnimation(forKey: "percent") }
        label.text = next
        updateIndicator()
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
