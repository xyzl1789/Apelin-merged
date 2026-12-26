import UIKit

/// 以相同拓扑的曲线做插值，全程由合成器驱动。正文增量只改变回声强度，不启动逐帧计时器。
final class ChatTitlePulse: UIView {
    private enum Shape { case thought, tool, reply, waiting }
    private var shape: Shape?
    @objc dynamic private var beat: Date?
    @objc dynamic var shown = false { didSet { redrawPulse() } }
    private let trace = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityElementsHidden = true
        trace.fillColor = nil
        trace.lineWidth = 1.15
        trace.lineCap = .round
        layer.addSublayer(trace)
        ChatBarMotion.watch(self, update: #selector(redrawPulse), stop: #selector(clearPulse))
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ snapshot: ChatTaskDisplay.Snapshot?) {
        let next: Shape?
        switch snapshot?.phase {
        case .thinking, .waiting, .working, .compacting: next = .thought
        case .tool, .parallel, .preparingTool, .next: next = .tool
        case .approval, .rootApproval, .question: next = .waiting
        case .replying: next = .reply
        default: next = nil
        }
        let changed = shape != next
        let tick = snapshot?.latest != beat
        shape = next
        beat = snapshot?.latest
        if changed {
            if next == nil, snapshot?.phase.terminal == true, active, !trace.isHidden {
                let zero = CABasicAnimation(keyPath: "transform.scale.y")
                zero.fromValue = 1; zero.toValue = 0.02
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0.9; fade.toValue = 0
                let end = CAAnimationGroup()
                end.duration = 0.32 / Double(ChatMotion.strength)
                zero.duration = end.duration; fade.duration = end.duration
                end.animations = [zero, fade]
                trace.removeAllAnimations()
                trace.opacity = 0
                trace.add(end, forKey: "end")
            } else { redrawPulse() }
        }
        guard next == .reply, tick, active else { return }
        let echo = CABasicAnimation(keyPath: "transform.scale.y")
        echo.fromValue = 1.6; echo.toValue = 0.6
        echo.duration = 0.38
        trace.add(echo, forKey: "beat")
    }

    @objc dynamic private var active: Bool {
        shown && window != nil && ChatBarMotion.visible && ChatMotion.allows(.pulse)
    }
    @objc dynamic private func clearPulse() { trace.removeAllAnimations(); trace.isHidden = true }
    override func didMoveToWindow() { super.didMoveToWindow(); redrawPulse() }
    override func layoutSubviews() {
        super.layoutSubviews()
        if trace.bounds.size != bounds.size { redrawPulse() }
    }
    @objc dynamic private func redrawPulse() {
        clearPulse()
        guard active, let shape, bounds.width >= 12 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        trace.frame = bounds
        trace.isHidden = false
        trace.opacity = 0.78
        let color: UIColor = shape == .waiting ? .systemOrange : (tintColor ?? .systemBlue)
        trace.strokeColor = color.cgColor
        let frames = (0 ... 24).map { step -> CGPath in
            let path = CGMutablePath()
            for i in 0 ... 64 {
                let x = CGFloat(i) / 64
                let t = x - CGFloat(step) / 24
                let wave: CGFloat
                switch shape {
                case .tool:
                    let d = abs(t - t.rounded())
                    wave = max(0, 1 - d * 12) * cos(d * 62) * 2.2
                case .reply: wave = sin(6 * .pi * t) * 0.85
                case .thought: wave = sin(4 * .pi * t) * 1.65
                case .waiting: wave = 0
                }
                let point = CGPoint(x: x * bounds.width, y: bounds.midY + wave * sin(.pi * x))
                if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            return path
        }
        trace.path = frames.first
        let loop = CAKeyframeAnimation(keyPath: shape == .waiting ? "opacity" : "path")
        if shape == .waiting { loop.values = [0.3, 1, 0.3] } else { loop.values = frames }
        loop.duration = (shape == .tool ? 0.88 : 2.2) / Double(ChatMotion.strength)
        loop.repeatCount = .infinity
        trace.add(loop, forKey: "pulse")
    }
}
