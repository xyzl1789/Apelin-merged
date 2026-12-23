import UIKit

/// 只在这一枚 15pt 图标上运行合成器动画，不给每个工具或历史行建时钟。
@MainActor enum TaskGlyphMotion {
    static func glyph(for value: ChatTaskDisplay.Snapshot, at date: Date) -> TaskGlyph {
        let phase = value.phase
        let symbol = phase.presentation.symbol
        switch phase {
        case let .tool(name): return .tool(name)
        case .parallel:
            guard !value.parallelNames.isEmpty else { return TaskGlyph(symbol, .unfold) }
            return .tool(value.parallelNames[value.elapsedSeconds(at: date) % value.parallelNames.count])
        case .thinking, .waiting, .working: return TaskGlyph("ellipsis", .dots)
        case .approval: return TaskGlyph("hourglass", .flip)
        case .rootApproval: return TaskGlyph(symbol, .tap)
        case .question: return TaskGlyph(symbol, .bounce)
        case .preparingTool: return TaskGlyph(symbol, .swing)
        case .replying: return TaskGlyph(symbol, .type)
        case .compacting: return TaskGlyph(symbol, .fold)
        case .sending, .submitting: return TaskGlyph(symbol, .upload)
        case .reconnecting, .retrying: return TaskGlyph(symbol, .turn)
        case .switching: return TaskGlyph(symbol, .split)
        case .error: return TaskGlyph(symbol, .shake)
        default: return TaskGlyph(symbol, .breathe)
        }
    }

    static func stop(_ icon: UIImageView) {
        icon.layer.removeAnimation(forKey: "taskMotion")
        icon.layer.removeAnimation(forKey: "taskChange")
        icon.layer.sublayers?.filter { $0.name == "taskDot" }.forEach { $0.removeFromSuperlayer() }
    }

    static func play(_ glyph: TaskGlyph, on icon: UIImageView, animated: Bool, transition: Bool) {
        stop(icon)
        icon.image = UIImage(systemName: glyph.symbol) ?? UIImage(systemName: "wrench.and.screwdriver")
        guard animated else { return }
        let period = 1.18 + Double((glyph.variation >> 6) % 45) / 100
        let sign: Double = glyph.variation & 0x8000 == 0 ? 1 : -1
        if transition {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.17
            icon.layer.add(fade, forKey: "taskChange")
        }
        var parts: [CAAnimation] = []
        func track(_ key: String, _ values: [Double]) {
            let motion = CAKeyframeAnimation(keyPath: key)
            motion.values = values.map { NSNumber(value: $0) }
            motion.duration = period
            motion.calculationMode = .linear
            motion.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: values.count - 1)
            parts.append(motion)
        }
        func x(_ values: [Double]) { track("transform.translation.x", values.map { $0 * sign }) }
        func y(_ values: [Double]) { track("transform.translation.y", values) }
        func rotate(_ values: [Double]) { track("transform.rotation.z", values.map { $0 * sign }) }
        func scale(_ values: [Double]) { track("transform.scale", values) }
        func alpha(_ values: [Double]) { track("opacity", values) }
        switch glyph.motion {
        case .scan: x([0, -2.2, 2.2, 0, 0]); rotate([0, -0.12, 0.12, 0, 0])
        case .write: x([0, -2, -0.5, 0.5, 2, 0, 0]); y([0, 1, -1, 1, -1, 0, 0]); rotate([0, -0.25, 0, -0.2, 0, 0, 0])
        case .flip:
            if glyph.symbol == "hourglass" { rotate([0, 0, .pi, .pi, .pi * 2]) }
            else { track("transform.scale.x", [1, 0.12, 1, 1]); x([0, -1, 0, 0]) }
        case .pop: scale([1, 0.75, 1.13, 0.96, 1, 1])
        case .bounce: y([0, -2.5, 0, -1, 0, 0]); scale([1, 1.05, 0.87, 1, 1, 1])
        case .swing: rotate([0, -0.38, 0.29, -0.17, 0, 0])
        case .turn: rotate([0, 2 * .pi]); (parts.first as? CAKeyframeAnimation)?.timingFunctions = [CAMediaTimingFunction(name: .linear)]
        case .upload: y([0, -3, -3, 3, 0, 0]); alpha([1, 0.6, 0, 0, 1, 1])
        case .download: y([0, 3, 3, -3, 0, 0]); alpha([1, 0.6, 0, 0, 1, 1])
        case .tap: scale([1, 0.72, 1.07, 1, 1]); y([0, 1.6, 0, 0, 0])
        case .seek: x([0, -1, 1, 0, 0]); scale([1, 0.84, 1.14, 1, 1])
        case .breathe: scale([1, 0.86, 1]); alpha([1, 0.52, 1])
        case .fold: track("transform.scale.y", [1, 0.42, 0.42, 1, 1]); y([0, 2, 2, 0, 0])
        case .unfold: track("transform.scale.y", [1, 0.6, 1.1, 1, 1]); y([0, 1, -1, 0, 0])
        case .shake: x([0, -1.5, 1.5, -1.2, 1, 0, 0, 0]); rotate([0, -0.12, 0.12, 0, 0])
        case .orbit: x([0, 1.4, 0, -1.4, 0]); y([0, -1.2, -2.4, -1.2, 0])
        case .nod: rotate([0, 0.25, 0, 0]); y([0, 1, 0, 0])
        case .merge: track("transform.scale.x", [1, 1.12, 0.58, 1, 1]); y([0, 1, -1, 0, 0])
        case .split: track("transform.scale.x", [1, 0.62, 1.16, 1, 1]); y([0, -1, 1, 0, 0])
        case .type: y([0, -1, 0, -1.4, 0, 0, 0]); alpha([1, 0.65, 1, 0.65, 1, 1, 1])
        case .blink: alpha([1, 1, 0.1, 1, 1, 1]); scale([1, 1, 0.87, 1, 1, 1])
        case .roll: rotate([0, -0.95, 0.2, 0, 0]); x([0, -1.5, 1, 0, 0])
        case .trace: x([0, -2, 2, 0]); alpha([1, 0.4, 1, 1]); y([0, 1, -1, 0])
        case .dots:
            icon.image = nil
            for index in 0 ..< 3 {
                let dot = CALayer()
                dot.name = "taskDot"
                dot.frame = CGRect(x: 1 + CGFloat(index * 5), y: 8.5, width: 3, height: 3)
                dot.cornerRadius = 1.5
                dot.backgroundColor = icon.tintColor.cgColor
                icon.layer.addSublayer(dot)
                let jump = CAKeyframeAnimation(keyPath: "transform.translation.y")
                jump.values = [0, -2.8, 0, 0, 0, 0]
                jump.duration = 1.05
                jump.beginTime = dot.convertTime(CACurrentMediaTime(), from: nil) + Double(index) * 0.12
                jump.repeatCount = .infinity
                dot.add(jump, forKey: "jump")
            }
            return
        }
        if let accent = glyph.accent {
            // 独立的位置轨迹叠加到主动作上，不改变图标布局或干扰缩放、旋转。
            let offsets: [(CGFloat, CGFloat)]
            switch accent {
            case .rise: offsets = [(0, -1.4), (0, -0.7)]
            case .dip: offsets = [(0, 1.4), (0, 0.7)]
            case .forward: offsets = [(-0.6, 0), (1.5, 0)]
            case .back: offsets = [(0.6, 0), (-1.5, 0)]
            case .arch: offsets = [(-1, 0), (0, -1.4), (1, 0)]
            case .hook: offsets = [(1.4, 0), (1.4, 1.1), (-0.6, 1.1)]
            case .zig: offsets = [(-1.1, -0.8), (1.1, 0), (-1.1, 0.8)]
            case .knock: offsets = [(0, -0.9), (0, 1.2), (0, -0.4), (0, 0)]
            case .skip: offsets = [(-1.1, -1), (0, 0), (1.1, -1)]
            case .slide: offsets = [(-1.4, 0), (0, 0), (1.4, 0), (1.4, 0)]
            case .loop: offsets = [(1, -0.7), (0, -1.4), (-1, -0.7)]
            case .echo: offsets = [(0, -1.3), (0, 0), (0, -0.7), (0, 0)]
            }
            let path = CAKeyframeAnimation(keyPath: "position")
            path.isAdditive = true
            let origin = NSValue(cgPoint: .zero)
            let points = offsets.map { NSValue(cgPoint: CGPoint(x: $0.0 * CGFloat(sign), y: $0.1)) }
            path.values = [origin] + points + [origin]
            path.duration = period
            path.calculationMode = .cubic
            parts.append(path)
        }
        let group = CAAnimationGroup()
        group.duration = period
        group.animations = parts
        group.repeatCount = .infinity
        icon.layer.add(group, forKey: "taskMotion")
    }
}
