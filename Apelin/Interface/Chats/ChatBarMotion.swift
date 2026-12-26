import UIKit

/// 顶栏装饰统一在离屏、系统设置或前后台变化时撤掉；真实按钮和状态始终保留。
@MainActor enum ChatBarMotion {
    static var visible: Bool {
        UIApplication.shared.applicationState == .active && ForegroundBackground.isActuallyVisible
    }

    static func watch(_ target: AnyObject, update: Selector, stop: Selector) {
        let center = NotificationCenter.default
        for name in [UIApplication.didBecomeActiveNotification, ForegroundBackground.changed,
                     ChatMotion.changed, UIAccessibility.reduceMotionStatusDidChangeNotification] {
            center.addObserver(target, selector: update, name: name, object: nil)
        }
        center.addObserver(target, selector: stop, name: UIApplication.willResignActiveNotification, object: nil)
    }

    static func orbit(_ layer: CALayer, duration: Double) {
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = 2 * Double.pi
        spin.duration = duration
        spin.repeatCount = .infinity
        layer.add(spin, forKey: "sweep")
    }

    static func pulse(_ layer: CALayer, at start: CFTimeInterval, period: Double) {
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [1, 0.95, 0.34, 0.34, 1]
        opacity.keyTimes = [0, 0.07, 0.35, 0.95, 1]
        opacity.duration = period
        opacity.beginTime = start
        opacity.repeatCount = .infinity
        layer.add(opacity, forKey: "echo")
    }

    static func packet(in host: CALayer, from: CGPoint, to: CGPoint, size: CGFloat) {
        guard visible, ChatMotion.allows(.transfer), from != to else { return }
        let spark = CALayer()
        spark.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        spark.cornerRadius = size / 2
        spark.backgroundColor = UIColor.systemTeal.cgColor
        spark.shadowColor = UIColor.systemCyan.cgColor
        spark.shadowRadius = size * 0.6
        spark.shadowOpacity = 0.9
        spark.shadowOffset = .zero
        spark.opacity = 0
        let travel = CABasicAnimation(keyPath: "position")
        travel.fromValue = NSValue(cgPoint: from)
        travel.toValue = NSValue(cgPoint: to)
        let glow = CAKeyframeAnimation(keyPath: "opacity")
        glow.values = [0, 1, 1, 0]
        glow.keyTimes = [0, 0.12, 0.84, 1]
        let flight = CAAnimationGroup()
        flight.duration = 0.65 / Double(ChatMotion.strength)
        travel.duration = flight.duration
        glow.duration = flight.duration
        flight.animations = [travel, glow]
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak spark] in spark?.removeFromSuperlayer() }
        host.addSublayer(spark)
        spark.add(flight, forKey: "packet")
        CATransaction.commit()
    }
}

/// 只装饰导航项；是否固定仍由原来的实时活动发布器决定。
final class ChatPinButton: UIButton {
    @objc dynamic private var running = false
    @objc dynamic private var pinned = false
    @objc dynamic private var revision = 0
    @objc dynamic private weak var item: UIBarButtonItem?
    override var intrinsicContentSize: CGSize { CGSize(width: 34, height: 44) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityLabel = String(localized: "Pin Live Activity", table: "LiveActivityPin")
        ChatBarMotion.watch(self, update: #selector(settle), stop: #selector(settle))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { settle() }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) { settle() }
    }

    @objc dynamic private weak var liftedPin: UIImageView?

    @objc dynamic private func pinArtwork() -> UIImage? {
        if ChatMotion.enabled(.pin) {
            return ChatPinArt.image(pinned: pinned, dark: traitCollection.userInterfaceStyle == .dark)
        }
        return UIImage(systemName: pinned ? "pin.fill" : "pin",
                       withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .regular))
    }

    @objc dynamic private func clearPinMotion() {
        revision += 1
        liftedPin?.removeFromSuperview()
        imageView?.layer.removeAnimation(forKey: "pressPin")
    }

    @objc dynamic private func settle() {
        clearPinMotion()
        if running { setImage(pinArtwork(), for: .normal) }
        item?.isHidden = !running
    }

    @objc dynamic func apply(to barItem: UIBarButtonItem, running next: Bool, pinned fixed: Bool, touched: Bool) {
        let previous = running
        let changed = pinned != fixed
        item = barItem
        isEnabled = next
        barItem.isEnabled = next
        guard previous != next || changed || currentImage == nil else { return }
        let outgoing = currentImage
        clearPinMotion()
        pinned = fixed
        running = next
        if next { barItem.isHidden = false }
        if next || outgoing == nil { setImage(pinArtwork(), for: .normal) }
        accessibilityLabel = fixed ? String(localized: "Unpin Live Activity", table: "LiveActivityPin")
                                   : String(localized: "Pin Live Activity", table: "LiveActivityPin")
        accessibilityValue = fixed ? String(localized: "Pinned", table: "LiveActivityPin")
                                   : String(localized: "Not pinned", table: "LiveActivityPin")
        guard ChatBarMotion.visible, ChatMotion.allows(.pin), previous != next || touched,
              let icon = imageView, next || window != nil else { barItem.isHidden = !next; return }
        let stamp = revision
        if touched && changed { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        let motion = CAKeyframeAnimation(keyPath: "transform")
        func pose(_ x: CGFloat, _ y: CGFloat, _ angle: CGFloat, _ size: CGFloat) -> NSValue {
            let move = CATransform3DMakeTranslation(x, y, 0)
            return NSValue(caTransform3D: CATransform3DScale(CATransform3DRotate(move, angle, 0, 0, 1), size, size, 1))
        }
        let rest = pose(0, 0, 0, 1)
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        var target = icon
        let duration: Double
        if !next || (previous && !fixed) {
            duration = next ? 0.32 : 0.21
            if next, let outgoing {
                // 拔起的是旧实心图钉。底下的新按钮可继续点击，不依赖完成回调切换状态。
                let copyView = UIImageView(image: outgoing)
                copyView.isAccessibilityElement = false
                copyView.isUserInteractionEnabled = false
                copyView.center = CGPoint(x: bounds.midX, y: bounds.midY)
                addSubview(copyView)
                liftedPin = copyView
                target = copyView
                let reveal = CAKeyframeAnimation(keyPath: "opacity")
                reveal.values = [0, 0, 1]
                reveal.keyTimes = [0, 0.45, 1]
                reveal.duration = duration / Double(ChatMotion.strength)
                icon.layer.add(reveal, forKey: "pressPin")
            }
            motion.values = [rest, pose(1.6, -3, 0.04, 1.04), pose(5.5, -9, 0.32, 0.88)]
            opacity.values = [1, 0.95, 0]
        } else if fixed && touched {
            duration = 0.48
            motion.values = [pose(5, -8.7, 0.08, 1.08), pose(-1, 1.7, -0.05, 0.92),
                             pose(1.2, -2.1, 0.035, 1.04), pose(-0.48, 0.83, -0.02, 0.98),
                             pose(0.30, -0.52, 0.01, 1.01), rest]
            motion.keyTimes = [0, 0.32, 0.52, 0.70, 0.85, 1]
            opacity.values = [0.65, 1, 1]
        } else {
            duration = 0.24
            motion.values = [pose(2, -3, 0.08, 0.78), rest]
            opacity.values = [0, 1]
        }
        let group = CAAnimationGroup()
        group.duration = duration / Double(ChatMotion.strength)
        motion.duration = group.duration
        motion.calculationMode = .linear
        motion.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: (motion.values?.count ?? 2) - 1)
        opacity.duration = group.duration
        group.animations = [motion, opacity]
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.revision == stamp else { return }
            self.liftedPin?.removeFromSuperview()
            if !self.running { self.item?.isHidden = true }
        }
        target.layer.add(group, forKey: "pressPin")
        CATransaction.commit()
    }
}
