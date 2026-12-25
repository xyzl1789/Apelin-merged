import UIKit

/// The floating rail at the list's trailing edge while the chat scrolls: a
/// capsule of glass standing off the edge, one tick for each message the
/// reader sent, evenly spaced (owner, 2026-11-06), the one at the top of the
/// page drawn longer and tinted. Dragging along it moves the list from one of
/// the reader's messages to the next, with a card beside the finger saying
/// which one and how it began.
///
/// It comes and goes as the system's own scroll indicator does (owner,
/// 2026-11-12): it expands linearly from its middle towards both ends,
/// and contracts back into the middle once the reader stops. With fewer than
/// two of the reader's messages there is nothing to move between, and the
/// system's scroll indicator is left in its place. VoiceOver reaches the same
/// messages through the chat's "Your Messages" rotor, so the rail itself is
/// drawn only.
final class ChatMessageRuler: UIView {
    typealias Entry = ChatHistory.Prompt

    /// The width the ruler takes at the list's edge: what the finger lands on.
    static let width: CGFloat = 28

    /// The reader dragged onto entry `index`; `settled` once the finger lifts.
    var onSelect: ((_ index: Int, _ settled: Bool) -> Void)?
    /// A drag on the ruler began: the list stops where it is.
    var onScrubBegan: (() -> Void)?
    var onScrubCancelled: (() -> Void)?

    private(set) var entries: [Entry] = []
    private(set) var isScrubbing = false
    private var currentIndex = 0

    private let track = GlassSurfaceView(cornerRadius: ChatMessageRuler.railWidth / 2)
    private let ticks = CAShapeLayer()
    private let current = CAShapeLayer()
    private let constellations = ChatHistory.Star.allCases.map { _ in CAShapeLayer() }
    @objc dynamic private var liveTurn: UUID?
    private let preview = RulerPreview()
    private let feedback = UISelectionFeedbackGenerator()
    private var hideWork: DispatchWorkItem?
    private var shown = false

    private static let maximumSpacing: CGFloat = 22
    /// The rail: how wide, how far it stands off the edge, the room its round
    /// ends leave, and how far it stays from this view's own ends.
    private static let railWidth: CGFloat = 16
    private static let railInset: CGFloat = 7
    private static let railPadding: CGFloat = 10
    private static let railMargin: CGFloat = 6

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        alpha = 0
        transform = CGAffineTransform(scaleX: 1, y: 0.001)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true

        track.isUserInteractionEnabled = false
        addSubview(track)

        // The rail floats over the page rather than being part of it: its
        // shadow is this view's, cast from the shape `layoutSubviews` gives it.
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.16
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 2)

        ticks.strokeColor = UIColor.label.withAlphaComponent(0.35).cgColor
        ticks.lineCap = .round
        layer.addSublayer(ticks)
        current.strokeColor = UIColor.tintColor.cgColor
        current.lineCap = .round
        current.lineWidth = 3
        layer.addSublayer(current)
        for stars in constellations { layer.addSublayer(stars) }
        for name in [ChatMotion.changed, UIAccessibility.reduceMotionStatusDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(redrawRail), name: name, object: nil)
        }

        preview.alpha = 0
        addSubview(preview)

        let press = UILongPressGestureRecognizer(target: self, action: #selector(scrubbed(_:)))
        press.minimumPressDuration = 0
        press.allowableMovement = .greatestFiniteMagnitude
        addGestureRecognizer(press)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    /// 切换会话时丢弃旧手势，防止抬指跳到新会话的同一序号。
    func resetForConversation() {
        isScrubbing = false
        hideWork?.cancel()
        preview.layer.removeAllAnimations()
        preview.alpha = 0
        setShown(false, animated: false)
        show([])
    }

    /// The reader's messages in the list, oldest first.
    func show(_ entries: [Entry], live: UUID? = nil) {
        guard live != liveTurn || entries != self.entries else { return }
        liveTurn = live
        let otherChat = entries.first?.id != self.entries.first?.id
        self.entries = entries
        currentIndex = min(currentIndex, max(0, entries.count - 1))
        if entries.count < 2 || (otherChat && !isScrubbing) {
            setShown(false, animated: false)
        }
        setNeedsLayout()
    }

    /// The entry at the top of the page now, as the list scrolls.
    func setCurrent(_ index: Int) {
        guard !isScrubbing, index != currentIndex, entries.indices.contains(index) else { return }
        currentIndex = index
        drawTicks()
    }

    /// The list is moving under the reader's hand, or has just stopped.
    func listMoved(_ moving: Bool) {
        guard entries.count >= 2 else { return }
        if moving {
            setShown(true, animated: true)
        } else if !isScrubbing {
            scheduleHide()
        }
    }

    private func scheduleHide() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !isScrubbing else { return }
            setShown(false, animated: true)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func setShown(_ shown: Bool, animated: Bool) {
        hideWork?.cancel()
        guard shown != self.shown else { return }
        self.shown = shown
        // Only a rail that can be seen takes a touch: the list keeps its edge
        // the rest of the time.
        isUserInteractionEnabled = shown
        let change = {
            self.alpha = shown ? 1 : 0
            self.transform = shown ? .identity : CGAffineTransform(scaleX: 1, y: 0.001)
        }
        guard animated, ChatMotion.allows(.master) else {
            layer.removeAllAnimations()
            change()
            return
        }
        // Both ends travel equally far from the fixed midpoint, at constant
        // speed. A reversal continues from its presentation state.
        UIView.animate(
            withDuration: 0.24,
            delay: 0,
            options: [.beginFromCurrentState, .allowUserInteraction, .curveLinear],
            animations: change,
        )
    }

    // MARK: Layout

    // 粘贴多行文字时，输入框的高度动画可能暂时压空滑轨。
    // 此时 insetBy 会产生空矩形，不能再用它的中心点计算采样数。
    private var hasRailSpace: Bool {
        let box = bounds
        return !box.isEmpty && box.width.isFinite && box.height.isFinite
            && box.midX.isFinite && box.midY.isFinite
            && box.height > 2 * (Self.railPadding + Self.railMargin)
    }

    /// 各刻度相对滑轨中心对称排列，间距不超过 maximumSpacing。
    private func position(of index: Int) -> CGFloat {
        let box = bounds
        guard entries.count > 1 else { return box.midY }
        let available = max(0, box.height - 2 * (Self.railPadding + Self.railMargin))
        let spacing = min(Self.maximumSpacing, available / CGFloat(entries.count - 1))
        let used = spacing * CGFloat(entries.count - 1)
        return box.midY - used / 2 + spacing * CGFloat(index)
    }

    /// The rail's frame in this view: a capsule standing off the edge, as long
    /// as the ticks it holds plus the room its round ends need.
    private var railFrame: CGRect {
        let width = Self.railWidth
        let x = laysOutRightToLeft
            ? Self.railInset
            : bounds.width - Self.railInset - width
        guard !entries.isEmpty else {
            return CGRect(x: x, y: bounds.midY - width / 2, width: width, height: width)
        }
        let top = position(of: 0) - Self.railPadding
        let bottom = position(of: entries.count - 1) + Self.railPadding
        return CGRect(x: x, y: top, width: width, height: max(width, bottom - top))
    }

    /// The entry nearest `y`.
    private func index(at y: CGFloat) -> Int? {
        guard hasRailSpace, y.isFinite, !entries.isEmpty else { return nil }
        guard entries.count > 1 else { return 0 }
        let first = position(of: 0)
        let last = position(of: entries.count - 1)
        let fraction = (y - first) / max(1, last - first)
        guard fraction.isFinite else { return nil }
        return Int(exactly: (min(max(fraction, 0), 1) * CGFloat(entries.count - 1)).rounded())
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let ready = hasRailSpace
        track.isHidden = !ready
        preview.isHidden = !ready
        guard ready else {
            layer.shadowPath = nil
            ticks.isHidden = true
            current.isHidden = true
            constellations.forEach { $0.isHidden = true }
            return
        }
        let rail = railFrame
        track.frame = rail
        layer.shadowPath = UIBezierPath(
            roundedRect: rail,
            cornerRadius: rail.width / 2,
        ).cgPath
        drawTicks()
        placePreview()
    }

    private var tickLayout: (count: Int, bounds: CGRect, middle: CGFloat)?

    @objc dynamic private func redrawRail() {
        drawTicks()
        if isScrubbing, entries.indices.contains(currentIndex) { updatePreview() }
    }

    private func star(at index: Int) -> ChatHistory.Star {
        entries[index].id == liveTurn ? .live : entries[index].star
    }

    /// 仅按屏幕高度取样；当前项始终精确绘制，密集长历史也不会叠成实线。
    @objc dynamic private func drawStars() {
        let paths = constellations.map { _ in UIBezierPath() }
        let x = railFrame.midX
        let last = entries.count - 1
        let focus = position(of: currentIndex)
        let distance = position(of: last) - position(of: 0)
        guard let samples = Int(exactly: (distance / 8).rounded(.down)) else { return }
        let intervals = min(last, max(1, samples))
        let magnifies = isScrubbing && ChatMotion.allows(.stars)
        func add(_ index: Int, selected: Bool) {
            let y = position(of: index)
            let distance = abs(y - focus)
            guard selected || distance > 7 else { return }
            let kind = star(at: index)
            let near = magnifies ? max(0, 1 - distance / 36) * ChatMotion.strength : 0
            let r: CGFloat = selected ? 4.4 + near : 1.8 + near
            let path = paths[kind.rawValue]
            if selected || kind == .built || kind == .live {
                for i in 0 ..< 8 {
                    let angle = CGFloat(i) * .pi / 4
                    let radius = i.isMultiple(of: 2) ? r : r * 0.46
                    let point = CGPoint(x: x + cos(angle) * radius, y: y + sin(angle) * radius)
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                path.close()
            } else {
                let rect = CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)
                path.append(kind == .failed ? UIBezierPath(rect: rect) : UIBezierPath(ovalIn: rect))
            }
        }
        for sample in 0 ... intervals { add(sample * last / max(1, intervals), selected: false) }
        add(currentIndex, selected: true)
        for kind in ChatHistory.Star.allCases {
            let color: UIColor
            switch kind {
            case .plain: color = .secondaryLabel
            case .completed: color = .systemTeal
            case .built: color = .systemGreen
            case .failed: color = .systemRed
            case .stopped: color = .systemOrange
            case .live: color = tintColor
            }
            let group = constellations[kind.rawValue]
            group.fillColor = color.resolvedColor(with: traitCollection).cgColor
            group.path = paths[kind.rawValue].cgPath
        }
    }

    private func drawTicks() {
        guard hasRailSpace, let height = Int(exactly: bounds.height.rounded(.up)) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let stars = ChatMotion.enabled(.stars) && entries.indices.contains(currentIndex)
        constellations.forEach { $0.isHidden = !stars }
        ticks.isHidden = stars
        current.isHidden = stars
        if stars {
            drawStars()
            CATransaction.commit()
            return
        }
        let spacing = entries.count > 1 ? abs(position(of: 1) - position(of: 0)) : Self.maximumSpacing
        ticks.lineWidth = spacing >= 4 ? 2 : 1
        // The marks sit in the rail, centred, so a tick reads the same in
        // either writing direction.
        let middle = railFrame.midX
        if tickLayout?.count != entries.count || tickLayout?.bounds != bounds || tickLayout?.middle != middle {
            tickLayout = (entries.count, bounds, middle)
            let path = UIBezierPath()
            // 只抽样绘制重叠的刻度，保留两端。手势和转子仍使用完整索引。
            let last = entries.count - 1
            let intervals = min(last, max(1, height))
            if intervals >= 0 {
                for tick in 0 ... intervals {
                    let index = tick * last / max(1, intervals)
                    let y = position(of: index)
                    path.move(to: CGPoint(x: middle - 3, y: y))
                    path.addLine(to: CGPoint(x: middle + 3, y: y))
                }
            }
            ticks.path = path.cgPath
        }
        let mark = UIBezierPath()
        if entries.indices.contains(currentIndex) {
            let y = position(of: currentIndex)
            mark.move(to: CGPoint(x: middle - 5, y: y))
            mark.addLine(to: CGPoint(x: middle + 5, y: y))
        }
        current.path = mark.cgPath
        ticks.strokeColor = UIColor.label
            .withAlphaComponent(0.35)
            .resolvedColor(with: traitCollection).cgColor
        current.strokeColor = tintColor.resolvedColor(with: traitCollection).cgColor
        CATransaction.commit()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        drawTicks()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        drawTicks()
        setNeedsLayout()
    }

    // MARK: Scrubbing

    @objc private func scrubbed(_ press: UILongPressGestureRecognizer) {
        let y = press.location(in: self).y
        switch press.state {
        case .began:
            guard !entries.isEmpty, let index = index(at: y) else { return }
            isScrubbing = true
            hideWork?.cancel()
            feedback.prepare()
            onScrubBegan?()
            select(index, settled: false, force: true)
            setPreviewShown(true)
        case .changed:
            // The entries can be replaced mid-scrub; a step with none to move
            // between leaves the gesture alone rather than reading past them.
            guard isScrubbing, let index = index(at: y), entries.indices.contains(index) else { return }
            select(index, settled: false, force: false)
        case .ended, .cancelled, .failed:
            // Finishing never waits on the list: whatever happened to it
            // while the finger was down, the scrub is over.
            guard isScrubbing else { return }
            isScrubbing = false
            drawTicks()
            if press.state == .ended {
                onSelect?(currentIndex, true)
            } else {
                onScrubCancelled?()
            }
            setPreviewShown(false)
            scheduleHide()
        default:
            break
        }
    }

    private func select(_ index: Int, settled: Bool, force: Bool) {
        guard force || index != currentIndex else { return }
        if index != currentIndex {
            feedback.selectionChanged()
            feedback.prepare()
        }
        currentIndex = index
        drawTicks()
        updatePreview()
        onSelect?(index, settled)
    }

    @objc dynamic private func updatePreview() {
        let status: String?
        switch ChatMotion.enabled(.stars) ? star(at: currentIndex) : .plain {
        case .plain: status = nil
        case .built: status = String(localized: "Build Succeeded")
        case .failed: status = String(localized: "Failed")
        case .stopped: status = String(localized: "Stopped")
        case .completed: status = String(localized: "Completed")
        case .live: status = String(localized: "Working…")
        }
        preview.show(entries[currentIndex], number: currentIndex + 1, of: entries.count, status: status)
        placePreview()
    }

    private func setPreviewShown(_ shown: Bool) {
        let change = { self.preview.alpha = shown ? 1 : 0 }
        guard ChatMotion.allows(.master) else {
            change()
            return
        }
        UIView.animate(withDuration: shown ? 0.12 : 0.2, delay: 0, options: [.beginFromCurrentState], animations: change)
    }

    /// The card beside the rail, level with the entry, kept on the track.
    private func placePreview() {
        guard entries.indices.contains(currentIndex) else { return }
        let width = min(260, max(160, (superview?.bounds.width ?? 320) * 0.62))
        let size = preview.size(forWidth: width)
        let y = min(max(position(of: currentIndex) - size.height / 2, 0), max(0, bounds.height - size.height))
        let rail = railFrame
        let x = laysOutRightToLeft ? rail.maxX + 8 : rail.minX - size.width - 8
        preview.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// 预览卡片不抢列表触摸；标尺自身向内扩到至少 44 点，不改变可见宽度。
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard hasRailSpace, isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return false }
        let extra = max(0, 44 - bounds.width)
        let rect = laysOutRightToLeft
            ? CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width + extra, height: bounds.height)
            : CGRect(x: bounds.minX - extra, y: bounds.minY, width: bounds.width + extra, height: bounds.height)
        return rect.contains(point)
    }
}

/// The card shown while the ruler is dragged: which of the reader's messages
/// it is, when it was sent, and how it began.
private final class RulerPreview: UIView {
    // A preview overlays message text: glass lets those glyphs show through
    // in both appearances. Keep the reading surface opaque instead.
    private let ground = UIView()
    private let headLabel = UILabel()
    private let textLabel = UILabel()
    private static let padding = UIEdgeInsets(top: 8, left: 12, bottom: 9, right: 12)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.12
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 3)
        ground.backgroundColor = .secondarySystemBackground
        ground.layer.cornerRadius = 12
        ground.layer.cornerCurve = .continuous
        ground.clipsToBounds = true
        addSubview(ground)

        headLabel.font = .preferredFont(forTextStyle: .caption2)
        headLabel.adjustsFontForContentSizeCategory = true
        headLabel.textColor = .secondaryLabel
        headLabel.numberOfLines = 1
        addSubview(headLabel)

        textLabel.font = .preferredFont(forTextStyle: .footnote)
        textLabel.adjustsFontForContentSizeCategory = true
        textLabel.textColor = .label
        textLabel.numberOfLines = 3
        textLabel.lineBreakMode = .byTruncatingTail
        addSubview(textLabel)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func show(_ entry: ChatMessageRuler.Entry, number: Int, of total: Int, status: String?) {
        var head = String(localized: "Message \(number) of \(total)")
        if let status { head += " · " + status }
        if let sent = entry.sentAt {
            let time = Calendar.current.isDateInToday(sent)
                ? sent.formatted(date: .omitted, time: .shortened)
                : sent.formatted(date: .abbreviated, time: .shortened)
            head += " · " + time
        }
        headLabel.text = head
        let text = String(entry.text.prefix(320)).trimmingCharacters(in: .whitespacesAndNewlines)
        textLabel.text = text.isEmpty ? String(localized: "Attachment") : text
        textLabel.textAlignment = laysOutRightToLeft ? .right : .left
        headLabel.textAlignment = textLabel.textAlignment
        setNeedsLayout()
    }

    func size(forWidth width: CGFloat) -> CGSize {
        let inner = width - Self.padding.left - Self.padding.right
        let head = headLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude))
        let text = textLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude))
        let used = min(inner, max(ceil(head.width), ceil(text.width)))
        return CGSize(
            width: used + Self.padding.left + Self.padding.right,
            height: ceil(head.height) + 2 + ceil(text.height) + Self.padding.top + Self.padding.bottom,
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ground.frame = bounds
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: 12).cgPath
        let inner = bounds.inset(by: Self.padding)
        let head = headLabel.sizeThatFits(CGSize(width: inner.width, height: .greatestFiniteMagnitude))
        headLabel.frame = CGRect(x: inner.minX, y: inner.minY, width: inner.width, height: ceil(head.height))
        textLabel.frame = CGRect(
            x: inner.minX,
            y: headLabel.frame.maxY + 2,
            width: inner.width,
            height: max(0, inner.maxY - headLabel.frame.maxY - 2),
        )
    }
}
