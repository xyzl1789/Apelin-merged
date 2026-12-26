import ListViewKit
import UIKit

/// 和正文一起滚动的单行状态。历史行只画一次，只有上屏的进行中任务需要时钟。
final class ChatTaskStatusRow: ListRowView {
    static let height: CGFloat = 20
    private let glyphs = TaskGlyphStrip()
    @objc dynamic var allowsEffects: (() -> Bool)?
    private let stage = UILabel()
    private let idle = UILabel()
    private let clock = UILabel()
    private var snapshot: ChatTaskDisplay.Snapshot?
    private var ticker: Task<Void, Never>?
    private var quietSeconds: Int?
    @objc dynamic var onTimeline: (() -> Void)?
    private let hold = UILongPressGestureRecognizer()
    @objc dynamic private var motionAllowed = false
    @objc dynamic private var lastTick: Date?
    private let crown = UIImageView(image: UIImage(systemName: "crown.fill"))
    private let parcel = UIImageView()

    /// 结果由真实构建回执驱动；等待旧槽位制动，不挤占下一项工具的空间。
    @objc dynamic func finishFactory(_ turn: UUID, success: Bool) {
        guard snapshot?.turn == turn, allowsEffects?() == true, ChatMotion.allows(.factory), window != nil else { return }
        if !success { glyphs.nudgeBuildFailure() }
        if parcel.superview == nil {
            parcel.contentMode = .scaleAspectFit
            parcel.isAccessibilityElement = false
            parcel.isUserInteractionEnabled = false
            parcel.layer.opacity = 0
            addSubview(parcel)
        }
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        parcel.frame = CGRect(x: rtl ? glyphs.frame.maxX + 2 : glyphs.frame.minX - 18, y: bounds.midY - 8, width: 16, height: 16)
        parcel.image = UIImage(systemName: success ? "shippingbox.fill" : "wrench.adjustable.fill")
        parcel.tintColor = success ? .systemBrown : .systemOrange
        parcel.subviews.forEach { $0.removeFromSuperview() }
        if success {
            let mark = UIImageView(image: UIImage(systemName: "checkmark.circle.fill"))
            mark.frame = CGRect(x: 8, y: 8, width: 10, height: 10)
            mark.backgroundColor = .systemBackground
            mark.layer.cornerRadius = 5
            mark.tintColor = .systemGreen
            parcel.addSubview(mark)
        }
        let move = CAKeyframeAnimation(keyPath: "transform.translation.y")
        move.values = [6, -2, 0, 0, -2]
        let size = CAKeyframeAnimation(keyPath: "transform.scale")
        size.values = [0.2, 1.12, 1, 1, 0.76]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 1, 0]
        let reveal = CAAnimationGroup()
        reveal.beginTime = CACurrentMediaTime() + TaskBuildGears.coast
        reveal.duration = 1.42 / Double(ChatMotion.strength)
        for track in [move, size, fade] { track.duration = reveal.duration; track.keyTimes = [0, 0.13, 0.22, 0.83, 1] }
        reveal.animations = [move, size, fade]
        parcel.layer.add(reveal, forKey: "factory")
    }

    /// 独占小队前方的 20 点留白，不挤压文字、改行高或覆盖正在动作的成员。
    @objc dynamic func crownSquad(_ turn: UUID) {
        guard snapshot?.turn == turn, snapshot?.phase.terminal == false, window != nil,
              ChatMotion.allows(.crown), allowsEffects?() == true else { return }
        if crown.superview == nil {
            crown.isAccessibilityElement = false
            crown.isUserInteractionEnabled = false
            crown.contentMode = .scaleAspectFit
            crown.tintColor = .systemYellow
            crown.layer.opacity = 0
            addSubview(crown)
        }
        setNeedsLayout()
        let size = CAKeyframeAnimation(keyPath: "transform.scale")
        size.values = [0.2, 1.12, 0.95, 1, 1, 0.7]
        let lift = CAKeyframeAnimation(keyPath: "transform.translation.y")
        lift.values = [4, -1, 0, 0, -2]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, 0.13, 0.78, 1]
        let group = CAAnimationGroup()
        group.duration = 1.15 * Double(ChatMotion.strength)
        group.animations = [size, lift, fade]
        group.animations?.forEach { $0.duration = group.duration }
        crown.layer.add(group, forKey: "hundred")
    }

    @objc dynamic func celebrateTurn(_ id: UUID) {
        guard snapshot?.turn == id, snapshot?.phase == .completed, window != nil,
              allowsEffects?() == true else { return }
        let tick = CAKeyframeAnimation(keyPath: "transform.scale")
        tick.values = [0.58, 1.16, 0.96, 1]
        tick.duration = 0.36
        tick.timingFunctions = [.init(name: .easeOut), .init(name: .easeInEaseOut), .init(name: .easeOut)]
        glyphs.layer.add(tick, forKey: "turnFinish")
        let settle = CAKeyframeAnimation(keyPath: "transform.translation.x")
        let sign: CGFloat = effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        settle.values = [-3 * sign, 0.6 * sign, 0]
        settle.duration = 0.3
        stage.layer.add(settle, forKey: "turnFinish")
    }

    @objc dynamic func stopTurnCelebration() {
        glyphs.layer.removeAnimation(forKey: "turnFinish")
        stage.layer.removeAnimation(forKey: "turnFinish")
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        clipsToBounds = true
        stage.font = .systemFont(ofSize: 12, weight: .medium)
        stage.textColor = .secondaryLabel
        stage.lineBreakMode = .byTruncatingTail
        stage.minimumScaleFactor = 0.85
        clock.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        clock.textColor = .secondaryLabel
        idle.font = clock.font
        idle.textColor = .systemOrange
        for view in [glyphs as UIView, stage, idle, clock] {
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        hold.addTarget(self, action: #selector(showJourney))
        hold.isEnabled = false
        addGestureRecognizer(hold)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(resumeClock), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(resumeClock), name: ForegroundBackground.becameVisible, object: nil)
        center.addObserver(self, selector: #selector(pauseClock), name: UIApplication.willResignActiveNotification, object: nil)
        for name in [UIAccessibility.reduceMotionStatusDidChangeNotification, ChatMotion.changed] {
            center.addObserver(self, selector: #selector(updateMotion), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        show(nil)
        allowsEffects = nil
        onTimeline = nil
    }

    @objc dynamic private func showJourney() {
        if hold.state == .began { onTimeline?() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { pauseClock() } else { resumeClock() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let inset = ChatMessageRow.insets(for: bounds.width).left
        let width = max(0, bounds.width - 2 * inset)
        func box(_ x: CGFloat, _ length: CGFloat) -> CGRect {
            CGRect(x: inset + (rtl ? width - x - length : x), y: 0, width: length, height: bounds.height)
        }
        guard let snapshot else { return }
        let clockWidth = clock.isHidden ? 0 : min(max(0, width - 20), ceil(clock.intrinsicContentSize.width) + 1)
        let room = max(0, width - clockWidth - (clock.isHidden ? 0 : 8))
        let stripWidth = glyphs.render(snapshot, fitting: max(15, room - 92), rtl: rtl,
                                       quiet: quietSeconds != nil, animated: motionAllowed,
                                       finishBuild: snapshot.phase.terminal && allowsEffects?() == true && ChatMotion.allows(.tools))
        glyphs.frame = box(0, stripWidth)
        if crown.superview != nil {
            crown.frame = CGRect(x: rtl ? glyphs.frame.maxX + 3 : glyphs.frame.minX - 17,
                                 y: bounds.midY - 7, width: 14, height: 12)
        }
        let start = stripWidth + 5
        let available = max(0, room - start)
        clock.frame = box(width - clockWidth, clockWidth)
        // 倒计时和静默提醒都不参与状态文案的排版。长工具名优先让位给总用时。
        let titleWidth = ceil(stage.intrinsicContentSize.width) + 1
        var idleWidth: CGFloat = 0
        if let quietSeconds {
            idle.text = "· " + String(localized: "No progress for \(quietSeconds) s")
            idleWidth = ceil(idle.intrinsicContentSize.width) + 1
            if titleWidth + 5 + idleWidth > available {
                idle.text = "· " + Duration.seconds(quietSeconds).formatted(.units(allowed: [.seconds], width: .narrow))
                idleWidth = ceil(idle.intrinsicContentSize.width) + 1
                if titleWidth + 5 + idleWidth > available { idleWidth = 0 }
            }
        }
        idle.isHidden = idleWidth == 0
        let stageWidth = idleWidth > 0 ? titleWidth : available
        stage.frame = box(start, stageWidth)
        idle.frame = box(start + stageWidth + 5, idleWidth)
    }

    func show(_ next: ChatTaskDisplay.Snapshot?) {
        guard snapshot != next else { return }
        let previous = snapshot
        snapshot = next
        hold.isEnabled = next?.timeline != nil && next?.phase.terminal == true
        accessibilityCustomActions = hold.isEnabled ? [
            UIAccessibilityCustomAction(name: String(localized: "Turn Timeline")) { [weak self] _ in
                self?.onTimeline?()
                return true
            },
        ] : nil
        // 流式片段只改变最近活动时间，不能反复重启计时和动效。
        if let next, !next.phase.terminal, previous?.phase == next.phase,
           previous?.started == next.started, previous?.turn == next.turn,
           previous?.squad == next.squad, previous?.waitingSince == next.waitingSince, quietSeconds == nil { return }
        if previous?.turn != next?.turn || previous?.started != next?.started || next == nil {
            pauseClock()
        } else if next?.phase.terminal == true {
            // 同一轮的可见终态留到下次布局交接，不能在此先拆掉正在减速的齿轮。
            ticker?.cancel()
            ticker = nil
            lastTick = nil
            motionAllowed = false
            crown.layer.removeAnimation(forKey: "hundred")
            stopTurnCelebration()
        }
        quietSeconds = nil
        accessibilityValue = nil
        idle.isHidden = true
        idle.text = nil
        clock.text = nil
        clock.isHidden = true
        glyphs.isHidden = next == nil
        guard let next else {
            stage.text = nil
            accessibilityLabel = nil
            return
        }
        let info = next.phase.presentation
        stage.textColor = .secondaryLabel
        stage.adjustsFontSizeToFitWidth = next.phase.terminal
        if next.phase.terminal {
            let duration = Self.duration(next.elapsedSeconds(at: next.latest))
            stage.text = String(localized: "\(info.title), took \(duration)")
            accessibilityTraits = .staticText
        } else {
            stage.text = info.title
            accessibilityTraits = [.staticText, .updatesFrequently]
            clock.isHidden = false
            resumeClock()
        }
        accessibilityLabel = stage.text
        setNeedsLayout()
    }

    /// 总时长不折成时刻；整分钟也显示两位秒数。
    @objc dynamic private static func duration(_ seconds: Int) -> String {
        if seconds < 60 {
            return String(localized: "\(String(seconds)) s")
        }
        let rest = String(format: "%02d", seconds % 60)
        if seconds < 3600 {
            return String(localized: "\(String(seconds / 60)) min \(rest) s")
        }
        let minutes = String(format: "%02d", seconds / 60 % 60)
        return String(localized: "\(String(seconds / 3600)) h \(minutes) min \(rest) s")
    }

    @objc dynamic func suspendEffects() {
        parcel.layer.removeAnimation(forKey: "factory")
        lastTick = nil
        motionAllowed = false
        glyphs.stop()
        crown.layer.removeAnimation(forKey: "hundred")
        stopTurnCelebration()
    }

    @objc dynamic private func pauseClock() {
        ticker?.cancel()
        ticker = nil
        suspendEffects()
    }

    @objc dynamic private func resumeClock() {
        guard snapshot?.phase.terminal == false, window != nil, UIApplication.shared.applicationState == .active,
              ForegroundBackground.currentBridgeVisibility != false else { return }
        ticker?.cancel()
        tick()
    }

    @objc dynamic private func tick() {
        guard let value = snapshot, !value.phase.terminal, window != nil else { return }
        guard ForegroundBackground.currentBridgeVisibility != false else { pauseClock(); return }
        let now = Date()
        let seconds = value.elapsedSeconds(at: now)
        let time = seconds < 3600
            ? String(format: "%02d:%02d", seconds / 60, seconds % 60)
            : String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        let quiet = value.quietSeconds(at: now)
        let changed = (quietSeconds == nil) != (quiet == nil)
        let resize = quietSeconds != quiet || clock.text?.count != time.count
        quietSeconds = quiet
        if changed { stage.textColor = quiet == nil ? .secondaryLabel : .systemOrange }
        updateMotion()
        if motionAllowed, let lastTick, let beat = value.idleBeat(from: lastTick, to: now) {
            glyphs.playIdle(beat)
        }
        lastTick = motionAllowed ? now : nil
        clock.text = time
        accessibilityValue = quiet.map { String(localized: "No progress for \($0) s") + " · " + time } ?? time
        if resize { setNeedsLayout() }
        ticker = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            self?.tick()
        }
    }

    @objc dynamic private func updateMotion() {
        if !ChatMotion.allows(.factory) { parcel.layer.removeAnimation(forKey: "factory") }
        let permitted = window != nil && allowsEffects?() == true && ChatMotion.allows(.tools)
        let now = Date()
        let expressive = snapshot.flatMap {
            TaskWaitingMood.resolve($0.phase, since: $0.waitingSince ?? $0.latest, now: now)
        } != nil
        let enabled = snapshot?.phase.terminal == false && permitted
            && (expressive || (snapshot?.phase != .offline && quietSeconds == nil))
        let repaint = snapshot.map { glyphs.moodChanged($0, now: now) } ?? false
        guard motionAllowed != enabled || (enabled && (glyphs.needsStyleRefresh || repaint)) else {
            if !permitted { glyphs.stop() }
            return
        }
        motionAllowed = enabled
        if !enabled { glyphs.stop() }
        setNeedsLayout()
    }
}

extension ChatTaskProgress.Phase {
    @MainActor var presentation: (title: String, symbol: String, color: UIColor) {
        switch self {
        case .working: return (String(localized: "Working"), "ellipsis.circle", .systemBlue)
        case .sending: return (String(localized: "Sending…"), "paperplane", .systemBlue)
        case .queued: return (String(localized: "Waiting to Send"), "clock", .systemBlue)
        case .waiting: return (String(localized: "Waiting for a response from the model…"), "ellipsis.bubble", .systemBlue)
        case .thinking: return (String(localized: "Thinking…"), "brain.head.profile", .systemIndigo)
        case .replying: return (String(localized: "Replying…"), "text.bubble", .systemBlue)
        case .preparingTool: return (String(localized: "Preparing tool…"), "wrench.and.screwdriver", .systemPurple)
        case let .tool(name):
            let title = ChatTranscript.toolTitle(name, values: nil).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let text = title.isEmpty ? String(localized: "Executing tool…") : String(localized: "In progress: \(title)")
            return (text, ToolSymbol.name(for: name), .systemPurple)
        case let .parallel(count): return (String(localized: "Executing \(count) tools…"), "square.stack.3d.up", .systemPurple)
        case .next: return (String(localized: "Waiting for Next Step…"), "ellipsis.circle", .systemBlue)
        case .error: return (String(localized: "Error"), "exclamationmark.triangle", .systemOrange)
        case .approval: return (String(localized: "Waiting for Approval"), "hand.raised", .systemOrange)
        case .rootApproval: return (String(localized: "Root Approval Required"), "lock.shield", .systemOrange)
        case .question: return (String(localized: "Answer Needed"), "questionmark.bubble", .systemOrange)
        case .submitting: return (String(localized: "Submitting…"), "paperplane", .systemBlue)
        case .offline: return (String(localized: "Waiting for Network…"), "wifi.exclamationmark", .systemOrange)
        case .reconnecting: return (String(localized: "Reconnecting…"), "arrow.triangle.2.circlepath", .systemOrange)
        case .retrying: return (String(localized: "Retrying…"), "arrow.clockwise", .systemOrange)
        case .switching: return (String(localized: "Switching models…"), "arrow.left.arrow.right", .systemBlue)
        case .compacting: return (String(localized: "Compacting Chat"), "rectangle.compress.vertical", .systemIndigo)
        case .stopping: return (String(localized: "Stopping…"), "stop.circle", .systemOrange)
        case .completed: return (String(localized: "Completed"), "checkmark.circle.fill", .systemGreen)
        case .compacted: return (String(localized: "Compacted"), "checkmark.circle.fill", .systemGreen)
        case .unnecessary: return (String(localized: "Nothing to Compact"), "info.circle", .secondaryLabel)
        case .stopped: return (String(localized: "Stopped"), "stop.circle", .secondaryLabel)
        case .failed: return (String(localized: "Failed"), "xmark.circle.fill", .systemRed)
        case .sendFailed: return (String(localized: "Unable to Send Message"), "exclamationmark.circle.fill", .systemRed)
        case .interrupted: return (String(localized: "Interrupted"), "exclamationmark.circle", .systemOrange)
        }
    }
}
