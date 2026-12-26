import UIKit

/// 变换的是一次性镜片，不移动真实文本框，不改变键盘、焦点和滚动位置。
@MainActor final class ChatSearchLens: NSObject {
    private let lens = UIImageView(image: UIImage(systemName: "magnifyingglass"))
    private let glint = CAGradientLayer()
    override init() {
        super.init()
        lens.contentMode = .scaleAspectFit
        lens.isAccessibilityElement = false
        lens.isUserInteractionEnabled = false
        ChatBarMotion.watch(self, update: #selector(cancelLens), stop: #selector(cancelLens))
    }
    @objc dynamic func cancelLens() {
        lens.layer.removeAllAnimations()
        lens.removeFromSuperview()
        glint.removeAllAnimations()
        glint.removeFromSuperlayer()
    }
    @objc dynamic func reveal(from button: UIView?, near radar: UIView, field: UITextField, host: UIView) {
        cancelLens()
        guard ChatMotion.allows(.lens), ChatBarMotion.visible, host.window != nil, field.window === host.window else { return }
        let rtl = host.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let sign: CGFloat = rtl ? -1 : 1
        let source = button ?? radar
        let start = source.convert(CGPoint(x: source.bounds.midX, y: source.bounds.midY), to: host)
        let end = field.convert(CGPoint(x: rtl ? field.bounds.maxX - 12 : 12, y: field.bounds.midY), to: host)
        lens.bounds = CGRect(x: 0, y: 0, width: 20, height: 20)
        lens.center = CGPoint(x: start.x + (button == nil ? sign * 40 : 0), y: start.y)
        lens.alpha = 1
        lens.transform = .identity
        host.addSubview(lens)
        let strong = ChatMotion.strength
        let duration = 0.39 / Double(strong)
        UIView.animateKeyframes(withDuration: duration, delay: 0, options: [.calculationModeCubic]) {
            UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 0.27) {
                let size: CGFloat = 1 + 0.45 * strong
                self.lens.transform = CGAffineTransform(rotationAngle: -0.38 * sign * strong).scaledBy(x: size, y: size)
            }
            UIView.addKeyframe(withRelativeStartTime: 0.2, relativeDuration: 0.75) {
                self.lens.center = end
                self.lens.transform = .identity
            }
            UIView.addKeyframe(withRelativeStartTime: 0.7, relativeDuration: 0.3) { self.lens.alpha = 0 }
        } completion: { [weak self] finished in if finished { self?.lens.removeFromSuperview() } }
    }
    @objc dynamic func highlight(_ rect: CGRect, in list: UIScrollView) {
        guard ChatMotion.allows(.lens), ChatBarMotion.visible, list.window != nil,
              !rect.isEmpty, list.bounds.intersects(rect) else { return }
        glint.removeFromSuperlayer()
        glint.frame = rect.insetBy(dx: -1, dy: -1)
        glint.cornerRadius = 3
        glint.startPoint = CGPoint(x: list.effectiveUserInterfaceLayoutDirection == .rightToLeft ? 1 : 0, y: 0.5)
        glint.endPoint = CGPoint(x: 1 - glint.startPoint.x, y: 0.5)
        let clear = UIColor.white.withAlphaComponent(0).cgColor
        glint.colors = [clear, UIColor.white.withAlphaComponent(0.6).cgColor, clear]
        glint.opacity = 0
        let travel = CABasicAnimation(keyPath: "locations")
        travel.fromValue = [-0.5, -0.25, 0.0]
        travel.toValue = [1.0, 1.25, 1.5]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        let sweep = CAAnimationGroup()
        sweep.duration = 0.55 / Double(ChatMotion.strength)
        travel.duration = sweep.duration; fade.duration = sweep.duration
        sweep.animations = [travel, fade]
        list.layer.addSublayer(glint)
        glint.add(sweep, forKey: "match")
    }
}
