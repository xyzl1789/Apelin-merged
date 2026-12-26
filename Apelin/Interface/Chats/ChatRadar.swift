import UIKit

/// 会话位置按标识保留。角标只计其他会话中真正需要用户操作的请求。
final class ChatRadarView: UIControl {
    private let rings = CAShapeLayer()
    private let beam = CALayer()
    private let echoes = CALayer()
    private let marker = UILabel()
    private var signals: [UUID: ChatRuntime.RadarState] = [:]
    @objc dynamic private var points: [UUID: CALayer] = [:]
    @objc dynamic private var current: UUID?
    @objc dynamic var onRadar: (() -> Void)?
    @objc dynamic var onGalaxy: (() -> Void)?
    @objc dynamic var shown = false { didSet { refreshSweep() } }
    override var intrinsicContentSize: CGSize { CGSize(width: 36, height: 44) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = String(localized: "Chat Radar")
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: String(localized: "Chat Galaxy")) { [weak self] _ in
            self?.onGalaxy?(); return true
        }]
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(expandRadar(_:)))
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapRadar))
        tap.require(toFail: hold)
        addGestureRecognizer(hold)
        addGestureRecognizer(tap)
        rings.fillColor = nil
        rings.lineWidth = 1.2
        layer.addSublayer(rings)
        layer.addSublayer(beam)
        layer.addSublayer(echoes)
        marker.isHidden = true
        marker.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        marker.textAlignment = .center
        marker.backgroundColor = .systemOrange
        marker.textColor = .black
        marker.layer.cornerRadius = 7
        marker.clipsToBounds = true
        addSubview(marker)
        ChatBarMotion.watch(self, update: #selector(refreshSweep), stop: #selector(stopSweep))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc dynamic private func tapRadar() { onRadar?() }
    @objc dynamic private func expandRadar(_ sender: UILongPressGestureRecognizer) {
        if sender.state == .began { onGalaxy?() }
    }
    override func accessibilityActivate() -> Bool { tapRadar(); return true }

    func show(_ next: [UUID: ChatRuntime.RadarState], current id: UUID, waiting: Int, animated: Bool) {
        let old = signals
        signals = next
        current = id
        marker.isHidden = waiting == 0
        marker.text = waiting > 99 ? "99+" : String(waiting)
        accessibilityValue = waiting > 0 ? String(localized: "Needs Input") + " (\(waiting))" : String(localized: "\(next.count) working")
        let animate = animated && canSweep
        for key in old.keys where next[key] == nil {
            guard let dot = points.removeValue(forKey: key) else { continue }
            dot.removeAllAnimations()
            dot.sublayers?.forEach { $0.removeFromSuperlayer() }
            if animate {
                let shrink = CAKeyframeAnimation(keyPath: "transform.scale")
                shrink.values = [1, 1.65, 0.01]
                shrink.duration = 0.36 / Double(ChatMotion.strength)
                CATransaction.begin()
                CATransaction.setCompletionBlock { [weak dot] in dot?.removeFromSuperlayer() }
                dot.add(shrink, forKey: "depart")
                CATransaction.commit()
            } else { dot.removeFromSuperlayer() }
        }
        for key in next.keys where points[key] == nil {
            let dot = CALayer()
            echoes.addSublayer(dot)
            points[key] = dot
        }
        setNeedsLayout()
        layoutIfNeeded()
        if animate {
            for (key, state) in next where state != .working && old[key] != state {
                guard let dot = points[key] else { continue }
                for step in 0 ..< 2 {
                    let wave = CAShapeLayer()
                    wave.fillColor = nil
                    wave.strokeColor = UIColor.systemOrange.cgColor
                    wave.path = UIBezierPath(ovalIn: CGRect(x: -2, y: -2, width: 4, height: 4)).cgPath
                    wave.position = CGPoint(x: dot.bounds.midX, y: dot.bounds.midY)
                    wave.opacity = 0
                    let grow = CABasicAnimation(keyPath: "transform.scale")
                    grow.fromValue = 1; grow.toValue = 3.5
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 1; fade.toValue = 0
                    let ring = CAAnimationGroup()
                    ring.duration = 0.72 / Double(ChatMotion.strength)
                    grow.duration = ring.duration; fade.duration = ring.duration
                    ring.animations = [grow, fade]
                    ring.beginTime = CACurrentMediaTime() + 0.27 * Double(step)
                    CATransaction.begin()
                    CATransaction.setCompletionBlock { [weak wave] in wave?.removeFromSuperlayer() }
                    dot.addSublayer(wave)
                    wave.add(ring, forKey: "waiting")
                    CATransaction.commit()
                }
            }
        }
    }

    @objc dynamic func transfer(from source: UUID, to destination: UUID) {
        guard shown, window != nil, !isHidden else { return }
        func position(_ id: UUID) -> CGPoint {
            if id == current { return CGPoint(x: bounds.midX, y: bounds.midY) }
            return points[id]?.position ?? Self.anchor(id, center: CGPoint(x: bounds.midX, y: bounds.midY), radius: 9)
        }
        ChatBarMotion.packet(in: echoes, from: position(source), to: position(destination), size: 3.8)
    }

    @objc dynamic private var canSweep: Bool {
        shown && window != nil && !isHidden && ChatMotion.allows(.radar) && ChatBarMotion.visible
    }

    @objc dynamic private func stopSweep() {
        beam.removeAnimation(forKey: "sweep")
        for dot in points.values {
            dot.removeAnimation(forKey: "echo")
            dot.sublayers?.forEach { $0.removeFromSuperlayer() }
        }
        echoes.sublayers?.filter { $0.animation(forKey: "packet") != nil || $0.animation(forKey: "depart") != nil }
            .forEach { $0.removeFromSuperlayer() }
    }

    @objc dynamic private func refreshSweep() {
        if !ChatMotion.allows(.transfer) {
            echoes.sublayers?.filter { $0.animation(forKey: "packet") != nil }.forEach { $0.removeFromSuperlayer() }
        }
        if !canSweep { stopSweep() }
        setNeedsLayout()
    }

    override func didMoveToWindow() { super.didMoveToWindow(); refreshSweep() }
    override func traitCollectionDidChange(_ previous: UITraitCollection?) { super.traitCollectionDidChange(previous); setNeedsLayout() }
    override func tintColorDidChange() { super.tintColorDidChange(); setNeedsLayout() }

    @objc dynamic private static func anchor(_ id: UUID, center: CGPoint, radius: CGFloat) -> CGPoint {
        let angle = CGFloat(id.uuid.0) / 128 * .pi
        return CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = max(0, min(10.3, min(bounds.width, bounds.height) / 2 - 1))
        let width = min(bounds.width, max(14, ceil(marker.intrinsicContentSize.width) + 6))
        marker.frame = CGRect(x: effectiveUserInterfaceLayoutDirection == .rightToLeft ? 0 : bounds.width - width,
                              y: max(0, center.y - 18), width: width, height: 14)
        let accent = (signals.isEmpty ? UIColor.secondaryLabel : UIColor.systemGreen).resolvedColor(with: traitCollection)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rings.frame = bounds
        echoes.frame = bounds
        beam.bounds = bounds
        beam.position = center
        rings.strokeColor = accent.withAlphaComponent(0.78).cgColor
        let circles = UIBezierPath()
        for r in [radius, radius * 0.52] {
            circles.append(UIBezierPath(arcCenter: center, radius: r, startAngle: 0, endAngle: 2 * .pi, clockwise: true))
        }
        rings.path = circles.cgPath
        beam.sublayers?.forEach { $0.removeFromSuperlayer() }
        for step in 0 ..< (signals.isEmpty ? 1 : 13) {
            let ray = CAShapeLayer()
            let angle = -CGFloat.pi / 4 - CGFloat(step) * 0.09
            let path = UIBezierPath()
            path.move(to: center)
            path.addLine(to: CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle)))
            ray.path = path.cgPath
            ray.strokeColor = accent.withAlphaComponent(step == 0 ? 1 : (13 - CGFloat(step)) / 34).cgColor
            ray.lineWidth = step == 0 ? 1.65 : 1.05
            beam.addSublayer(ray)
        }
        let active = canSweep && !signals.isEmpty
        let period = 3.8 / Double(ChatMotion.strength)
        if !active { beam.removeAnimation(forKey: "sweep") }
        else if beam.animation(forKey: "sweep")?.duration != period { ChatBarMotion.orbit(beam, duration: period) }
        let ids = signals.keys.sorted { $0.uuidString < $1.uuidString }
        for (index, key) in ids.enumerated() {
            guard let dot = points[key] else { continue }
            let waiting = signals[key] != .working
            let ring = index / 8
            let count = min(8, ids.count - 8 * ring)
            let turn = (CGFloat(index % 8) + 0.75 + CGFloat(ring) * 0.41) / CGFloat(count)
            let angle = turn * 2 * .pi - .pi / 4
            let distance = radius * (ring % 2 == 0 ? 0.78 : 0.37)
            let size: CGFloat = ids.count <= 8 ? 3.6 : 2.5
            dot.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            dot.cornerRadius = size / 2
            dot.position = CGPoint(x: center.x + distance * cos(angle), y: center.y + distance * sin(angle))
            dot.backgroundColor = (waiting ? UIColor.systemOrange : accent).cgColor
            dot.zPosition = waiting ? 1 : 0
            dot.removeAnimation(forKey: "echo")
            if active && !waiting {
                let phase = Double(turn.truncatingRemainder(dividingBy: 1)) * period
                let rotation = beam.presentation()?.transform ?? CATransform3DIdentity
                let elapsed = Double(atan2(rotation.m12, rotation.m11)) / (2 * .pi) * period
                ChatBarMotion.pulse(dot, at: CACurrentMediaTime() + phase - elapsed - 2 * period, period: period)
            }
        }
        CATransaction.commit()
    }
}
