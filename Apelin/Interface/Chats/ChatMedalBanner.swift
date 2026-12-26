import UIKit

/// 一次性的小勋章，不阻塞手势，不弹窗。退出或关动效时丢弃尚未播放的奖励。
final class ChatMedalBanner: UIView {
    private let icon = UILabel()
    private let caption = UILabel()
    private var pending: [ChatMilestone] = []
    @objc dynamic private var ticket = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 18
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = UIColor.systemOrange.withAlphaComponent(0.6).cgColor
        icon.font = .systemFont(ofSize: 21)
        caption.font = .preferredFont(forTextStyle: .subheadline)
        caption.adjustsFontSizeToFitWidth = true
        caption.minimumScaleFactor = 0.7
        addSubview(icon); addSubview(caption)
        ChatBarMotion.watch(self, update: #selector(cancelBadge), stop: #selector(cancelBadge))
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc dynamic func cancelBadge() {
        ticket += 1
        pending.removeAll()
        layer.removeAllAnimations()
        icon.layer.removeAllAnimations()
        removeFromSuperview()
    }
    func presentBadge(_ badge: ChatMilestone, in host: UIView) {
        guard ChatBarMotion.visible, ChatMotion.allows(.achievements), host.window != nil else { return }
        if superview != nil { pending.append(badge); return }
        ticket += 1
        let stamp = ticket
        icon.text = badge.icon
        caption.text = badge.title
        let safe = host.safeAreaLayoutGuide.layoutFrame
        let width = min(max(0, safe.width - 24), ceil(caption.intrinsicContentSize.width) + 62)
        frame = CGRect(x: safe.midX - width / 2, y: safe.minY + 8, width: width, height: 40)
        let rtl = host.effectiveUserInterfaceLayoutDirection == .rightToLeft
        icon.frame = CGRect(x: rtl ? width - 37 : 12, y: 4, width: 26, height: 32)
        caption.frame = CGRect(x: rtl ? 13 : 44, y: 0, width: max(1, width - 57), height: 40)
        host.addSubview(self)
        let roll = CAKeyframeAnimation(keyPath: badge == .diamond || badge == .hourglass ? "transform.rotation.y" : "transform.rotation.z")
        roll.values = badge == .diamond || badge == .hourglass ? [0.0, Double.pi, 2 * Double.pi] : [-0.25, 0.25, -0.1, 0]
        let lift = CAKeyframeAnimation(keyPath: "transform.translation.y")
        lift.values = badge == .rocket ? [5, 0, -2, -18] : [3, -2, 1, 0]
        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [0.6, 1.15, 0.94, 1]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, 0.12, 0.82, 1]
        let duration = 2.25 / Double(ChatMotion.strength)
        roll.duration = duration * 0.6; lift.duration = duration; scale.duration = duration * 0.3; fade.duration = duration
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak host] in
            guard let self, self.ticket == stamp else { return }
            self.removeFromSuperview()
            if let host, !self.pending.isEmpty {
                let next = self.pending.removeFirst()
                self.presentBadge(next, in: host)
            }
        }
        icon.layer.add(roll, forKey: "turn")
        icon.layer.add(lift, forKey: "lift")
        icon.layer.add(scale, forKey: "pop")
        layer.add(fade, forKey: "fade")
        CATransaction.commit()
    }
}
