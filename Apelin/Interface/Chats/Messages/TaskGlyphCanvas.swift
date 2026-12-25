import UIKit

/// 槽位内的 16×16 设计坐标。每次装入只取一次时间和颜色，各部件共用相位。
@MainActor struct TaskGlyphCanvas {
    typealias XY = (CGFloat, CGFloat)
    let root: CALayer
    let ink: CGColor
    let period: Double
    let offset: Double
    let strength: Double

    init(icon: UIImageView, slot: Int) {
        let layer = CALayer()
        layer.name = "taskCanvas"
        layer.bounds = CGRect(x: 0, y: 0, width: 16, height: 16)
        layer.position = CGPoint(x: icon.bounds.midX, y: icon.bounds.midY)
        let scale = min(icon.bounds.width, icon.bounds.height) / 16
        layer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        layer.beginTime = icon.layer.convertTime(CACurrentMediaTime(), from: nil)
        icon.layer.addSublayer(layer)
        root = layer
        ink = icon.tintColor.resolvedColor(with: icon.traitCollection).cgColor
        strength = Double(ChatMotion.strength)
        period = 1.95 / (0.6 + 0.4 * strength)
        offset = Double(slot) * 0.17
    }

    func path(_ points: [XY]) -> UIBezierPath {
        let path = UIBezierPath()
        for (index, p) in points.enumerated() {
            let point = CGPoint(x: p.0, y: p.1)
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }

    @discardableResult
    func shape(_ path: UIBezierPath, width: CGFloat = 1.25, fill: Bool = false, alpha: Float = 1) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.frame = root.bounds
        layer.path = path.cgPath
        layer.fillColor = fill ? ink : nil
        layer.strokeColor = fill ? nil : ink
        layer.lineWidth = width
        layer.lineCap = .round
        layer.lineJoin = .round
        layer.opacity = alpha
        root.addSublayer(layer)
        return layer
    }

    @discardableResult
    func line(_ points: [XY], width: CGFloat = 1.25, alpha: Float = 1) -> CAShapeLayer {
        shape(path(points), width: width, alpha: alpha)
    }

    @discardableResult
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, radius: CGFloat = 1.6,
             fill: Bool = false, alpha: Float = 1) -> CAShapeLayer {
        shape(UIBezierPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: radius),
              fill: fill, alpha: alpha)
    }

    @discardableResult
    func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, ring: Bool = false, alpha: Float = 1) -> CAShapeLayer {
        shape(UIBezierPath(ovalIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius)),
              fill: !ring, alpha: alpha)
    }

    /// 移到部件本身的支点；不改变路径的设计坐标。
    func pivot(_ layer: CALayer, _ x: CGFloat, _ y: CGFloat) {
        layer.anchorPoint = CGPoint(x: x / 16, y: y / 16)
        layer.position = CGPoint(x: x, y: y)
    }

    func frames(_ part: CALayer, _ key: String, _ values: [Double], _ times: [Double] = [],
                shift: Double = 0, duration: Double? = nil, linear: Bool = false) {
        let animation = CAKeyframeAnimation(keyPath: key)
        animation.values = values.map { NSNumber(value: $0) }
        if !times.isEmpty { animation.keyTimes = times.map { NSNumber(value: $0) } }
        let curve = CAMediaTimingFunction(name: linear ? .linear : .easeInEaseOut)
        animation.timingFunctions = Array(repeating: curve, count: values.count - 1)
        animation.duration = duration ?? period
        animation.repeatCount = .infinity
        animation.beginTime = Double.ulpOfOne
        animation.timeOffset = (offset + animation.duration * (1 - shift)).truncatingRemainder(dividingBy: animation.duration)
        part.add(animation, forKey: key)
    }

    func brighten(_ part: CALayer, _ shift: Double = 0) {
        frames(part, "opacity", [0.32, 1, 1, 0.32, 0.32], [0, 0.16, 0.32, 0.55, 1], shift: shift)
    }

    func draw(_ part: CAShapeLayer, _ shift: Double = 0) {
        frames(part, "strokeEnd", [0, 1, 1, 0, 0], [0, 0.42, 0.65, 0.86, 1], shift: shift)
        frames(part, "opacity", [1, 1, 0, 0, 1], [0, 0.55, 0.65, 0.86, 1], shift: shift)
    }

    /// 移动的只是数据点，返程在完全透明的区间完成。
    func travel(_ part: CALayer, dx: Double = 0, dy: Double = 0, shift: Double = 0) {
        let times = [0.0, 0.12, 0.7, 0.86, 1]
        if dx != 0 { frames(part, "transform.translation.x", [0, 0, dx, dx, 0], times, shift: shift) }
        if dy != 0 { frames(part, "transform.translation.y", [0, 0, dy, dy, 0], times, shift: shift) }
        frames(part, "opacity", [0, 1, 1, 0, 0], times, shift: shift)
    }
}
