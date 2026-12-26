import UIKit

/// 时间只决定档位，重复布局、切换列表、进出后台都不重置等待。
struct TaskWaitingMood: Equatable {
    enum Kind { case response, queue, approval, root, question, network }
    static let boundaries: [TimeInterval] = [5, 15, 30, 60, 180]
    let kind: Kind
    let level: Int
    let since: Date

    var nextChange: Date? {
        guard level < Self.boundaries.count else { return nil }
        return since.addingTimeInterval(Self.boundaries[level])
    }

    @MainActor static func resolve(_ phase: ChatTaskProgress.Phase, since: Date, now: Date) -> Self? {
        guard ChatMotion.allows(.waitMood) else { return nil }
        let kind: Kind
        let key: ChatMotion.Effect
        switch phase {
        case .working, .waiting, .next: kind = .response; key = .waitResponse
        case .queued: kind = .queue; key = .waitQueue
        case .approval: kind = .approval; key = .waitApproval
        case .rootApproval: kind = .root; key = .waitRoot
        case .question: kind = .question; key = .waitQuestion
        case .offline, .reconnecting, .retrying: kind = .network; key = .waitNetwork
        default: return nil
        }
        guard ChatMotion.selected(key) else { return nil }
        let age = max(0, now.timeIntervalSince(since))
        return Self(kind: kind, level: boundaries.prefix { age >= $0 }.count, since: since)
    }

    @MainActor private func spin(_ layer: CALayer, _ seconds: Double, delay: Double = 0) {
        let motion = CABasicAnimation(keyPath: "transform.rotation.z")
        motion.fromValue = 0
        motion.toValue = 2 * Double.pi
        motion.duration = seconds
        motion.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        motion.repeatCount = .infinity
        motion.timingFunction = CAMediaTimingFunction(name: .linear)
        layer.add(motion, forKey: "clockSpin")
    }

    /// 时钟的两根指针独立匀速运行，避免整组指针一起跳转和停顿。
    @MainActor private func clockHands(on body: UIImageView, period: Double) {
        let center = CGPoint(x: body.bounds.midX, y: body.bounds.midY)
        let minute = CAShapeLayer()
        minute.frame = body.bounds
        let minutePath = UIBezierPath()
        minutePath.move(to: center)
        minutePath.addLine(to: CGPoint(x: center.x, y: 1.0))
        minute.path = minutePath.cgPath
        minute.strokeColor = body.tintColor.cgColor
        minute.fillColor = nil
        minute.lineWidth = 1.0
        minute.lineCap = .round
        body.layer.addSublayer(minute)

        let hour = CAShapeLayer()
        hour.frame = body.bounds
        let hourPath = UIBezierPath()
        hourPath.move(to: center)
        hourPath.addLine(to: CGPoint(x: center.x + 2.5, y: center.y - 1.8))
        hour.path = hourPath.cgPath
        hour.strokeColor = body.tintColor.cgColor
        hour.fillColor = nil
        hour.lineWidth = 1.35
        hour.lineCap = .round
        body.layer.addSublayer(hour)

        spin(minute, period)
        spin(hour, period * 12)
    }

    @MainActor private func cycle(_ layer: CALayer, _ path: String, _ values: [Double], _ seconds: Double, delay: Double = 0) {
        let motion = CAKeyframeAnimation(keyPath: path)
        motion.values = values.map { NSNumber(value: $0) }
        motion.duration = seconds
        motion.repeatCount = .infinity
        motion.calculationMode = .linear
        motion.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        layer.add(motion, forKey: path)
    }

    /// 图标画布与任务行一致为 15×20，所有附加图层随 taskMood 一起回收。
    @MainActor func play(on icon: UIImageView) {
        TaskGlyphMotion.stop(icon)
        icon.image = nil
        let stage = UIView(frame: icon.bounds)
        stage.layer.name = "taskMood"
        stage.isUserInteractionEnabled = false
        stage.clipsToBounds = true
        stage.accessibilityElementsHidden = true
        icon.addSubview(stage)
        // 所有等待等级共用同一个主体基线，烟雾和火焰只在固定画布内变化。
        let body = UIImageView(frame: CGRect(x: 1, y: 3.5, width: 13, height: 13))
        body.contentMode = .scaleAspectFit
        stage.addSubview(body)
        let ink: UIColor = level >= 4 ? .systemRed : level == 3 ? .systemOrange : icon.tintColor
        body.tintColor = ink
        let period = [2.3, 1.85, 1.4, 1.12, 0.98, 0.84][level] / Double(ChatMotion.strength)
        let power = [0.18, 0.38, 0.6, 0.78, 0.91, 1.0][level]
        let symbol: String
        switch kind {
        case .response:
            symbol = "circle"
            clockHands(on: body, period: period * 2.4)
        case .queue:
            symbol = "hourglass"
            cycle(body.layer, "transform.rotation.z", [0, 0, .pi, .pi, .pi, 2 * .pi, 2 * .pi], period * 1.35)
        case .approval:
            symbol = "hand.raised.fill"
            cycle(body.layer, "transform.rotation.z", [0, -0.6 * power, 0.6 * power, -0.4 * power, 0, 0], period)
        case .root:
            symbol = "lock.fill"
            cycle(body.layer, "transform.translation.x", [0, -1.6 * power, 1.6 * power, -power, power, 0, 0], period * 0.72)
        case .question:
            symbol = "questionmark.bubble.fill"
            cycle(body.layer, "transform.scale.x", [1, 1 + 0.19 * power, 1 + 0.19 * power, 0.86, 1], period)
        case .network:
            symbol = "wifi"
            cycle(body.layer, "opacity", [1, 0.36, 0.9, 0.52, 1, 1], period)
            cycle(body.layer, "transform.rotation.z", [0, -0.46 * power, 0, 0.46 * power, 0], period)
        }
        body.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        switch level {
        case 0: cycle(stage.layer, "transform.scale", [1, 0.92, 1], period)
        case 1: cycle(stage.layer, "transform.rotation.z", [0, -0.22, -0.22, 0.16, 0.16, 0], period)
        case 2: cycle(stage.layer, "transform.translation.y", [0, -1.7, 0, -0.9, 0, 0, 0], period)
        default:
            cycle(stage.layer, "transform.translation.y", [0, -2.1, 0.65, 0, 0, 0], period)
            cycle(stage.layer, "transform.rotation.z", [0, -0.16 * power, 0.19 * power, -0.13 * power, 0, 0], period * 0.66)
        }
        if level == 3 {
            let anger = CAShapeLayer()
            let mark = UIBezierPath()
            for n in 0 ..< 4 {
                let angle = CGFloat(n) * .pi / 2
                let arc = UIBezierPath(); arc.move(to: CGPoint(x: 0.45, y: 2.6))
                arc.addQuadCurve(to: CGPoint(x: 2.6, y: 0.45), controlPoint: CGPoint(x: 0.55, y: 0.55))
                arc.apply(CGAffineTransform(rotationAngle: angle)); mark.append(arc)
            }
            anger.path = mark.cgPath; anger.position = CGPoint(x: 11, y: 3)
            anger.fillColor = nil; anger.strokeColor = UIColor.systemRed.cgColor; anger.lineWidth = 1.05
            stage.layer.addSublayer(anger)
            cycle(anger, "transform.scale", [0.6, 1.1, 1, 0.6], period)
        } else if level >= 4 {
            if level == 5 {
                let fire = UIImageView(image: UIImage(systemName: "flame.fill"))
                fire.frame = CGRect(x: 4, y: 0, width: 7, height: 8)
                fire.tintColor = .systemOrange; stage.addSubview(fire)
                cycle(fire.layer, "transform.scale.y", [0.8, 1.17, 0.84, 1.08, 0.8], period * 0.72)
            }
            Self.plume(in: stage.layer, at: CGPoint(x: 7.5, y: 6), sparks: level == 5)
        }
    }

    @MainActor static func plume(in layer: CALayer, at point: CGPoint, sparks: Bool) {
        for index in 0 ..< 3 {
            let puff = CALayer()
            let size: CGFloat = sparks ? 1.6 : 2.7
            puff.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            puff.cornerRadius = size / 2; puff.position = point; puff.opacity = 0
            puff.backgroundColor = (sparks ? UIColor.systemOrange : .secondaryLabel).cgColor
            layer.addSublayer(puff)
            let drift = CAKeyframeAnimation(keyPath: "position")
            let dx = CGFloat(index - 1) * (sparks ? 6 : 4)
            drift.values = [NSValue(cgPoint: point), NSValue(cgPoint: CGPoint(x: point.x + dx * 0.6 + 0.8, y: point.y - 3)),
                            NSValue(cgPoint: CGPoint(x: point.x + dx, y: point.y - 6))]
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 0.9, 0.7, 0]
            let sizeChange = CABasicAnimation(keyPath: "transform.scale")
            sizeChange.fromValue = 0.75; sizeChange.toValue = sparks ? 0.4 : 1.6
            let group = CAAnimationGroup()
            group.duration = (sparks ? 0.72 : 1.6) / Double(ChatMotion.strength)
            group.repeatCount = .infinity
            group.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + Double(index) * group.duration / 3
            let parts: [CAAnimation] = [drift, fade, sizeChange]
            for part in parts { part.duration = group.duration }
            group.animations = parts
            puff.add(group, forKey: "rise")
        }
    }
}
