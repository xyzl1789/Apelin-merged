import UIKit

/// 共用模数、轴距和时钟。起步只跑一次，匀速段不在每一圈重新加速。
@MainActor enum TaskBuildGears {
    private static let large = 12
    private static let small = 8
    private static let pitch: CGFloat = 0.3875
    private static let ramp = 0.24
    static let coast = 0.22

    static func mount(_ canvas: TaskGlyphCanvas) {
        let axis = atan2(CGFloat(-0.6), CGFloat(0.8))
        let distance = pitch * CGFloat(large + small)
        let a = CGPoint(x: 5.6, y: 10.35)
        let b = CGPoint(x: a.x + distance * cos(axis), y: a.y + distance * sin(axis))
        let driver = wheel(canvas, teeth: large, at: a, phase: axis)
        let driven = wheel(canvas, teeth: small, at: b, phase: axis + .pi + .pi / CGFloat(small))
        canvas.root.name = "taskGears"
        let rate = 2 * Double.pi / 3
        spin(driver, rate: rate)
        spin(driven, rate: -rate * Double(large) / Double(small))
    }

    private static func wheel(_ canvas: TaskGlyphCanvas, teeth: Int, at center: CGPoint, phase: CGFloat) -> CAShapeLayer {
        let radius = pitch * CGFloat(teeth)
        let step = 2 * CGFloat.pi / CGFloat(teeth)
        let base = radius - 0.78
        let tip = radius + 0.60
        let profile: [(CGFloat, CGFloat)] = [(-0.30, base), (-0.13, tip), (0.13, tip), (0.30, base)]
        let outline = UIBezierPath()
        for tooth in 0 ..< teeth {
            for (fraction, r) in profile {
                let angle = phase + (CGFloat(tooth) + fraction) * step
                let point = CGPoint(x: tip + r * cos(angle), y: tip + r * sin(angle))
                if outline.isEmpty { outline.move(to: point) } else { outline.addLine(to: point) }
            }
        }
        outline.close()
        let bore = radius * 0.42
        outline.append(UIBezierPath(ovalIn: CGRect(x: tip - bore, y: tip - bore, width: 2 * bore, height: 2 * bore)))
        let wheel = canvas.shape(outline, fill: true)
        wheel.fillRule = .evenOdd
        wheel.bounds = CGRect(x: 0, y: 0, width: 2 * tip, height: 2 * tip)
        wheel.position = center
        return wheel
    }

    private static func spin(_ wheel: CALayer, rate: Double) {
        let first = rate * ramp / 2
        let rise = CABasicAnimation(keyPath: "transform.rotation.z")
        rise.beginTime = Double.ulpOfOne
        rise.fromValue = 0.0
        rise.toValue = first
        rise.duration = ramp
        // x = t，y = t²，结束速度正好等于匀速段。
        rise.timingFunction = CAMediaTimingFunction(controlPoints: 1.0 / 3, 0, 2.0 / 3, 1.0 / 3)
        wheel.add(rise, forKey: "start")
        let cruise = CABasicAnimation(keyPath: "transform.rotation.z")
        cruise.beginTime = ramp
        cruise.duration = 2 * .pi / abs(rate)
        cruise.fromValue = first
        cruise.toValue = first + rate * cruise.duration
        cruise.timingFunction = CAMediaTimingFunction(name: .linear)
        cruise.repeatCount = .infinity
        wheel.add(cruise, forKey: "cruise")
    }

    /// 只在同一轮的正常交接时刹车。按同一时刻算两轮的角度及速度，也覆盖起步未完的短构建。
    static func brake(_ icon: UIImageView) -> Bool {
        guard let root = icon.layer.sublayers?.first(where: { $0.name == "taskGears" }),
              let wheels = root.sublayers, wheels.count == 2 else { return false }
        let elapsed = max(0, root.convertTime(CACurrentMediaTime(), from: nil))
        let progress = min(1, elapsed / ramp)
        let travel = elapsed < ramp ? elapsed * progress / 2 : elapsed - ramp / 2
        let rate = 2 * Double.pi / 3
        for (wheel, speed) in zip(wheels, [rate, -rate * Double(large) / Double(small)]) {
            let angle = (speed * travel).truncatingRemainder(dividingBy: 2 * .pi)
            let end = angle + speed * progress * coast / 2
            wheel.removeAllAnimations()
            wheel.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(end)))
            let stop = CABasicAnimation(keyPath: "transform.rotation.z")
            stop.fromValue = angle
            stop.toValue = end
            stop.duration = coast
            stop.timingFunction = CAMediaTimingFunction(controlPoints: 1.0 / 3, 2.0 / 3, 2.0 / 3, 1)
            wheel.add(stop, forKey: "brake")
        }
        return true
    }
}
