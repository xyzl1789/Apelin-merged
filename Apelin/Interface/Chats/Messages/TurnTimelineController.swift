import UIKit

/// 单独的回合快照；拖动时不读宿主，也不触碰聊天列表的滚动锚点。
final class TurnTimelineController: UIViewController {
    private let track: TurnScrubber
    private let phase = UILabel()
    private let interval = UILabel()
    private let glyph = UIImageView()
    private let position = UILabel()
    private let previous = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)

    init(_ timeline: TurnTimeline) {
        track = TurnScrubber(timeline)
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Turn Timeline")
        preferredContentSize = CGSize(width: 420, height: 260)
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        phase.font = .preferredFont(forTextStyle: .headline)
        phase.numberOfLines = 2
        interval.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        interval.adjustsFontSizeToFitWidth = true
        interval.textColor = .secondaryLabel
        position.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        position.textAlignment = .center
        glyph.contentMode = .scaleAspectFit
        glyph.preferredSymbolConfiguration = .init(pointSize: 21, weight: .semibold)
        glyph.widthAnchor.constraint(equalToConstant: 32).isActive = true
        previous.setImage(UIImage(systemName: "chevron.backward"), for: .normal)
        previous.accessibilityLabel = String(localized: "Previous Step")
        previous.addAction(UIAction { [weak self] _ in self?.track.step(-1) }, for: .touchUpInside)
        nextButton.setImage(UIImage(systemName: "chevron.forward"), for: .normal)
        nextButton.accessibilityLabel = String(localized: "Next")
        nextButton.addAction(UIAction { [weak self] _ in self?.track.step(1) }, for: .touchUpInside)
        let heading = UIStackView(arrangedSubviews: [glyph, phase])
        heading.spacing = 10
        let buttons = UIStackView(arrangedSubviews: [previous, position, nextButton])
        buttons.distribution = .fillEqually
        let stack = UIStackView(arrangedSubviews: [heading, interval, track, buttons])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -22),
            stack.centerYAnchor.constraint(equalTo: guide.centerYAnchor),
            track.heightAnchor.constraint(equalToConstant: 56), buttons.heightAnchor.constraint(equalToConstant: 44),
        ])
        track.changed = { [weak self] in self?.refresh() }
        refresh()
    }

    @objc dynamic private func refresh() {
        let steps = track.timeline.steps
        guard steps.indices.contains(track.index) else { return }
        let item = steps[track.index]
        let info = item.phase.presentation
        glyph.image = UIImage(systemName: info.symbol)
        glyph.tintColor = info.color
        phase.text = info.title
        let time: (Double) -> String = { Duration.seconds($0).formatted(.units(allowed: [.minutes, .seconds], width: .narrow, fractionalPart: .show(length: 1))) }
        interval.text = "\(time(item.start)) – \(time(item.end))  ·  \(time(item.end - item.start))"
        position.text = "\(track.index + 1) / \(steps.count)"
        track.accessibilityValue = [position.text, phase.text, interval.text].compactMap { $0 }.joined(separator: ", ")
        previous.isEnabled = track.index > 0
        nextButton.isEnabled = track.index + 1 < steps.count
    }
}

private final class TurnScrubber: UIControl {
    let timeline: TurnTimeline
    private let edges: [Double]
    private let colors: [UIColor]
    private let haptic = UISelectionFeedbackGenerator()
    @objc dynamic private(set) var index = 0
    @objc dynamic var changed: (() -> Void)?

    init(_ timeline: TurnTimeline) {
        self.timeline = timeline
        edges = timeline.edges
        colors = timeline.steps.map { $0.phase.presentation.color }
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "Steps")
        accessibilityTraits = .adjustable
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        for (i, color) in colors.enumerated() {
            let w = CGFloat(edges[i + 1] - edges[i]) * bounds.width
            let x = CGFloat(edges[i]) * bounds.width
            let gap = min(2, w * 0.17)
            let h: CGFloat = index == i ? 30 : 17
            let box = CGRect(x: (rtl ? bounds.width - x - w : x) + gap / 2, y: bounds.midY - h / 2, width: w - gap, height: h)
            color.withAlphaComponent(index == i ? 1 : 0.45).setFill()
            UIBezierPath(roundedRect: box, cornerRadius: min(4, box.width / 2)).fill()
            if index == i {
                color.setFill()
                UIBezierPath(ovalIn: CGRect(x: box.midX - 2, y: box.maxY + 3, width: 4, height: 4)).fill()
            }
        }
    }

    @objc dynamic func step(_ delta: Int) {
        let target = index + delta
        guard timeline.steps.indices.contains(target), target != index else { return }
        index = target
        haptic.selectionChanged()
        setNeedsDisplay()
        changed?()
    }

    @objc dynamic private func scrub(_ touch: UITouch) {
        guard bounds.width > 0 else { return }
        let fraction = min(1, max(0, Double(touch.location(in: self).x / bounds.width)))
        let x = effectiveUserInterfaceLayoutDirection == .rightToLeft ? 1 - fraction : fraction
        let selected = edges.dropFirst().firstIndex { $0 > x } ?? timeline.steps.count
        step(selected - 1 - index)
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        haptic.prepare()
        scrub(touch)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        scrub(touch)
        return true
    }

    override func accessibilityIncrement() { step(1) }
    override func accessibilityDecrement() { step(-1) }
}
