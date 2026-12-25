import UIKit
import notify

/// 只装饰一次已本地入列的发送。既不等待网络，也不延迟发送按钮切换成停止。
@MainActor final class ChatFlight: NSObject {
    private let icon = UIImageView(image: UIImage(systemName: "paperplane.fill")?.imageFlippedForRightToLeftLayoutDirection())
    @objc dynamic private var ticket = 0
    @objc dynamic private var draft: UUID?

    private struct Pending {
        weak var host: UIView?
        let origin: CGPoint
        let deadline: DispatchTime
        let target: @MainActor @Sendable () -> CGRect?
    }

    private var pending: Pending?
    @objc dynamic private var checkScheduled = false

    @objc dynamic func cancelFlight() {
        ticket &+= 1
        draft = nil
        pending = nil
        checkScheduled = false
        icon.layer.removeAllAnimations()
        icon.removeFromSuperview()
    }

    @objc dynamic func withdraw(_ id: UUID) {
        if draft == id { cancelFlight() }
    }

    func send(_ id: UUID, from button: UIView, in host: UIView, target: @escaping @MainActor @Sendable () -> CGRect?) {
        cancelFlight()
        guard ChatMotion.allows(.plane), button.window != nil, !button.isHidden, button.alpha > 0,
              !button.bounds.isEmpty, ForegroundBackground.isActuallyVisible else { return }
        draft = id
        let stamp = ticket
        let origin = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: host)
        let deadline = DispatchTime.now() + .seconds(1)
        pending = Pending(host: host, origin: origin, deadline: deadline, target: target)
        // 截止回调只负责丢弃未上屏的草稿，不能打断已经起飞的动画。
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, ticket == stamp, pending != nil else { return }
            cancelFlight()
        }
    }

    /// 合并同一轮的入列、布局和滚动回调，退出列表布局后再取气泡的位置。
    @objc dynamic func targetDidLayout() {
        guard pending != nil, !checkScheduled else { return }
        checkScheduled = true
        let stamp = ticket
        DispatchQueue.main.async { [weak self] in
            guard let self, ticket == stamp else { return }
            checkScheduled = false
            launchIfReady(stamp)
        }
    }

    @objc dynamic private func launchIfReady(_ stamp: Int) {
        guard let request = pending else { return }
        guard DispatchTime.now() < request.deadline, let host = request.host, host.window != nil,
              ChatMotion.allows(.plane), UIApplication.shared.applicationState == .active,
              ForegroundBackground.isActuallyVisible else { cancelFlight(); return }
        let target = request.target
        guard let box = target()?.intersection(host.bounds), !box.isEmpty, box.minY < request.origin.y,
              ticket == stamp, DispatchTime.now() < request.deadline else { return }
        pending = nil
        let end = CGPoint(x: box.midX, y: min(box.midY, box.minY + 22))
        // 真正抵达后才通知桌宠并收尾；取消旧动画也会触发完成回调，先核对票号。
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, ticket == stamp else { return }
                if ChatMotion.allows(.pet), ForegroundBackground.isActuallyVisible,
                   UIApplication.shared.applicationState == .active, target() != nil, ticket == stamp {
                    let now = CACurrentMediaTime()
                    DispatchQueue.global(qos: .utility).async {
                        guard LPLoadEnabled(), LPLoadShowInApp(), CACurrentMediaTime() - now < 0.2 else { return }
                        notify_post("com.xyzl.apelin/pet-paper-plane")
                    }
                }
                if ticket == stamp { fadeAfterLanding(stamp) }
            }
        }
        launch(from: request.origin, to: end, on: host)
        CATransaction.commit()
    }

    @objc dynamic private func fadeAfterLanding(_ stamp: Int) {
        UIView.animate(withDuration: 0.16, delay: 0.10, options: [.curveEaseIn, .allowUserInteraction], animations: {
            self.icon.alpha = 0
            self.icon.transform = CGAffineTransform(scaleX: 0.68, y: 0.68)
        }) { [weak self] _ in
            guard let self, ticket == stamp else { return }
            cancelFlight()
        }
    }

    @objc dynamic private func launch(from start: CGPoint, to end: CGPoint, on host: UIView) {
        let rtl = host.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let sign: CGFloat = rtl ? 1 : -1
        let path = UIBezierPath()
        path.move(to: start)
        let bow = min(144, max(60, abs(end.y - start.y) * 0.62)) * ChatMotion.strength
        let margin = min(18, host.bounds.width / 2)
        let bend = min(host.bounds.maxX - margin, max(host.bounds.minX + margin, (start.x + end.x) / 2 + sign * bow))
        path.addQuadCurve(to: end, controlPoint: CGPoint(x: bend, y: start.y + (end.y - start.y) * 0.68))
        icon.isAccessibilityElement = false
        icon.isUserInteractionEnabled = false
        icon.tintColor = .systemBlue
        icon.contentMode = .scaleAspectFit
        icon.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
        // 模型层保持落地姿态，飞行结束后不跳帧，也不继承上一次淡出的缩放。
        icon.center = end
        icon.transform = .identity
        icon.alpha = 1
        host.addSubview(icon)
        let flight = CAKeyframeAnimation(keyPath: "position")
        flight.path = path.cgPath
        flight.calculationMode = .paced
        flight.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.08, 0.36, 1)
        let angle = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        let turns: [CGFloat] = [1.12, 1.32, 0.48, 0]
        angle.values = turns.map { NSNumber(value: Double(sign * $0)) }
        angle.keyTimes = [0, 0.22, 0.67, 1]
        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [0.82, 1.16, 1.08, 1]
        scale.keyTimes = [0, 0.18, 0.75, 1]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.35, 1, 1]
        fade.keyTimes = [0, 0.08, 1]
        let group = CAAnimationGroup()
        group.duration = 0.90
        let parts = [flight, angle, scale, fade]
        parts.forEach { $0.duration = group.duration }
        group.animations = parts
        icon.layer.add(group, forKey: "send")
    }
}
