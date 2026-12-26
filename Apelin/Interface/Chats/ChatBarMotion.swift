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

    @objc dynamic private func settle() {
        revision += 1
        imageView?.layer.removeAnimation(forKey: "pressPin")
        item?.isHidden = !running
    }

    @objc dynamic func apply(to barItem: UIBarButtonItem, running next: Bool, pinned fixed: Bool, touched: Bool) {
        let previous = running
        let changed = pinned != fixed
        item = barItem
        isEnabled = next
        barItem.isEnabled = next
        guard previous != next || changed || currentImage == nil else { return }
        pinned = fixed
        running = next
        if next { barItem.isHidden = false }
        let symbol = fixed ? "pin.fill" : "pin"
        let image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .regular))
        if next || currentImage == nil { setImage(image, for: .normal) }
        accessibilityLabel = fixed ? String(localized: "Unpin Live Activity", table: "LiveActivityPin")
                                   : String(localized: "Pin Live Activity", table: "LiveActivityPin")
        accessibilityValue = fixed ? String(localized: "Pinned", table: "LiveActivityPin")
                                   : String(localized: "Not pinned", table: "LiveActivityPin")
        revision += 1
        let stamp = revision
        guard ChatBarMotion.visible, ChatMotion.allows(.pin), previous != next || touched,
              let icon = imageView, next || window != nil else { settle(); return }
        if touched && changed { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        let motion = CAKeyframeAnimation(keyPath: "transform")
        func pose(_ x: CGFloat, _ y: CGFloat, _ angle: CGFloat, _ size: CGFloat) -> NSValue {
            let move = CATransform3DMakeTranslation(x, y, 0)
            return NSValue(caTransform3D: CATransform3DScale(CATransform3DRotate(move, angle, 0, 0, 1), size, size, 1))
        }
        let rest = pose(0, 0, 0, 1)
        if !next { motion.values = [rest, pose(0, -2, 0.22, 1), pose(4, -6, 1.2, 0.01)] }
        else if !previous { motion.values = [pose(6, -8, 0.6, 0.1), pose(-1, 1, -0.1, 1.05), rest] }
        else if fixed { motion.values = [pose(1, -3, 0.42, 1), pose(0, -4, 0, 1.04), pose(0, 3, 0, 0.9), rest] }
        else { motion.values = [rest, pose(0, -5, 0, 1.06), pose(2, -3, 0.44, 1), rest] }
        motion.duration = (next ? 0.36 : 0.21) / Double(ChatMotion.strength)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.revision == stamp, !self.running else { return }
            self.item?.isHidden = true
        }
        icon.layer.add(motion, forKey: "pressPin")
        CATransaction.commit()
    }
}
