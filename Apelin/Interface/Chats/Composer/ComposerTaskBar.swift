import UIKit

/// 独立于可折叠面板，只有显隐变化会请求输入栏重新计算高度。
final class ComposerTaskBar: UIView {
    static let height: CGFloat = 20
    let card = UIControl()
    private let icon = UIImageView()
    private let stage = UILabel()
    private let idle = UILabel()
    private let clock = UILabel()
    private var snapshot: ChatTaskDisplay.Snapshot?
    private var ticker: Task<Void, Never>?
    private var quietSeconds: Int?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        card.layer.cornerRadius = 8
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.isAccessibilityElement = true
        card.isUserInteractionEnabled = false
        card.accessibilityTraits = [.staticText, .updatesFrequently]
        addSubview(card)
        icon.contentMode = .scaleAspectFit
        icon.preferredSymbolConfiguration = .init(pointSize: 11, weight: .medium)
        stage.font = .systemFont(ofSize: 12, weight: .medium)
        stage.textColor = .label
        stage.lineBreakMode = .byTruncatingTail
        clock.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        clock.textColor = .secondaryLabel
        idle.font = clock.font
        idle.textColor = .systemOrange
        for view in [icon as UIView, stage, idle, clock] {
            view.isUserInteractionEnabled = false
            card.addSubview(view)
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(resume), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(pause), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(updateMotion), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let inset: CGFloat = 6
        let iconWidth: CGFloat = 14
        let textStart = inset + iconWidth + 4
        let room = max(0, bounds.width - textStart - inset)
        let clockWidth = min(room, ceil(clock.intrinsicContentSize.width))
        let available = max(0, room - clockWidth - 8)
        let titleWidth = ceil(stage.intrinsicContentSize.width) + 1
        // 文字从行首开始，不随秒数左右移动。空间不足时先缩短提醒，再截断超长工具名。
        var idleWidth: CGFloat = 0
        if let quietSeconds {
            let full = String(localized: "No progress for \(quietSeconds) s")
            idle.text = "· " + full
            idleWidth = ceil(idle.intrinsicContentSize.width) + 1
            if titleWidth + 5 + idleWidth > available {
                idle.text = "· " + Duration.seconds(quietSeconds).formatted(.units(allowed: [.seconds], width: .narrow))
                idleWidth = ceil(idle.intrinsicContentSize.width) + 1
                // 至少留出十个全角字的空间，连简写也放不下时只保留提醒颜色和完整朗读。
                let reserved = min(titleWidth, stage.font.pointSize * 10)
                if reserved + 5 + idleWidth > available { idleWidth = 0 }
            }
        }
        idle.isHidden = idleWidth == 0
        let reminder = idleWidth > 0 ? idleWidth + 5 : 0
        let stageWidth = min(titleWidth, max(0, available - reminder))
        let clockStart = textStart + stageWidth + reminder + 8
        let width = min(bounds.width, clockStart + clockWidth + inset)
        card.frame = CGRect(x: rtl ? bounds.width - width : 0, y: 0, width: width, height: bounds.height)
        func box(_ x: CGFloat, _ length: CGFloat) -> CGRect {
            CGRect(x: rtl ? width - x - length : x, y: 0, width: length, height: bounds.height)
        }
        icon.frame = box(inset, iconWidth)
        stage.frame = box(textStart, stageWidth)
        idle.frame = box(textStart + stageWidth + 5, idleWidth)
        clock.frame = box(clockStart, clockWidth)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { pause() } else { resume() }
    }

    func show(_ next: ChatTaskDisplay.Snapshot?, hasDetails: Bool = false) {
        // 可查看的记录可能与上次刷新状态相同，先同步点击和朗读语义再比较快照。
        let actionable = next != nil && hasDetails
        if card.isUserInteractionEnabled != actionable {
            card.isUserInteractionEnabled = actionable
            card.accessibilityTraits = actionable ? [.button, .updatesFrequently] : [.staticText, .updatesFrequently]
            card.accessibilityHint = actionable ? String(localized: "Details") : nil
        }
        guard snapshot != next else { return }
        let previous = snapshot
        snapshot = next
        if isHidden != (next == nil) {
            isHidden = next == nil
            superview?.setNeedsLayout()
        }
        guard let next else {
            pause()
            quietSeconds = nil
            stage.text = nil
            idle.text = nil
            clock.text = nil
            card.accessibilityLabel = nil
            card.accessibilityValue = nil
            return
        }
        // 同一阶段的流式片段只更新最近活动时间，不能重启计时器或动效。
        if previous?.phase != next.phase {
            quietSeconds = nil
            let info = next.phase.presentation
            stage.text = info.title
            card.accessibilityLabel = info.title
            icon.image = UIImage(systemName: info.symbol) ?? UIImage(systemName: "ellipsis.circle")
            icon.tintColor = info.color
            card.backgroundColor = info.color.withAlphaComponent(0.10)
            setNeedsLayout()
        }
        if previous?.phase != next.phase || previous?.started != next.started || quietSeconds != nil || previous?.expires != next.expires {
            resume()
        }
    }

    @objc dynamic private func pause() {
        ticker?.cancel()
        ticker = nil
        icon.layer.removeAnimation(forKey: "taskPulse")
    }

    @objc dynamic private func resume() {
        pause()
        guard window != nil, snapshot != nil, UIApplication.shared.applicationState == .active else { return }
        tick()
        updateMotion()
    }

    @objc dynamic private func tick() {
        guard let value = snapshot else { return }
        let now = Date()
        if let expires = value.expires, expires <= now {
            show(nil)
            return
        }
        let interval = (value.phase.terminal ? value.latest : now).timeIntervalSince(value.started)
        let seconds = interval.isFinite ? Int(max(0, min(86_399_999, interval))) : 0
        let time = seconds < 3600
            ? String(format: "%02d:%02d", seconds / 60, seconds % 60)
            : String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        let quiet = value.quietSeconds(at: now)
        let changed = (quietSeconds == nil) != (quiet == nil)
        let resize = quietSeconds != quiet || clock.text?.count != time.count
        quietSeconds = quiet
        if changed {
            let tint: UIColor = quiet == nil ? value.phase.presentation.color : .systemOrange
            icon.tintColor = tint
            card.backgroundColor = tint.withAlphaComponent(0.10)
            updateMotion()
        }
        clock.text = time
        card.accessibilityValue = quiet.map { String(localized: "No progress for \($0) s") + " · " + time } ?? time
        if resize { setNeedsLayout() }
        let delay = value.expires.map { max(0.01, $0.timeIntervalSince(now)) } ?? 1
        ticker = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(min(2, delay) * 1_000_000_000)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.tick()
        }
    }

    @objc dynamic private func updateMotion() {
        icon.layer.removeAnimation(forKey: "taskPulse")
        guard let phase = snapshot?.phase, !phase.terminal, !phase.needsInput, phase != .offline,
              quietSeconds == nil, window != nil, UIApplication.shared.applicationState == .active,
              !UIAccessibility.isReduceMotionEnabled else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.42
        pulse.duration = 0.8
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        icon.layer.add(pulse, forKey: "taskPulse")
    }
}

private extension ChatTaskProgress.Phase {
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
