import UIKit

/// The line under a message: under the reader's, when it was sent, Copy,
/// Checkpoint & Rewind and More; under a turn's last reply, what the turn
/// cost (tokens in and out, the share read from the provider's cache behind
/// a stack of layers, the time it took behind a clock), Copy and More, as aimini's
/// message footer has it. The reply of a turn still running has neither
/// Copy nor More until it ends.
///
/// Laid out left to right and mirrored right to left, item by item, as the
/// bubble above it is. Each label and button is an element of its own; an
/// icon is drawn only, its label saying what it stands for.
final class MessageFooterView: UIView {
    static let buttonSize: CGFloat = 28
    private static let labelSpacing: CGFloat = 8
    private static let iconSpacing: CGFloat = 2
    private static let buttonSpacing: CGFloat = 8

    /// The line's height, the same for every message.
    static var height: CGFloat {
        max(buttonSize, ceil(font.lineHeight) + 6)
    }

    private static var font: UIFont {
        .preferredFont(forTextStyle: .caption1)
    }

    var onCopy: (() -> Void)?
    var onRewind: (() -> Void)?
    var onMore: (() -> Void)?
    @objc dynamic var onTimeline: (() -> Void)?
    private let hold = UILongPressGestureRecognizer()
    private let flip = UITapGestureRecognizer()
    private let faces = UIView()
    private let front = UIView()
    private let back = UILabel()
    private var resetFace: DispatchWorkItem?
    private var statsShown: ChatTurnStats?
    private var fullDetails = ""
    private var compactDetails = NSAttributedString(string: "")

    private let timeLabel = UILabel()
    private let tokensLabel = UILabel()
    private let cacheIcon = MessageFooterView.icon("square.stack.3d.up")
    private let cacheLabel = UILabel()
    private let durationIcon = MessageFooterView.icon("clock")
    private let durationLabel = UILabel()
    private let rateIcon = MessageFooterView.icon("speedometer")
    private let rateLabel = UILabel()
    private let copyButton = HitExpandedButton(type: .system)
    private let rewindButton = HitExpandedButton(type: .system)
    private let moreButton = HitExpandedButton(type: .system)
    private var copiedMessage: UUID?
    private var shownMessage: UUID?
    private var copyReset: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(faces)
        faces.addSubview(front)
        faces.addSubview(back)
        back.isHidden = true
        back.font = Self.font
        back.textColor = .secondaryLabel
        back.adjustsFontSizeToFitWidth = true
        back.minimumScaleFactor = 0.65
        back.accessibilityTraits = .button
        back.accessibilityLabel = String(localized: "Turn Statistics")
        flip.addTarget(self, action: #selector(flipNumbers))
        faces.addGestureRecognizer(flip)
        for label in [timeLabel, tokensLabel, cacheLabel, durationLabel, rateLabel] {
            label.font = Self.font
            label.adjustsFontForContentSizeCategory = true
            label.textColor = .secondaryLabel
            label.isHidden = true
            front.addSubview(label)
        }
        for icon in [cacheIcon, durationIcon, rateIcon] {
            icon.isHidden = true
            front.addSubview(icon)
        }
        hold.addTarget(self, action: #selector(showJourney))
        hold.isEnabled = false
        addGestureRecognizer(hold)
        flip.require(toFail: hold)
        Self.style(copyButton, symbol: "doc.on.doc")
        copyButton.accessibilityLabel = String(localized: "Copy")
        copyButton.addAction(UIAction { [weak self] _ in self?.onCopy?() }, for: .touchUpInside)
        Self.style(rewindButton, symbol: "arrow.uturn.backward")
        rewindButton.accessibilityLabel = String(localized: "Checkpoint & Rewind")
        rewindButton.addAction(UIAction { [weak self] _ in self?.onRewind?() }, for: .touchUpInside)
        Self.style(moreButton, symbol: "ellipsis")
        moreButton.accessibilityLabel = String(localized: "More")
        moreButton.addAction(UIAction { [weak self] _ in self?.onMore?() }, for: .touchUpInside)
        for button in [copyButton, rewindButton, moreButton] {
            button.isHidden = true
            addSubview(button)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    private static func style(_ button: UIButton, symbol: String) {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: symbol)
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            textStyle: .caption1,
            scale: .medium,
        )
        configuration.baseForegroundColor = .secondaryLabel
        configuration.contentInsets = .zero
        button.configuration = configuration
    }

    /// A symbol drawn before a figure, in the figures' colour and at their
    /// size. Not an element: the figure's label names what it is.
    private static func icon(_ symbol: String) -> UIImageView {
        let view = UIImageView(image: UIImage(systemName: symbol))
        view.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption1, scale: .small)
        view.adjustsImageSizeForAccessibilityContentSizeCategory = true
        view.tintColor = .secondaryLabel
        view.contentMode = .center
        view.isAccessibilityElement = false
        return view
    }

    /// Whether `message` has a line under it at all.
    static func shows(_ message: ChatMessage) -> Bool {
        switch message.role {
        case .user:
            !message.isQueued && message.sentAt != nil
        case .assistant:
            message.isReply && (message.offersActions || message.turnStats != nil)
        default:
            false
        }
    }

    func show(_ message: ChatMessage) {
        if shownMessage != message.id {
            resetNumbers()
            shownMessage = message.id
            copiedMessage = nil
            copyReset?.cancel()
        }
        let user = message.role == .user
        let hasText = !message.text.isEmpty
        if user, let sent = message.sentAt {
            let time = Calendar.current.isDateInToday(sent)
                ? sent.formatted(date: .omitted, time: .shortened)
                : sent.formatted(date: .abbreviated, time: .shortened)
            timeLabel.text = time
            timeLabel.accessibilityLabel = String(localized: "Sent at \(time)")
        }
        timeLabel.isHidden = !user || message.sentAt == nil

        let stats = user ? nil : message.turnStats
        if let stats, stats.hasTokens {
            let input = stats.promptTokens.formatted(.number.notation(.compactName))
            let output = stats.outputTokens.formatted(.number.notation(.compactName))
            tokensLabel.text = "↑\(input) ↓\(output)"
            let inputCount = stats.promptTokens.formatted()
            let outputCount = stats.outputTokens.formatted()
            tokensLabel.accessibilityLabel = String(localized: "\(inputCount) input tokens, \(outputCount) output tokens")
        }
        tokensLabel.isHidden = stats?.hasTokens != true
        if let rate = stats?.cacheHitRate {
            let percent = rate.formatted(.percent.precision(.fractionLength(0)))
            cacheLabel.text = percent
            cacheLabel.accessibilityLabel = String(localized: "\(percent) of input read from the cache")
        }
        cacheLabel.isHidden = stats?.cacheHitRate == nil
        cacheIcon.isHidden = cacheLabel.isHidden
        if let seconds = stats?.seconds {
            durationLabel.text = Self.duration(seconds)
            let spoken = Self.spokenDuration(seconds) ?? Self.duration(seconds)
            durationLabel.accessibilityLabel = String(localized: "Took \(spoken)")
        }
        durationLabel.isHidden = stats?.seconds == nil
        durationIcon.isHidden = durationLabel.isHidden
        hold.isEnabled = !durationLabel.isHidden && stats?.timeline != nil
        if let rate = stats?.tokensPerSecond {
            let value = Self.rate(rate)
            rateLabel.text = String(localized: "\(value) t/s")
            rateLabel.accessibilityLabel = String(localized: "\(value) tokens per second")
        } else {
            rateLabel.text = nil
            rateLabel.accessibilityLabel = nil
        }
        rateLabel.isHidden = stats?.tokensPerSecond == nil
        rateIcon.isHidden = rateLabel.isHidden

        if statsShown != stats {
            resetNumbers()
            statsShown = stats
            if let stats { configureDetails(stats) }
        }
        faces.isUserInteractionEnabled = stats != nil
        let acts = user ? message.turnMessageID != nil : message.offersActions
        copyButton.isHidden = !(hasText && (user || message.offersActions))
        rewindButton.isHidden = !(user && message.turnMessageID != nil)
        moreButton.isHidden = !acts
        showCopyState(copiedMessage == message.id)
        setNeedsLayout()
    }

    /// Copy said Copied for a moment: the tick, and its name with it.
    func showCopied() {
        copiedMessage = shownMessage
        showCopyState(true)
        copyReset?.cancel()
        let reset = DispatchWorkItem { [weak self] in
            self?.copiedMessage = nil
            self?.showCopyState(false)
        }
        copyReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: reset)
    }

    private func showCopyState(_ copied: Bool) {
        copyButton.configuration?.image = UIImage(systemName: copied ? "checkmark" : "doc.on.doc")
        copyButton.accessibilityLabel = copied ? String(localized: "Copied") : String(localized: "Copy")
    }

    private func configureDetails(_ stats: ChatTurnStats) {
        let hasUsage = stats.usageReports > 0 || stats.hasTokens
        let fields: [(String, String, Int?)] = [
            (String(localized: "Cache Read"), "tray.and.arrow.down", hasUsage ? stats.cacheReadTokens : nil),
            (String(localized: "Cache Write"), "tray.and.arrow.up", hasUsage ? stats.cacheWriteTokens : nil),
            (String(localized: "Tools"), "hammer", stats.toolCalls),
            (String(localized: "Model Requests"), "bubble.left", stats.modelStarts > 0 ? stats.modelStarts : nil),
        ]
        let text = NSMutableAttributedString(string: "")
        var details: [String] = []
        var spoken: [String] = []
        for (title, symbol, count) in fields {
            let amount = count?.formatted(.number.notation(.compactName)) ?? "—"
            details.append("\(title) \(amount)")
            spoken.append(title + " " + (count?.formatted() ?? "—"))
            if text.length > 0 { text.append(NSAttributedString(string: "  ")) }
            let attachment = NSTextAttachment()
            attachment.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11))?.withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal)
            text.append(NSAttributedString(attachment: attachment))
            text.append(NSAttributedString(string: " " + amount))
        }
        compactDetails = text
        fullDetails = details.joined(separator: "  ")
        back.accessibilityValue = spoken.joined(separator: ", ")
        durationLabel.accessibilityCustomActions = hold.isEnabled ? [
            UIAccessibilityCustomAction(name: String(localized: "Turn Timeline")) { [weak self] _ in
                self?.onTimeline?()
                return true
            },
        ] : nil
        let action = UIAccessibilityCustomAction(name: String(localized: "Turn Statistics")) { [weak self] _ in
            self?.flipNumbers()
            return true
        }
        if !tokensLabel.isHidden { tokensLabel.accessibilityCustomActions = [action] }
        else { durationLabel.accessibilityCustomActions = (durationLabel.accessibilityCustomActions ?? []) + [action] }
        back.accessibilityCustomActions = [UIAccessibilityCustomAction(name: String(localized: "Summary")) { [weak self] _ in
            self?.flipNumbers()
            return true
        }]
    }

    /// 只动数字和配套符号，保留正反面容器的缩放以及按钮命中区域。
    @objc dynamic func celebrateReply(_ id: UUID) {
        guard shownMessage == id, statsShown != nil, !front.isHidden, window != nil,
              !UIAccessibility.isReduceMotionEnabled else { return }
        let groups: [[UIView]] = [[tokensLabel], [rateIcon, rateLabel], [cacheIcon, cacheLabel], [durationIcon, durationLabel]]
        var delay = 0.08
        for views in groups where views.contains(where: { !$0.isHidden }) {
            for view in views where !view.isHidden {
                let rise = CAKeyframeAnimation(keyPath: "transform.translation.y")
                rise.values = [3.5, -0.9, 0]
                rise.keyTimes = [0, 0.66, 1]
                rise.duration = 0.26
                let appear = CABasicAnimation(keyPath: "opacity")
                appear.duration = 0.21
                appear.fromValue = 0.38
                appear.toValue = 1
                let group = CAAnimationGroup()
                group.duration = 0.26
                group.animations = [rise, appear]
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)
                group.fillMode = .backwards
                group.beginTime = view.layer.convertTime(CACurrentMediaTime(), from: nil) + delay
                view.layer.add(group, forKey: "replyFinish")
            }
            delay += 0.045
        }
    }

    @objc dynamic func stopReplyCelebration() {
        for view in front.subviews { view.layer.removeAnimation(forKey: "replyFinish") }
    }

    @objc dynamic private func flipNumbers() {
        guard statsShown != nil, window != nil, UIApplication.shared.applicationState == .active else { return }
        stopReplyCelebration()
        resetFace?.cancel()
        resetFace = nil
        let opening = back.isHidden
        let center = NotificationCenter.default
        if opening {
            center.addObserver(self, selector: #selector(restoreSummary), name: UIApplication.willResignActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(restoreSummary), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        } else {
            stopWatchingFace()
        }
        let change = { [self] in
            front.isHidden = opening
            back.isHidden = !opening
        }
        if UIAccessibility.isReduceMotionEnabled {
            change()
        } else {
            let style: UIView.AnimationOptions = opening ? .transitionFlipFromTop : .transitionFlipFromBottom
            UIView.transition(with: faces, duration: 0.28, options: [style, .beginFromCurrentState], animations: change)
        }
        guard opening, !UIAccessibility.isVoiceOverRunning else { return }
        let reset = DispatchWorkItem { [weak self] in
            guard let self, !self.back.isHidden, !UIAccessibility.isVoiceOverRunning else { return }
            self.flipNumbers()
        }
        resetFace = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: reset)
    }

    private func stopWatchingFace() {
        let center = NotificationCenter.default
        center.removeObserver(self, name: UIApplication.willResignActiveNotification, object: nil)
        center.removeObserver(self, name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }

    @objc dynamic private func restoreSummary() {
        stopReplyCelebration()
        if !back.isHidden || resetFace != nil { stopWatchingFace() }
        resetFace?.cancel()
        resetFace = nil
        faces.layer.removeAllAnimations()
        front.isHidden = false
        back.isHidden = true
    }

    @objc dynamic private func resetNumbers() {
        restoreSummary()
        tokensLabel.accessibilityCustomActions = nil
        durationLabel.accessibilityCustomActions = nil
        statsShown = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { restoreSummary() }
    }

    func reset() {
        resetNumbers()
        copyReset?.cancel()
        copyReset = nil
        copiedMessage = nil
        shownMessage = nil
        onCopy = nil
        onRewind = nil
        onMore = nil
        onTimeline = nil
        hold.isEnabled = false
    }

    @objc dynamic private func showJourney() {
        if hold.state == .began { onTimeline?() }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === hold {
            let point = gestureRecognizer.location(in: front)
            let area = durationIcon.frame.union(durationLabel.frame).insetBy(dx: -4, dy: -10)
            return !front.isHidden && !durationLabel.isHidden && area.contains(point)
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    /// aimini's `formatTaskDuration`: "12s" under a minute, "2:05" under an
    /// hour, "1:02:05" beyond, never under a second.
    private static func duration(_ seconds: Int) -> String {
        let total = max(1, seconds)
        let hours = total / 3600
        let minutes = total % 3600 / 60
        let rest = total % 60
        if hours > 0 {
            return String(format: "%ld:%02ld:%02ld", hours, minutes, rest)
        }
        if minutes > 0 {
            return String(format: "%ld:%02ld", minutes, rest)
        }
        return "\(rest)s"
    }

    private static func rate(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)))
    }

    /// The same time as VoiceOver says it, "2 minutes, 5 seconds", in the
    /// reader's language: "2:05" read aloud is a time of day.
    private static func spokenDuration(_ seconds: Int) -> String? {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.zeroFormattingBehavior = .dropAll
        return formatter.string(from: TimeInterval(max(1, seconds)))
    }

    /// The items shown, in reading order.
    private var items: [UIView] {
        [
            timeLabel, tokensLabel, rateIcon, rateLabel, cacheIcon, cacheLabel, durationIcon, durationLabel,
            copyButton, rewindButton, moreButton,
        ].filter { !$0.isHidden }
    }

    private func width(of views: [UIView]) -> CGFloat {
        var width: CGFloat = 0
        var previous: UIView?
        for item in views {
            if let previous { width += spacing(between: previous, and: item) }
            width += size(of: item).width
            previous = item
        }
        return ceil(width)
    }

    /// 给背面预留紧凑宽度，翻面时不移动复制与更多按钮。
    var contentWidth: CGFloat {
        let visible = items
        let buttons = visible.filter { $0 is UIButton }
        let numbers = visible.filter { !($0 is UIButton) }
        let frontWidth = width(of: numbers)
        let desired = statsShown == nil ? frontWidth : max(frontWidth, 212)
        return desired + (desired > 0 && !buttons.isEmpty ? Self.labelSpacing : 0) + width(of: buttons)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let visible = items
        let buttons = visible.filter { $0 is UIButton }
        let numbers = visible.filter { !($0 is UIButton) }
        let controls = width(of: buttons)
        let available = max(0, bounds.width - controls - (buttons.isEmpty ? 0 : Self.labelSpacing))
        faces.frame = directionalFrame(CGRect(x: 0, y: 0, width: available, height: bounds.height))
        let natural = max(available, width(of: numbers), 1)
        front.bounds = CGRect(x: 0, y: 0, width: natural, height: bounds.height)
        front.center = CGPoint(x: faces.bounds.midX, y: faces.bounds.midY)
        let scale = min(1, available / natural)
        front.transform = CGAffineTransform(scaleX: scale, y: scale)
        back.frame = faces.bounds
        if statsShown != nil {
            let fullWidth = (fullDetails as NSString).size(withAttributes: [.font: Self.font]).width
            if fullWidth * 0.8 <= available { back.text = fullDetails }
            else { back.attributedText = compactDetails }
        }
        func place(_ views: [UIView], in container: UIView, start: CGFloat) {
            var x = start
            var previous: UIView?
            for item in views {
                if let previous { x += spacing(between: previous, and: item) }
                let size = size(of: item)
                item.frame = container.directionalFrame(CGRect(x: x, y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height))
                x += size.width
                previous = item
            }
        }
        place(numbers, in: front, start: 0)
        place(buttons, in: self, start: max(0, bounds.width - controls))
    }

    private func size(of item: UIView) -> CGSize {
        if item is UIButton {
            return CGSize(width: Self.buttonSize, height: Self.buttonSize)
        }
        if item is UIImageView {
            let fitted = item.intrinsicContentSize
            return CGSize(width: ceil(max(0, fitted.width)), height: ceil(max(0, fitted.height)))
        }
        let fitted = item.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: bounds.height))
        return CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
    }

    private func spacing(between first: UIView, and second: UIView) -> CGFloat {
        if first is UIImageView {
            return Self.iconSpacing
        }
        return first is UIButton && second is UIButton ? Self.buttonSpacing : Self.labelSpacing
    }
}
