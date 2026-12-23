import UIKit

/// 独立于可折叠面板，只有显隐变化会请求输入栏重新计算高度。
final class ComposerTaskBar: UIControl {
    static let height: CGFloat = 20
    private let icon = UIImageView()
    private let stage = UILabel()
    private let clock = UILabel()
    private var snapshot: ChatTaskDisplay.Snapshot?
    private var ticker: Task<Void, Never>?
    @objc dynamic private var caption = ""
    @objc dynamic private var warning = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        isAccessibilityElement = true
        accessibilityTraits = [.button, .updatesFrequently]
        accessibilityHint = String(localized: "Details")
        icon.contentMode = .scaleAspectFit
        icon.preferredSymbolConfiguration = .init(pointSize: 12, weight: .medium)
        stage.font = .systemFont(ofSize: 12, weight: .medium)
        stage.textColor = .secondaryLabel
        stage.lineBreakMode = .byTruncatingTail
        clock.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        clock.textColor = .secondaryLabel
        for view in [icon as UIView, stage, clock] {
            view.isUserInteractionEnabled = false
            addSubview(view)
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
        let width = max(0, bounds.width - 16)
        let durationWidth = min(width, 66)
        let leading = CGFloat(8)
        let trailing = leading + width
        icon.frame = CGRect(x: rtl ? trailing - 15 : leading, y: 2, width: 15, height: 16)
        clock.textAlignment = rtl ? .left : .right
        clock.frame = CGRect(x: rtl ? leading : trailing - durationWidth, y: 0, width: durationWidth, height: bounds.height)
        stage.frame = CGRect(x: rtl ? clock.frame.maxX + 5 : icon.frame.maxX + 5, y: 0,
                             width: max(0, width - durationWidth - 25), height: bounds.height)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { pause() } else { resume() }
    }

    func show(_ next: ChatTaskDisplay.Snapshot?) {
        guard snapshot != next else { return }
        let previous = snapshot
        snapshot = next
        if isHidden != (next == nil) {
            isHidden = next == nil
            superview?.setNeedsLayout()
        }
        guard let next else {
            pause()
            stage.text = nil
            clock.text = nil
            accessibilityLabel = nil
            accessibilityValue = nil
            return
        }
        // 同一阶段的流式片段只更新最近活动时间，不能重启计时器或动效。
        if previous?.phase != next.phase {
            let info = next.phase.presentation
            caption = info.title
            icon.image = UIImage(systemName: info.symbol) ?? UIImage(systemName: "ellipsis.circle")
            icon.tintColor = info.color
        }
        if previous?.phase != next.phase || previous?.started != next.started || warning || previous?.expires != next.expires {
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
        let text = quiet.map { String(localized: "No progress for \($0) s") + " · " + caption } ?? caption
        if warning != (quiet != nil) {
            warning = quiet != nil
            updateMotion()
        }
        if stage.text != text {
            stage.text = text
            stage.textColor = warning ? .systemOrange : .secondaryLabel
            accessibilityLabel = text
        }
        clock.text = time
        accessibilityValue = time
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
              !warning, window != nil, UIApplication.shared.applicationState == .active,
              !UIAccessibility.isReduceMotionEnabled else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.42
        pulse.duration = 0.8
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        icon.layer.add(pulse, forKey: "taskPulse")
    }

    @objc dynamic var details: String {
        [stage.text, clock.text].compactMap { $0 }.joined(separator: " · ")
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
