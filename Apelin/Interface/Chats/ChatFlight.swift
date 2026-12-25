import UIKit
import notify

/// 只装饰一次已本地入列的发送。既不等待网络，也不延迟发送按钮切换成停止。
@MainActor final class ChatFlight: NSObject {
    private let icon = UIImageView(image: UIImage(systemName: "paperplane.fill"))
    @objc dynamic private var ticket = 0
    @objc dynamic private var draft: UUID?

    @objc dynamic func cancelFlight() {
        ticket &+= 1
        draft = nil
        icon.layer.removeAllAnimations()
        icon.removeFromSuperview()
    }

    @objc dynamic func withdraw(_ id: UUID) {
        if draft == id { cancelFlight() }
    }

    func send(_ id: UUID, from button: UIView, in host: UIView, target: @escaping () -> CGRect?) {
        cancelFlight()
        guard ChatMotion.allows(.plane), button.window != nil, !button.isHidden, button.alpha > 0,
              !button.bounds.isEmpty, ForegroundBackground.isActuallyVisible else { return }
        draft = id
        let stamp = ticket
        let origin = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: host)
        // 等待列表安装这一条气泡；只做有限次查找，不为历史或未上屏的消息补播。
        Task { @MainActor [weak self, weak host] in
            for pause in [35, 60, 90, 100] {
                try? await Task.sleep(nanoseconds: UInt64(pause) * 1_000_000)
                guard let self, ticket == stamp, let host, host.window != nil,
                      ChatMotion.allows(.plane), UIApplication.shared.applicationState == .active,
                      ForegroundBackground.isActuallyVisible else { return }
                guard let box = target()?.intersection(host.bounds), !box.isEmpty, box.minY < origin.y else { continue }
                let end = CGPoint(x: box.midX, y: min(box.midY, box.minY + 22))
                launch(from: origin, to: end, on: host)
                try? await Task.sleep(nanoseconds: 310_000_000)
                guard ticket == stamp else { return }
                if ChatMotion.allows(.pet), target() != nil, ForegroundBackground.isActuallyVisible,
                   UIApplication.shared.applicationState == .active {
                    let now = CACurrentMediaTime()
                    DispatchQueue.global(qos: .utility).async {
                        guard LPLoadEnabled(), LPLoadShowInApp(), CACurrentMediaTime() - now < 0.2 else { return }
                        notify_post("com.xyzl.apelin/pet-paper-plane")
                    }
                }
                try? await Task.sleep(nanoseconds: 135_000_000)
                if ticket == stamp { cancelFlight() }
                return
            }
            guard let self, ticket == stamp else { return }
            cancelFlight()
        }
    }

    @objc dynamic private func launch(from start: CGPoint, to end: CGPoint, on host: UIView) {
        let rtl = host.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let sign: CGFloat = rtl ? 1 : -1
        let path = UIBezierPath()
        path.move(to: start)
        let bow = min(96, max(30, abs(end.y - start.y) * 0.42)) * ChatMotion.strength
        path.addQuadCurve(to: end, controlPoint: CGPoint(x: (start.x + end.x) / 2 + sign * bow,
                                                        y: start.y + (end.y - start.y) * 0.72))
        icon.isAccessibilityElement = false
        icon.isUserInteractionEnabled = false
        icon.tintColor = .systemBlue
        icon.contentMode = .scaleAspectFit
        icon.bounds = CGRect(x: 0, y: 0, width: 21, height: 21)
        icon.center = end
        icon.layer.opacity = 0
        host.addSubview(icon)
        let flight = CAKeyframeAnimation(keyPath: "position")
        flight.path = path.cgPath
        flight.calculationMode = .paced
        let angle = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        angle.values = rtl ? [-0.42, -0.35, -1.1] : [-1.15, -1.3, -0.36]
        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [0.6, 1.08, 0.9, 0.24]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, 0.14, 0.8, 1]
        let group = CAAnimationGroup()
        group.duration = 0.43
        let parts = [flight, angle, scale, fade]
        parts.forEach { $0.duration = group.duration }
        group.animations = parts
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        icon.layer.add(group, forKey: "send")
    }
}
