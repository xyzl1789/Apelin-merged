import UIKit

/// 轨道用逻辑坐标排布。按钮的实际中心随轨道更新，缩放后点击和读屏不必反算动画中的位置。
final class ConversationGalaxy: UIView, UIScrollViewDelegate {
    private struct Body: Equatable {
        let id: UUID
        let title: String
        let project: String
        let parent: UUID?
        let state: ChatRuntime.RadarState?
    }
    private let sky = UIScrollView()
    private let chart = UIView()
    private let grid = CAShapeLayer()
    private let edges = CAShapeLayer()
    private let scanner = CALayer()
    private let packets = CALayer()
    private var bodies: [Body] = []
    @objc dynamic private var buttons: [UUID: UIButton] = [:]
    private var previousPositions: [UUID: CGPoint] = [:]
    private var inFlight: [(UUID, UUID, Double)] = []
    private var ticker: Task<Void, Never>?
    @objc dynamic private var centerID: UUID?
    @objc dynamic private var extent: CGFloat = 0
    @objc dynamic private var elapsed: CGFloat = 0
    @objc dynamic private var lastFrame: Double = 0
    @objc dynamic private var active = false
    @objc dynamic private var previousSize = CGSize.zero
    @objc dynamic private var fitting = false
    @objc dynamic private var userViewport = false
    @objc dynamic private var resetViewport = false
    @objc dynamic private var statusIcons: [UUID: ChatActivityIcon] = [:]
    private weak var activityIndex: ChatActivityIndex?

    func showActivity(_ index: ChatActivityIndex) {
        activityIndex = index
        updatePlanets()
    }

    @objc dynamic private func updatePlanets() {
        let enabled = showing && ChatMotion.enabled(.galaxyIcons)
        for key in Array(statusIcons.keys) where !enabled || buttons[key] == nil || activityIndex?.items[key] == nil {
            statusIcons.removeValue(forKey: key)?.removeFromSuperview()
        }
        for body in bodies {
            guard let button = buttons[body.id] else { continue }
            let item = enabled ? activityIndex?.items[body.id] : nil
            guard let item else {
                if body.state == .question || body.state == .approval { button.accessibilityValue = String(localized: "Needs Input") }
                else { button.accessibilityValue = body.state == .working ? String(localized: "Working…") : nil }
                continue
            }
            let icon = statusIcons[body.id] ?? ChatActivityIcon()
            if icon.superview !== button { button.addSubview(icon); statusIcons[body.id] = icon }
            let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
            icon.center = CGPoint(x: button.bounds.midX + (rtl ? -25 : 25), y: 17)
            icon.show(item)
            button.accessibilityValue = item.phase.presentation.title
        }
    }
    @objc dynamic var onOpen: ((UUID) -> Void)?
    @objc dynamic var showing = false {
        didSet {
            if oldValue != showing {
                if showing && ChatMotion.enabled(.galaxyFit) { resetViewport = true; userViewport = false }
                syncMotion()
            }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        sky.delegate = self
        sky.minimumZoomScale = 0.85
        sky.maximumZoomScale = 2.8
        sky.contentInsetAdjustmentBehavior = .never
        sky.showsHorizontalScrollIndicator = false
        sky.showsVerticalScrollIndicator = false
        sky.delaysContentTouches = false
        sky.backgroundColor = .secondarySystemGroupedBackground
        addSubview(sky)
        sky.addSubview(chart)
        grid.fillColor = nil
        grid.lineWidth = 0.85
        edges.fillColor = nil
        edges.lineWidth = 1.3
        edges.lineDashPattern = [3, 4]
        chart.layer.addSublayer(grid)
        chart.layer.addSublayer(scanner)
        chart.layer.addSublayer(edges)
        packets.zPosition = 5
        chart.layer.addSublayer(packets)
        ChatBarMotion.watch(self, update: #selector(syncMotion), stop: #selector(halt))
        NotificationCenter.default.addObserver(self, selector: #selector(syncMotion),
            name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override func didMoveToWindow() { super.didMoveToWindow(); syncMotion() }
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previous) { drawOrbits() }
    }
    @objc dynamic func viewForZooming(in scrollView: UIScrollView) -> UIView? { chart }
    @objc dynamic func scrollViewDidZoom(_ scrollView: UIScrollView) { centerChart() }
    @objc dynamic private func centerChart() {
        let x = max(0, (sky.bounds.width - sky.contentSize.width) / 2)
        let y = max(0, (sky.bounds.height - sky.contentSize.height) / 2)
        sky.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func show(current: UUID?, summaries: [ChatSummary], states: [UUID: ChatRuntime.RadarState]) {
        guard let current else { return }
        let activeIDs = Set(states.keys).union([current])
        let parents = summaries.compactMap { activeIDs.contains($0.id) && $0.relationship == .derived ? $0.parentChatID : nil }
        let visible = activeIDs.union(parents)
        let next = summaries.filter { visible.contains($0.id) }.map {
            Body(id: $0.id, title: $0.displayTitle, project: $0.projectName ?? String(localized: "General Chat"),
                 parent: $0.relationship == .derived ? $0.parentChatID : nil, state: states[$0.id])
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        guard next != bodies || current != centerID else { return }
        previousPositions = buttons.mapValues { $0.center }
        bodies = next
        centerID = current
        let keep = Set(next.map(\.id))
        for id in Array(buttons.keys) where !keep.contains(id) { buttons.removeValue(forKey: id)?.removeFromSuperview() }
        for body in next {
            let id = body.id
            let core = id == current
            let pending = body.state == .question || body.state == .approval
            let button = buttons[id] ?? UIButton(type: .custom)
            if buttons[id] == nil {
                buttons[id] = button
                chart.addSubview(button)
                button.addAction(UIAction { [weak self] _ in self?.onOpen?(id) }, for: .touchUpInside)
            }
            let palette: [UIColor] = [.systemTeal, .systemIndigo, .systemPink, .systemGreen, .systemPurple, .systemBlue]
            let hue = body.project.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
            let color = pending ? UIColor.systemOrange : palette[hue]
            var style = UIButton.Configuration.plain()
            let symbol = core ? "sun.max.fill" : (pending ? "exclamationmark.circle.fill" : "circle.fill")
            style.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: core ? 26 : 16))?.withTintColor(color, renderingMode: .alwaysOriginal)
            style.imagePlacement = .top
            style.imagePadding = 4
            style.contentInsets = .zero
            style.title = body.title
            style.baseForegroundColor = .label
            style.titleLineBreakMode = .byTruncatingTail
            style.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var result = attributes
                result.font = UIFont.systemFont(ofSize: 12, weight: core ? .bold : .medium)
                return result
            }
            button.configuration = style
            button.bounds = CGRect(x: 0, y: 0, width: 94, height: 56)
            button.accessibilityLabel = body.title + " · " + body.project
            button.accessibilityTraits = core ? [.selected, .button] : .button
            if pending { button.accessibilityValue = String(localized: "Needs Input") }
            else { button.accessibilityValue = body.state == .working ? String(localized: "Working…") : nil }
        }
        setNeedsLayout()
        layoutIfNeeded()
        refreshOrbits()
        drawTransfers()
    }

    /// 环间距大于按钮对角线；即便两圈转到同一角度也不会点中邻圈。
    private static func orbit(_ index: Int, total: Int) -> (ring: Int, angle: CGFloat) {
        var ring = 1
        var base = 0
        while index >= base + ring * 6 { base += ring * 6; ring += 1 }
        let seats = min(total - base, ring * 6)
        let fraction = (CGFloat(index - base) + 0.17) / CGFloat(max(1, seats))
        return (ring, fraction * 2 * .pi - .pi / 2)
    }
    @objc dynamic func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        if let state = scrollView.pinchGestureRecognizer?.state, state == .began || state == .changed { userViewport = true }
    }
    @objc dynamic func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { userViewport = true }

    @objc dynamic private var originPoint: CGPoint { CGPoint(x: extent, y: extent) }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let count = max(0, bodies.count - 1)
        let outer = Self.orbit(max(0, count - 1), total: count).ring
        let fit = ChatMotion.enabled(.galaxyFit)
        let modeChanged = fitting != fit
        // 默认至少保留半径 114 和 228 的小圈、大圈；适配只缩放整体，不能删掉大圈。
        let radius = max(228 + 46, CGFloat(outer) * 114 + 66)
        let next = fit ? radius : max(radius, max(bounds.width, bounds.height) / 2)
        if previousSize != bounds.size || extent != next || modeChanged || resetViewport {
            let old = extent
            let offset = sky.contentOffset
            let previousZoom = sky.zoomScale
            let size = previousSize
            let reset = resetViewport || modeChanged || old == 0
            if reset { userViewport = false }
            resetViewport = false
            fitting = fit
            previousSize = bounds.size
            extent = next
            let side = max(1, min(bounds.width, bounds.height) - 24)
            let scale = min(1.2, side / (extent * 2))
            let auto = fit && !userViewport
            let wanted = auto ? scale : (reset ? 1 : previousZoom)
            sky.frame = bounds
            sky.minimumZoomScale = fit ? min(0.85, scale, wanted) : 0.85
            chart.bounds = CGRect(x: 0, y: 0, width: extent * 2, height: extent * 2)
            if abs(previousZoom - wanted) > 0.0001 { sky.setZoomScale(wanted, animated: false) }
            let zoom = sky.zoomScale
            chart.center = CGPoint(x: extent * zoom, y: extent * zoom)
            sky.contentSize = CGSize(width: extent * 2 * zoom, height: extent * 2 * zoom)
            centerChart()
            let dx = reset || auto ? 0 : offset.x + size.width / 2 - old * previousZoom
            let dy = reset || auto ? 0 : offset.y + size.height / 2 - old * previousZoom
            let x = extent * zoom - bounds.width / 2
            let y = extent * zoom - bounds.height / 2
            sky.contentOffset = CGPoint(x: x + min(max(0, x), max(-x, dx)), y: y + min(max(0, y), max(-y, dy)))
            drawOrbits()
            if showing { refreshOrbits() }
        }
        positionBodies()
    }
    @objc dynamic private func drawOrbits() {
        guard extent > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        grid.frame = chart.bounds; edges.frame = chart.bounds; packets.frame = chart.bounds
        scanner.bounds = chart.bounds
        scanner.position = originPoint
        edges.strokeColor = UIColor.systemTeal.withAlphaComponent(0.7).cgColor
        grid.strokeColor = UIColor.secondaryLabel.withAlphaComponent(0.22).cgColor
        let path = UIBezierPath()
        for radius in stride(from: CGFloat(114), through: extent - 46, by: 114) {
            path.append(UIBezierPath(arcCenter: originPoint, radius: radius, startAngle: 0, endAngle: 2 * .pi, clockwise: true))
        }
        grid.path = path.cgPath
        scanner.sublayers?.forEach { $0.removeFromSuperlayer() }
        for step in 0 ..< 16 {
            let wedge = CAShapeLayer()
            wedge.frame = chart.bounds
            let arc = UIBezierPath()
            arc.move(to: originPoint)
            let a = -CGFloat(step) * 0.042
            arc.addArc(withCenter: originPoint, radius: extent - 24, startAngle: a - 0.043, endAngle: a, clockwise: true)
            arc.close()
            wedge.path = arc.cgPath
            wedge.fillColor = UIColor.systemGreen.withAlphaComponent(CGFloat(16 - step) * 0.007).cgColor
            scanner.addSublayer(wedge)
        }
    }
    @objc dynamic private func positionBodies() {
        let buttons = self.buttons
        let satellites = bodies.filter { $0.id != centerID }
        if let centerID { buttons[centerID]?.center = originPoint }
        for (index, body) in satellites.enumerated() {
            let orbit = Self.orbit(index, total: satellites.count)
            let distance = CGFloat(orbit.ring) * 114
            let direction: CGFloat = orbit.ring.isMultiple(of: 2) ? -1 : 1
            let theta = orbit.angle + direction * elapsed * 9 / distance
            buttons[body.id]?.center = CGPoint(x: extent + cos(theta) * distance, y: extent + sin(theta) * distance)
        }
        let path = CGMutablePath()
        for body in bodies {
            guard let parent = body.parent, let from = buttons[parent], let to = buttons[body.id] else { continue }
            path.move(to: from.center); path.addLine(to: to.center)
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        edges.path = path
        CATransaction.commit()
    }
    @objc dynamic private func halt() {
        stopOrbits()
        inFlight.removeAll()
        packets.sublayers?.forEach { $0.removeFromSuperlayer() }
    }
    // 扫描以图层本地时间为准，和星球帧率、触摸、会话增删及标题刷新无关。
    @objc dynamic private var sweepOrigin: CFTimeInterval = 0
    @objc dynamic private var sweepPeriod: CFTimeInterval = 0
    @objc dynamic private var pausedFraction: Double = 0

    @objc dynamic private func sweepFraction(at time: CFTimeInterval) -> Double {
        guard sweepPeriod > 0 else { return pausedFraction }
        return (max(0, time - sweepOrigin) / sweepPeriod).truncatingRemainder(dividingBy: 1)
    }

    @objc dynamic private func syncSweep() {
        let period = 7.5 / Double(ChatMotion.strength)
        guard sweepPeriod != period || scanner.animation(forKey: "sweep") == nil else { return }
        let now = scanner.convertTime(CACurrentMediaTime(), from: nil)
        let fraction = sweepFraction(at: now)
        sweepPeriod = period
        sweepOrigin = now - fraction * period
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = 2 * Double.pi
        spin.timingFunction = CAMediaTimingFunction(name: .linear)
        spin.beginTime = sweepOrigin
        spin.duration = period
        spin.repeatCount = .infinity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scanner.isHidden = false
        scanner.add(spin, forKey: "sweep")
        CATransaction.commit()
    }

    @objc dynamic private func stopOrbits() {
        active = false
        ticker?.cancel(); ticker = nil
        pausedFraction = sweepFraction(at: scanner.convertTime(CACurrentMediaTime(), from: nil))
        sweepPeriod = 0
        scanner.removeAnimation(forKey: "sweep")
        scanner.isHidden = true
        for button in buttons.values { button.layer.removeAnimation(forKey: "echo") }
    }
    @objc dynamic private func syncMotion() {
        updatePlanets()
        if resetViewport || fitting != ChatMotion.enabled(.galaxyFit) { setNeedsLayout() }
        guard showing, window != nil, ChatBarMotion.visible else { halt(); return }
        if !ChatMotion.allows(.transfer) {
            inFlight.removeAll()
            packets.sublayers?.forEach { $0.removeFromSuperlayer() }
        }
        refreshOrbits()
    }
    @objc dynamic private func refreshOrbits() {
        guard showing, window != nil, ChatBarMotion.visible, ChatMotion.allows(.galaxy),
              !UIAccessibility.isVoiceOverRunning, !bodies.isEmpty, extent > 0 else { stopOrbits(); return }
        syncSweep()
        for body in bodies {
            guard let dot = buttons[body.id] else { continue }
            if body.state == .approval || body.state == .question {
                if dot.layer.animation(forKey: "echo") == nil {
                    ChatBarMotion.pulse(dot.layer, at: CACurrentMediaTime(), period: 1.8)
                }
            } else { dot.layer.removeAnimation(forKey: "echo") }
        }
        guard bodies.count > 1 else {
            active = false; ticker?.cancel(); ticker = nil
            return
        }
        guard !active else { return }
        active = true
        lastFrame = CACurrentMediaTime()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 66_666_667)
                guard !Task.isCancelled, let self, self.active else { return }
                let now = CACurrentMediaTime()
                if !self.sky.isTracking && !self.sky.isDecelerating && !self.sky.isZooming && !self.buttons.values.contains(where: { $0.isTracking }) {
                    self.elapsed += CGFloat(min(0.12, now - self.lastFrame)) * ChatMotion.strength
                    self.positionBodies()
                }
                self.lastFrame = now
            }
        }
    }
    @objc dynamic func transfer(from source: UUID, to destination: UUID) {
        guard showing, window != nil, ChatBarMotion.visible, ChatMotion.allows(.transfer) else { return }
        inFlight.append((source, destination, CACurrentMediaTime()))
        if inFlight.count > 16 { inFlight.removeFirst(inFlight.count - 16) }
        drawTransfers()
    }
    @objc dynamic private func drawTransfers() {
        let now = CACurrentMediaTime()
        var waiting: [(UUID, UUID, Double)] = []
        for (source, target, start) in inFlight where now - start < 1.5 {
            guard let a = buttons[source]?.center ?? previousPositions[source],
                  let b = buttons[target]?.center ?? previousPositions[target] else {
                waiting.append((source, target, start))
                continue
            }
            ChatBarMotion.packet(in: packets, from: a, to: b, size: 7)
        }
        inFlight = waiting
    }
}
