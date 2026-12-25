import UIKit

/// 仅供聊天的 24pt 圆环使用。所有发光笔画限制在外侧 3pt，不向数字投阴影。
final class ContextGlowRing: UIView {
    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()
    private let spark = CALayer()
    private let streaks = (0 ..< 6).map { _ in CAShapeLayer() }
    private var fraction: CGFloat = 0
    private var spinning = false

    // 圆弧从正上方顺时针绘制；逆转时亮头位于起点，尾巴留在顺时针一侧。
    @objc dynamic private func orientTail(reverse: Bool) {
        for (i, line) in streaks.enumerated() {
            let offset = CGFloat(i) * 0.024
            line.strokeStart = reverse ? offset : 1 - offset - 0.022
            line.strokeEnd = line.strokeStart + 0.022
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        for line in [track, arc] {
            layer.addSublayer(line)
            line.fillColor = nil
            line.lineWidth = 3
            line.lineCap = .round
        }
        arc.strokeEnd = 0
        layer.addSublayer(spark)
        spark.opacity = 0
        // 路径重合处让亮头盖住较暗的尾迹。
        for (i, line) in streaks.enumerated().reversed() {
            spark.addSublayer(line)
            line.fillColor = nil
            line.lineWidth = 3 - CGFloat(i) * 0.35
            line.lineCap = .round
            line.opacity = 1 - Float(i) * 0.17
        }
        recolor()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let radius = max(0, min(bounds.width, bounds.height) / 2 - 1.5)
        let path = UIBezierPath(arcCenter: CGPoint(x: bounds.midX, y: bounds.midY), radius: radius,
                                startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: true).cgPath
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spark.frame = bounds
        for line in [track, arc] + streaks {
            line.frame = bounds
            line.path = path
        }
        CATransaction.commit()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        recolor()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        recolor()
    }

    @objc dynamic private func recolor() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        track.strokeColor = UIColor.secondaryLabel.withAlphaComponent(0.2).resolvedColor(with: traitCollection).cgColor
        arc.strokeColor = tintColor.resolvedColor(with: traitCollection).cgColor
        for (index, line) in streaks.enumerated() {
            let head: UIColor = traitCollection.userInterfaceStyle == .dark ? .white : .systemIndigo
            let color: UIColor = index == 0 ? head : .systemTeal
            line.strokeColor = color.resolvedColor(with: traitCollection).cgColor
        }
    }

    @objc dynamic func flashFailure() {
        let pulse = CAKeyframeAnimation(keyPath: "opacity")
        pulse.values = [1, 0.32, 1]
        pulse.duration = 0.32
        layer.add(pulse, forKey: "failure")
    }

    @objc dynamic func show(_ amount: Double, compacting: Bool, animated: Bool, settle: Bool) {
        let target = CGFloat(min(1, max(0, amount)))
        let from = arc.presentation()?.strokeEnd ?? fraction
        let changed = fraction != target
        let starting = compacting && !spinning
        fraction = target
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.strokeEnd = target
        spark.opacity = compacting && animated ? 1 : 0
        if starting || !compacting && (changed || settle) {
            orientTail(reverse: compacting || target < from)
        }
        CATransaction.commit()
        if !animated || compacting { layer.removeAnimation(forKey: "failure") }
        if !animated || changed { arc.removeAnimation(forKey: "amount") }
        let duration = settle ? 0.46 : 0.28
        if changed && animated {
            let move = CABasicAnimation(keyPath: "strokeEnd")
            move.fromValue = from
            move.toValue = target
            move.timingFunction = CAMediaTimingFunction(name: .easeOut)
            move.duration = duration
            arc.add(move, forKey: "amount")
        }
        if spinning && compacting && animated && spark.animation(forKey: "sweep") != nil { return }
        // 同一比例的流式刷新不能打断正在进行的单次扫光。
        if animated && !spinning && !compacting && !changed && !settle { return }
        spinning = compacting && animated
        spark.removeAllAnimations()
        guard animated, compacting || changed || settle else { return }
        let sweep = CABasicAnimation(keyPath: "transform.rotation.z")
        let circle = 2 * CGFloat.pi
        // 只转流光，百分比始终来自真实用量。回落时亮头与进度端点同步。
        sweep.fromValue = compacting ? 0 : from * circle
        sweep.toValue = compacting ? -circle : target * circle
        sweep.duration = compacting ? 0.94 : duration
        if compacting {
            let charge = CABasicAnimation(keyPath: "opacity")
            charge.fromValue = 0.12
            charge.toValue = 1
            charge.duration = 0.16
            spark.add(charge, forKey: "charge")
            sweep.repeatCount = .infinity
            sweep.timingFunction = CAMediaTimingFunction(name: .linear)
        } else {
            let glint = CAKeyframeAnimation(keyPath: "opacity")
            glint.values = [0, 1, 0.95, 0]
            glint.duration = sweep.duration
            spark.add(glint, forKey: "glint")
            sweep.timingFunction = CAMediaTimingFunction(name: .easeOut)
        }
        spark.add(sweep, forKey: "sweep")
    }
}
