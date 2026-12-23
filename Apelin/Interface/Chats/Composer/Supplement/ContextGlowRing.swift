import UIKit

/// 仅供聊天的 24pt 圆环使用。所有发光笔画限制在外侧 3pt，不向数字投阴影。
final class ContextGlowRing: UIView {
    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()
    private let spark = CALayer()
    private let streaks = (0 ..< 4).map { _ in CAShapeLayer() }
    private var fraction: CGFloat = 0
    private var spinning = false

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
        for (i, line) in streaks.enumerated() {
            spark.addSublayer(line)
            line.fillColor = nil
            line.lineWidth = 2.2
            line.lineCap = .round
            line.strokeStart = 1 - CGFloat(i + 1) * 0.022
            line.strokeEnd = line.strokeStart + 0.019
            line.opacity = 1 - Float(i) * 0.23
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
            let color: UIColor = index == 0 ? .white : .systemTeal
            line.strokeColor = color.resolvedColor(with: traitCollection).cgColor
        }
    }

    @objc dynamic func show(_ amount: Double, compacting: Bool, animated: Bool, settle: Bool) {
        let target = CGFloat(min(1, max(0, amount)))
        let from = arc.presentation()?.strokeEnd ?? fraction
        let changed = fraction != target
        fraction = target
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.strokeEnd = target
        spark.opacity = compacting ? 1 : 0
        CATransaction.commit()
        if !animated || changed { arc.removeAnimation(forKey: "amount") }
        if changed && animated {
            let move = CAKeyframeAnimation(keyPath: "strokeEnd")
            let overshoot = max(0, target - min(0.025, abs(target - from) * 0.12))
            move.values = settle && target < from ? [from, overshoot, target] : [from, target]
            move.keyTimes = move.values?.count == 3 ? [0, 0.78, 1] : [0, 1]
            move.timingFunction = CAMediaTimingFunction(name: .easeOut)
            move.duration = settle ? 0.35 : 0.25
            arc.add(move, forKey: "amount")
        }
        if spinning && compacting && animated { return }
        // 同一比例的流式刷新不能打断正在进行的单次扫光。
        if animated && !spinning && !compacting && !changed && !settle { return }
        spinning = compacting && animated
        spark.removeAllAnimations()
        guard animated, compacting || changed || settle else { return }
        let sweep = CABasicAnimation(keyPath: "transform.rotation.z")
        sweep.fromValue = compacting ? 0 : from * 2 * CGFloat.pi
        sweep.toValue = compacting ? 2 * CGFloat.pi : target * 2 * CGFloat.pi
        sweep.duration = compacting ? 0.74 : (settle ? 0.35 : 0.25)
        if compacting {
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
