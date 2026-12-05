import UIKit

@MainActor
enum PluginUIStyle {
    static func color(_ token: String?) -> UIColor {
        switch token {
        case "green": return .systemGreen
        case "orange": return .systemOrange
        case "red": return .systemRed
        case "purple": return .systemPurple
        case "teal": return .systemTeal
        case "pink": return .systemPink
        case "gray": return .secondaryLabel
        default: return .systemBlue
        }
    }
    static func symbol(_ token: String?) -> UIImage? {
        switch token {
        case "cpu": return UIImage(systemName: "cpu")
        case "bolt": return UIImage(systemName: "bolt")
        case "gearshape": return UIImage(systemName: "gearshape")
        case "star": return UIImage(systemName: "star")
        case "bell": return UIImage(systemName: "bell")
        case "doc.text": return UIImage(systemName: "doc.text")
        case "chart.bar": return UIImage(systemName: "chart.bar")
        case "sparkles": return UIImage(systemName: "sparkles")
        default: return UIImage(systemName: "puzzlepiece.extension")
        }
    }
    static func presenter(for view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let next = responder?.next {
            if let controller = next as? UIViewController { return controller }
            responder = next
        }
        return nil
    }
}

/// 环形进度只画插件自己的值，不借用会话上下文或共享主题。
@MainActor
final class PluginUIProgressRing: UIView {
    private let track = CAShapeLayer()
    private let fill = CAShapeLayer()
    init(progress: Double, color: UIColor) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        for shape in [track, fill] {
            shape.fillColor = UIColor.clear.cgColor
            shape.lineWidth = 3
            layer.addSublayer(shape)
        }
        track.strokeColor = UIColor.secondarySystemFill.cgColor
        fill.strokeColor = color.cgColor
        fill.strokeEnd = CGFloat(progress)
        fill.lineCap = .round
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定插件进度") }
    override func layoutSubviews() {
        super.layoutSubviews()
        let path = UIBezierPath(ovalIn: bounds.insetBy(dx: 3, dy: 3)).cgPath
        for shape in [track, fill] { shape.frame = bounds; shape.path = path }
        fill.transform = CATransform3DMakeRotation(-.pi / 2, 0, 0, 1)
    }
}

/// 标签和装饰不单独读两遍；唯一按钮／开关拥有名称，变化数字放在 value。
@MainActor
final class PluginUIControlRow: UIView {
    init(instance: PluginUIInstance, item: PluginUIItem) {
        super.init(frame: .zero)
        let tint = PluginUIStyle.color(item.color)
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        clipsToBounds = true
        isAccessibilityElement = false

        let title = UILabel()
        title.text = "插件 · \(item.title)"
        title.font = .preferredFont(forTextStyle: .body)
        title.adjustsFontForContentSizeCategory = true
        title.numberOfLines = 0
        title.isAccessibilityElement = false
        let detail = UILabel()
        detail.text = [item.text, item.detail, item.subtitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        detail.font = .preferredFont(forTextStyle: .caption1)
        detail.adjustsFontForContentSizeCategory = true
        detail.numberOfLines = 0
        detail.textColor = .secondaryLabel
        detail.isHidden = (detail.text ?? "").isEmpty
        detail.isAccessibilityElement = false
        let labels = UIStackView(arrangedSubviews: [title, detail])
        labels.axis = .vertical; labels.spacing = 3
        labels.isUserInteractionEnabled = false

        let stack = UIStackView()
        stack.axis = .horizontal; stack.alignment = .center; stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        if item.kind == "ring" {
            let ring = PluginUIProgressRing(progress: item.progress ?? 0, color: tint)
            ring.widthAnchor.constraint(equalToConstant: 30).isActive = true
            ring.heightAnchor.constraint(equalToConstant: 30).isActive = true
            stack.addArrangedSubview(ring)
        } else {
            let icon = UIImageView(image: PluginUIStyle.symbol(item.symbol))
            icon.tintColor = tint; icon.contentMode = .scaleAspectFit
            icon.isAccessibilityElement = false; icon.isUserInteractionEnabled = false
            icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
            stack.addArrangedSubview(icon)
        }
        stack.addArrangedSubview(labels)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        let manager = PluginUISlotManager.shared
        let spokenValue = [detail.text, item.progress.map { "\(Int(($0 * 100).rounded()))%" }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        if let value = item.toggleValue {
            let toggle = UISwitch()
            toggle.isOn = value
            toggle.isEnabled = item.hasToggle && !manager.isBusy(instance.binding.instanceID)
            toggle.accessibilityLabel = "插件 · \(item.title)"
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                guard let self, let toggle else { return }
                let wanted = toggle.isOn
                // 不先把乐观值当作持久化成功；下一份原生快照才是实际状态。
                toggle.setOn(value, animated: !UIAccessibility.isReduceMotionEnabled)
                manager.perform(instance, item: item, value: wanted, from: PluginUIStyle.presenter(for: self))
            }, for: .valueChanged)
            stack.addArrangedSubview(toggle)
        } else {
            stack.isUserInteractionEnabled = false
            let button = UIButton(type: .system)
            button.accessibilityLabel = "插件 · \(item.title)"
            button.accessibilityValue = spokenValue
            button.isEnabled = !manager.isBusy(instance.binding.instanceID)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                let presenter = PluginUIStyle.presenter(for: self)
                if item.hasTap { manager.perform(instance, item: item, from: presenter) }
                else { manager.openPanel(binding: instance.binding, from: presenter) }
            }, for: .touchUpInside)
            addSubview(button)
            NSLayoutConstraint.activate([
                button.topAnchor.constraint(equalTo: topAnchor), button.bottomAnchor.constraint(equalTo: bottomAnchor),
                button.leadingAnchor.constraint(equalTo: leadingAnchor), button.trailingAnchor.constraint(equalTo: trailingAnchor)
            ])
        }
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定本次原生界面快照") }
}

/// 显式插槽自己的滚动区域；所有已有模型、发送、停止等控件仍由原布局持有。
@MainActor
final class PluginUIStripView: UIView {
    private let surface: String
    private let screen: String?
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private var hasItems = false
    @objc dynamic var onHeightChanged: (() -> Void)?
    @objc dynamic var preferredHeight: CGFloat {
        hasItems ? UIFontMetrics.default.scaledValue(for: surface == "banner" ? 64 : 56) : 0
    }
    init(surface: String, screen: String? = nil) {
        self.surface = surface; self.screen = screen
        super.init(frame: .zero)
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal; stack.alignment = .fill; stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll); scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor), stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor), stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor)
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(reloadSlots), name: .apelinPluginUIChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reloadSlots), name: UIContentSizeCategory.didChangeNotification, object: nil)
        reloadSlots()
    }
    deinit { NotificationCenter.default.removeObserver(self) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定插件插槽") }
    @objc(apelin_reloadPluginSlots) private dynamic func reloadSlots() {
        let oldHeight = preferredHeight
        let items = PluginUISlotManager.shared.items(surface, screen: screen)
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        for (instance, item) in items {
            let row = PluginUIControlRow(instance: instance, item: item)
            row.widthAnchor.constraint(equalToConstant: 220).isActive = true
            stack.addArrangedSubview(row)
        }
        hasItems = !items.isEmpty
        isHidden = !hasItems
        accessibilityElementsHidden = !hasItems
        invalidateIntrinsicContentSize()
        if preferredHeight != oldHeight { onHeightChanged?() }
    }
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: preferredHeight) }
}
