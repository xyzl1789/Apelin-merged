import UIKit

/// 固定的雷达图标。点位表示活动，角标只计仍需用户操作的其他会话。
final class ChatRadarView: UIView {
    private let rings = CAShapeLayer()
    private let beam = CAShapeLayer()
    private let dots = (0 ..< 4).map { _ in CALayer() }
    private let marker = UILabel()
    @objc dynamic private var activeCount = 0
    @objc dynamic private(set) var waiting = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        rings.fillColor = nil
        rings.lineWidth = 1.4
        layer.addSublayer(rings)
        beam.fillColor = nil
        beam.lineWidth = 1.8
        beam.lineCap = .round
        layer.addSublayer(beam)
        for dot in dots {
            dot.bounds = CGRect(x: 0, y: 0, width: 3.5, height: 3.5)
            dot.cornerRadius = 1.75
            layer.addSublayer(dot)
        }
        marker.isHidden = true
        marker.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        marker.textAlignment = .center
        marker.backgroundColor = .systemOrange
        marker.textColor = .black
        marker.layer.cornerRadius = 7
        marker.clipsToBounds = true
        addSubview(marker)
        for name in [UIApplication.willResignActiveNotification, ChatMotion.changed,
                     ForegroundBackground.changed, UIAccessibility.reduceMotionStatusDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(stopSweep(_:)), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    @objc dynamic private func stopSweep(_ notification: Notification? = nil) {
        beam.removeAnimation(forKey: "sweep")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopSweep() }
    }

    @objc dynamic func show(count: Int, waiting: Int, animated: Bool) {
        guard activeCount != count || self.waiting != waiting else { return }
        activeCount = count
        self.waiting = waiting
        marker.isHidden = waiting == 0
        marker.text = waiting > 99 ? "99+" : String(waiting)
        setNeedsLayout()
        stopSweep()
        guard animated, count > 0, window != nil, ChatMotion.allows(.radar),
              UIApplication.shared.applicationState == .active, ForegroundBackground.isActuallyVisible else { return }
        let sweep = CABasicAnimation(keyPath: "transform.rotation.z")
        sweep.fromValue = 0
        sweep.toValue = 2 * Double.pi
        sweep.duration = 0.78 / Double(ChatMotion.strength)
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        beam.add(sweep, forKey: "sweep")
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        setNeedsLayout()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = max(0, min(10.3, min(bounds.width, bounds.height) / 2 - 1))
        let width = min(bounds.width, max(14, ceil(marker.intrinsicContentSize.width) + 6))
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        marker.frame = CGRect(x: rtl ? 0 : bounds.width - width, y: max(0, center.y - 17), width: width, height: 14)
        let count = activeCount
        let accent: UIColor = waiting > 0 ? .systemOrange : (count > 0 ? tintColor : .secondaryLabel)
        let color = accent.resolvedColor(with: traitCollection)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rings.frame = bounds
        beam.bounds = bounds
        beam.position = center
        rings.strokeColor = color.withAlphaComponent(0.72).cgColor
        beam.strokeColor = color.cgColor
        let circles = UIBezierPath()
        for r in [radius, radius * 0.52] {
            circles.append(UIBezierPath(arcCenter: center, radius: r, startAngle: 0, endAngle: 2 * .pi, clockwise: true))
        }
        rings.path = circles.cgPath
        let ray = UIBezierPath()
        ray.move(to: center)
        ray.addLine(to: CGPoint(x: center.x + radius * 0.7, y: center.y - radius * 0.7))
        beam.path = ray.cgPath
        for (index, dot) in dots.enumerated() {
            dot.isHidden = index >= count
            let angle = CGFloat(index) * .pi / 2 + 0.45
            dot.position = CGPoint(x: center.x + radius * 0.76 * cos(angle), y: center.y + radius * 0.76 * sin(angle))
            dot.backgroundColor = color.cgColor
        }
        CATransaction.commit()
    }
}
