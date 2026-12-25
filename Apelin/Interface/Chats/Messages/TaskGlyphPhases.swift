import UIKit

extension TaskGlyphCanvas {
    func dots() {
        for i in 0 ..< 3 {
            let dot = circle(3 + CGFloat(i) * 5, 8, 1.5)
            let shift = Double(i) * 0.14
            frames(dot, "opacity", [0.42, 1, 0.42, 0.42, 0.42], shift: shift, duration: period * 0.7)
            frames(dot, "transform.translation.y", [0, -1.35 * strength, 0, 0, 0], shift: shift, duration: period * 0.7)
        }
    }

    func mind() {
        // 左右脑轮廓保持静止，只有内侧的连接节点接力点亮。
        for side in [CGFloat(-1), 1] {
            let lobe = UIBezierPath()
            lobe.move(to: CGPoint(x: 8, y: 4))
            lobe.addCurve(to: CGPoint(x: 3.5, y: 4.5), controlPoint1: CGPoint(x: 8, y: 0.5), controlPoint2: CGPoint(x: 3.5, y: 0.9))
            lobe.addCurve(to: CGPoint(x: 2, y: 9), controlPoint1: CGPoint(x: 1, y: 4.5), controlPoint2: CGPoint(x: 0.5, y: 8))
            lobe.addCurve(to: CGPoint(x: 3.7, y: 13), controlPoint1: CGPoint(x: 0.5, y: 11), controlPoint2: CGPoint(x: 2, y: 13))
            lobe.addCurve(to: CGPoint(x: 8, y: 12), controlPoint1: CGPoint(x: 5, y: 15.5), controlPoint2: CGPoint(x: 8, y: 14.5))
            if side > 0 { lobe.apply(CGAffineTransform(translationX: 16, y: 0).scaledBy(x: -1, y: 1)) }
            shape(lobe)
            let x = 8 + side * 3.2
            line([(x, 5.5), (x, 7), (8, 8.5), (x, 10.5)], width: 0.9, alpha: 0.48)
            let shift = side < 0 ? 0.0 : 0.5
            brighten(circle(x, 5.5, 1.2), shift)
            brighten(circle(x, 10.5, 1.2), shift + 0.22)
        }
        line([(8, 4), (8, 12)], width: 1.1)
    }

    func hourglass() {
        // 沙子流完再翻身。上下沙堆中心对称，翻完半圈正好接下一周期的第一帧。
        let duration = period * 1.8
        line([(3.5, 2), (12.5, 2), (12.5, 4.5), (8, 8), (3.5, 4.5), (3.5, 2)])
        line([(3.5, 14), (12.5, 14), (12.5, 11.5), (8, 8), (3.5, 11.5), (3.5, 14)])
        let upper = shape(path([(4.6, 3.4), (11.4, 3.4), (8, 7)]), fill: true)
        let lower = shape(path([(11.4, 12.6), (4.6, 12.6), (8, 9)]), fill: true)
        pivot(upper, 8, 7)
        pivot(lower, 8, 12.6)
        frames(upper, "transform.scale", [1, 0.01, 0.01], [0, 0.74, 1], duration: duration)
        frames(lower, "transform.scale", [0.01, 1, 1], [0, 0.74, 1], duration: duration)
        let stream = line([(8, 7), (8, 11.8)], width: 0.85)
        frames(stream, "strokeEnd", [0, 1, 0.4, 0, 0], [0, 0.12, 0.68, 0.74, 1], duration: duration)
        frames(stream, "opacity", [0, 1, 1, 0, 0], [0, 0.07, 0.65, 0.74, 1], duration: duration)
        frames(root, "transform.rotation.z", [0, 0, .pi, .pi], [0, 0.78, 0.97, 1], duration: duration)
    }

    func toggle() {
        for i in 0 ..< 2 {
            let y = CGFloat(5 + i * 6)
            line([(2, y), (14, y)], alpha: 0.5)
            let knob = circle(i == 0 ? 4 : 12, y, 2)
            let dx: Double = i == 0 ? 8 : -8
            frames(knob, "transform.translation.x", [0, 0, dx, dx, 0], shift: Double(i) * 0.13)
        }
    }

    func cycle() {
        let arc = UIBezierPath(arcCenter: CGPoint(x: 8, y: 8), radius: 5.7, startAngle: 0.25, endAngle: 1.9 * .pi, clockwise: true)
        arc.addLine(to: CGPoint(x: 10, y: 5.3))
        arc.move(to: CGPoint(x: 13.4, y: 6.25))
        arc.addLine(to: CGPoint(x: 13.8, y: 2.7))
        frames(shape(arc, width: 1.5), "transform.rotation.z", [0, 2 * .pi], linear: true)
    }

    func clock() {
        circle(8, 8, 6.3, ring: true)
        line([(8, 8), (10.5, 9.5)])
        let hand = line([(8, 8), (8, 3.8)])
        frames(hand, "transform.rotation.z", [0, 2 * .pi], duration: period * 2.4, linear: true)
    }
}
