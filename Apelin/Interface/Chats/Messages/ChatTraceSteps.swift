import os
import SnapKit
import UIKit

/// 转录中展开的思考和工具步骤；每一步独立测高，不再拟合整叠视图。
@MainActor
final class ChatTraceSteps: UIView {
    @objc dynamic var onExpansionChange: (() -> Void)?
    @objc dynamic var onThoughtScrollChange: ((ChatThoughtRow) -> Void)?

    private let stack = UIStackView()
    var hasSteps: Bool { !order.isEmpty }
    private var order: [UUID] = []
    private var views: [UUID: UIView] = [:]
    private var shown: [UUID: ChatMessageShape] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        stack.axis = .vertical
        stack.spacing = Self.spacing
        stack.translatesAutoresizingMaskIntoConstraints = true
        addSubview(stack)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func show(_ summary: ChatMessage) {
        let steps = Self.drawn(summary).map { Self.paced($0) }
        let nextOrder = steps.map(\.id)
        if nextOrder != order {
            reconcile(with: steps, order: nextOrder)
        }
        for (index, step) in steps.enumerated() {
            let shape = ChatMessageShape(step)
            // 占位步骤替换为真实内容时可能保留 ID，但不能沿用另一种行视图。
            let isThought: Bool
            if case .thinking = step.role {
                isThought = true
            } else {
                isThought = false
            }
            if let view = views[step.id], (view is ChatThoughtRow) != isThought {
                stack.removeArrangedSubview(view)
                view.removeFromSuperview()
                let replacement = makeView(for: step)
                stack.insertArrangedSubview(replacement, at: index)
                views[step.id] = replacement
            }
            if shown[step.id] != shape {
                if let row = views[step.id] as? ChatToolCallRow {
                    row.show(step)
                } else if let row = views[step.id] as? ChatThoughtRow {
                    row.show(step)
                }
                shown[step.id] = shape
            }
            if let row = views[step.id] as? ChatToolCallRow {
                row.applyExpansion()
            } else if let row = views[step.id] as? ChatThoughtRow {
                row.applyExpansion()
            }
        }
    }

    private func reconcile(with steps: [ChatMessage], order nextOrder: [UUID]) {
        // 常见流式变化只是尾部追加，不卸载仍在拖动或减速中的旧面板。
        let edits = nextOrder.difference(from: order).inferringMoves()
        for edit in edits.removals {
            guard case let .remove(_, id, movedTo) = edit, let view = views[id] else { continue }
            stack.removeArrangedSubview(view)
            if movedTo == nil {
                view.removeFromSuperview()
                views[id] = nil
                shown[id] = nil
            }
        }
        for edit in edits.insertions {
            guard case let .insert(index, id, _) = edit else { continue }
            let view = views[id] ?? makeView(for: steps[index])
            stack.insertArrangedSubview(view, at: index)
            views[id] = view
        }
        order = nextOrder
    }

    private func makeView(for step: ChatMessage) -> UIView {
        shown[step.id] = ChatMessageShape(step)
        if case .thinking = step.role {
            let row = ChatThoughtRow(step: step)
            row.onToggle = { [weak self] in self?.onExpansionChange?() }
            row.onScrollFollowingChanged = { [weak self] thought in self?.onThoughtScrollChange?(thought) }
            return row
        }
        let row = ChatToolCallRow(step: step)
        row.onToggle = { [weak self] in self?.onExpansionChange?() }
        return row
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        stack.frame = bounds
    }

    static func height(for summary: ChatMessage, width: CGFloat) -> CGFloat {
        let started: CFTimeInterval? = latestScrollMetrics == nil ? nil : CACurrentMediaTime()
        guard width > 1 else {
            if let started { recordHeightPass(steps: 0, elapsed: (CACurrentMediaTime() - started) * 1000) }
            return 0
        }
        let steps = drawn(summary).map { paced($0) }
        guard !steps.isEmpty else {
            if let started { recordHeightPass(steps: 0, elapsed: (CACurrentMediaTime() - started) * 1000) }
            return 0
        }
        var total: CGFloat = 0
        for (index, step) in steps.enumerated() {
            if index > 0 { total += spacing }
            total += measuredHeight(of: step, width: width)
        }
        if let started { recordHeightPass(steps: steps.count, elapsed: (CACurrentMediaTime() - started) * 1000) }
        return ceil(total)
    }

    private static let spacing: CGFloat = 4

    private struct StepStamp: Equatable {
        var shape: ChatMessageShape
        var opened: Bool
        var width: CGFloat
        var size: UIContentSizeCategory
    }

    private static var heights = ChatStepHeights<StepStamp>()
    private static var sizingCall: ChatToolCallRow?
    private static var sizingThought: ChatThoughtRow?
    private static var sizingTextSize: UIContentSizeCategory?
    private static let slowStep: CFTimeInterval = 0.004
    private static let log = Logger(subsystem: "wiki.qaq.apelin", category: "ChatTranscript")

    private struct LatestScrollMetrics {
        var heightPasses = 0
        var stepsVisited = 0
        var cacheHits = 0
        var cacheMisses = 0
        var evictionsAtStart: UInt64 = 0
        var heightPassMilliseconds = 0.0
        var maximumHeightPassMilliseconds = 0.0
        var stepMeasureMilliseconds = 0.0
        var maximumStepMeasureMilliseconds = 0.0
    }

    private static var latestScrollMetrics: LatestScrollMetrics?

    static func beginLatestScrollDiagnostic() {
        var metrics = LatestScrollMetrics()
        metrics.evictionsAtStart = heights.evictionCount
        latestScrollMetrics = metrics
    }

    static func finishLatestScrollDiagnostic(
        totalMilliseconds: Double,
        layoutPasses: Int,
        remainingPoints: CGFloat,
        outcome: String,
    ) {
        guard let metrics = latestScrollMetrics else { return }
        let evictions = heights.evictionCount - metrics.evictionsAtStart
        latestScrollMetrics = nil
        log.notice(
            "回底诊断 总耗时=\(totalMilliseconds, privacy: .public)毫秒 结果=\(outcome, privacy: .public) 布局次数=\(layoutPasses, privacy: .public) 行高计算=\(metrics.heightPasses, privacy: .public) 步骤访问=\(metrics.stepsVisited, privacy: .public) 缓存命中=\(metrics.cacheHits, privacy: .public) 缓存未命中=\(metrics.cacheMisses, privacy: .public) 缓存淘汰=\(evictions, privacy: .public) 行高计算耗时=\(metrics.heightPassMilliseconds, privacy: .public)毫秒 最长行高计算=\(metrics.maximumHeightPassMilliseconds, privacy: .public)毫秒 单步测量耗时=\(metrics.stepMeasureMilliseconds, privacy: .public)毫秒 最慢单步=\(metrics.maximumStepMeasureMilliseconds, privacy: .public)毫秒 剩余距离=\(remainingPoints, privacy: .public)点",
        )
    }

    private static func recordHeightPass(steps: Int, elapsed: Double) {
        guard var metrics = latestScrollMetrics else { return }
        metrics.heightPasses += 1
        metrics.stepsVisited += steps
        metrics.heightPassMilliseconds += elapsed
        metrics.maximumHeightPassMilliseconds = max(metrics.maximumHeightPassMilliseconds, elapsed)
        latestScrollMetrics = metrics
    }

    private static func recordStepCache(hit: Bool) {
        guard var metrics = latestScrollMetrics else { return }
        if hit { metrics.cacheHits += 1 } else { metrics.cacheMisses += 1 }
        latestScrollMetrics = metrics
    }

    private static func recordStepMeasurement(_ elapsed: Double) {
        guard var metrics = latestScrollMetrics else { return }
        metrics.stepMeasureMilliseconds += elapsed
        metrics.maximumStepMeasureMilliseconds = max(metrics.maximumStepMeasureMilliseconds, elapsed)
        latestScrollMetrics = metrics
    }

    private static func measuredHeight(of step: ChatMessage, width: CGFloat) -> CGFloat {
        let stamp = StepStamp(
            shape: ChatMessageShape(step),
            opened: isOpened(step),
            width: width,
            size: UIApplication.shared.preferredContentSizeCategory,
        )
        let tracking = latestScrollMetrics != nil
        let cacheHit = tracking && heights.contains(step.id, stamp: stamp)
        if tracking { recordStepCache(hit: cacheHit) }
        var measuredMilliseconds = 0.0
        let height = heights.height(for: step.id, stamp: stamp) {
            let started = CACurrentMediaTime()
            let height = fittedHeight(of: step, width: width)
            let elapsed = CACurrentMediaTime() - started
            measuredMilliseconds = elapsed * 1000
            if elapsed > slowStep {
                log.notice("步骤测高耗时 \(elapsed * 1000, privacy: .public) 毫秒，宽度 \(width, privacy: .public) 点，正文 \(step.text.utf8.count, privacy: .public) 字节")
            }
            return height
        }
        if tracking && !cacheHit { recordStepMeasurement(measuredMilliseconds) }
        return height
    }

    private static func fittedHeight(of step: ChatMessage, width: CGFloat) -> CGFloat {
        // 测量视图不在窗口中，动态字体变更时重建，避免旧字体写入新缓存键。
        let size = UIApplication.shared.preferredContentSizeCategory
        if sizingTextSize != size {
            sizingTextSize = size
            sizingCall = nil
            sizingThought = nil
        }
        let row: UIView
        if case .thinking = step.role {
            let thought = sizingThought ?? ChatThoughtRow(step: step)
            sizingThought = thought
            thought.show(step)
            thought.applyExpansion()
            row = thought
        } else {
            let call = sizingCall ?? ChatToolCallRow(step: step, measuring: true)
            sizingCall = call
            call.show(step)
            call.applyExpansion()
            row = call
        }
        row.frame = CGRect(x: 0, y: 0, width: width, height: 1)
        row.setNeedsLayout()
        row.layoutIfNeeded()
        return row.systemLayoutSizeFitting(
            CGSize(width: width, height: 0),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel,
        ).height
    }

    static func drawn(_ summary: ChatMessage) -> [ChatMessage] {
        ChatActivityContent.steps(summary)
    }

    private static func paced(_ step: ChatMessage) -> ChatMessage {
        guard case .thinking = step.role else { return step }
        var paced = step
        paced.text = ChatStreamPacing.text(of: step.id, newest: step.text, streaming: step.role.isThinking)
        return paced
    }

    private static func isOpened(_ step: ChatMessage) -> Bool {
        if case .thinking = step.role {
            return ChatTraceExpansion.isExpanded(thought: step.id)
        }
        return ChatTraceExpansion.isExpanded(call: step.id)
    }
}

/// One thought of a run, folded into a line: how long it thought, and — once
/// the reader opens it — what it said to itself. aimini's chat keeps a
/// thought to one line for the same reason: the process reads as what the
/// run did, and the monologue is there for whoever asks for it.
final class ChatThoughtRow: UIView {
    /// The line was tapped: the text is open now or it is not.
    @objc dynamic var onToggle: (() -> Void)?
    @objc dynamic var onScrollFollowingChanged: ((ChatThoughtRow) -> Void)?
    let stepID: UUID

    private var step: ChatMessage
    /// The line over the text. They are a stack's, so a folded thought's
    /// text takes no room at all — a hidden view of constraints would keep
    /// its height and leave the row as tall as the text it does not show.
    private let stack = UIStackView()
    private let line = UIControl()
    private let icon = UIImageView()
    private let titleLabel = UILabel()
    /// 折叠思考与当前步骤活动行共用同一种滚动文本。
    private let preview = ChatRollingLine()
    private let chevron = UIImageView()
    private let thoughtPanel = UIView()
    private let thoughtScroll = BlockScrollView()
    private let thoughtLabel = UILabel()
    private let translateRow = UIStackView()
    private let cancelTranslateButton = UIButton(type: .system)
    private let translateButton = UIButton(type: .system)
    private var showsBody = false
    /// 记录最近绘制的消息形状；译文状态另由 revision 追踪。
    private var shownShape: ChatMessageShape?
    private var shownTranslationRevision = 0
    private var translationTextRefreshPending = false
    private var translationRefreshWorkItem: DispatchWorkItem?
    private var originalHeightCache: (
        id: UUID,
        text: String,
        width: CGFloat,
        fontName: String,
        fontSize: CGFloat,
        height: CGFloat
    )?
    private var fitsHeightConstraint: NSLayoutConstraint!
    private var lockedHeightConstraint: NSLayoutConstraint!
    private var pendingFollow = false
    private var pendingOffset: CGFloat?
    @objc dynamic private var followScheduled = false
    @objc dynamic private var applyingThoughtOffset = false

    /// 用原文测量滚动框高度，确保翻译过程中布局高度稳定。
    private static let originalHeightProbe: UILabel = {
        let label = UILabel()
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        return label
    }()

    private enum Style {
        static let lineHeight: CGFloat = 28
        static let iconSize: CGFloat = 15
        static let chevronSize: CGFloat = 11
        static let spacing: CGFloat = 6
        /// Between the line and the text under it.
        static let bodySpacing: CGFloat = 6
        static let blockHeightLimit: CGFloat = 180
        static let panelPadding: CGFloat = 8
        static let panelCorner: CGFloat = 8

        static var titleFont: UIFont {
            UIFontMetrics(forTextStyle: .subheadline).scaledFont(
                for: .systemFont(ofSize: 14, weight: .medium),
            )
        }

        static var bodyFont: UIFont { UIFont.preferredFont(forTextStyle: .subheadline) }
    }

    init(step: ChatMessage) {
        stepID = step.id
        self.step = step
        super.init(frame: .zero)

        line.addTarget(self, action: #selector(toggle), for: .touchUpInside)

        stack.axis = .vertical
        stack.spacing = 0
        addSubview(stack)
        stack.snp.makeConstraints { make in make.edges.equalToSuperview() }
        stack.addArrangedSubview(line)

        icon.image = UIImage(systemName: "brain.head.profile")
        icon.contentMode = .scaleAspectFit
        icon.tintColor = .secondaryLabel
        icon.isAccessibilityElement = false
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.addSubview(icon)

        titleLabel.font = Style.titleFont
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .secondaryLabel
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.addSubview(titleLabel)

        // After the title, while the thought is folded: the words it is
        // writing now, the newest at the trailing end.
        preview.font = Style.bodyFont
        preview.textColor = .tertiaryLabel
        preview.isHidden = true
        line.addSubview(preview)

        chevron.image = UIImage(
            systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: Style.chevronSize, weight: .semibold),
        )
        chevron.tintColor = .tertiaryLabel
        chevron.contentMode = .scaleAspectFit
        chevron.isAccessibilityElement = false
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.addSubview(chevron)

        thoughtPanel.backgroundColor = .secondarySystemFill
        thoughtPanel.layer.cornerRadius = Style.panelCorner
        thoughtPanel.layer.cornerCurve = .continuous
        thoughtPanel.isHidden = true

        thoughtScroll.alwaysBounceVertical = false
        thoughtScroll.contentInsetAdjustmentBehavior = .never
        thoughtScroll.showsVerticalScrollIndicator = true
        thoughtScroll.delegate = thoughtScroll
        thoughtScroll.onScrolled = { [weak self] offset in self?.thoughtScrolled(offset) }
        thoughtScroll.onReadingEnded = { [weak self] in
            guard let self, showsBody else { return }
            // Read the final position against the text the reader could reach.
            saveThoughtScrollPosition(thoughtScroll.contentOffset.y)
        }
        thoughtScroll.onInteractionEnded = { [weak self] in
            guard let self, showsBody else { return }
            refreshThoughtText()
            if needsThoughtScrollToLatest { onScrollFollowingChanged?(self) }
        }
        thoughtScroll.onViewportLayout = { [weak self] in self?.thoughtViewportDidLayout() }

        thoughtLabel.font = Style.bodyFont
        thoughtLabel.adjustsFontForContentSizeCategory = true
        thoughtLabel.textColor = .secondaryLabel
        thoughtLabel.numberOfLines = 0
        thoughtLabel.lineBreakMode = .byWordWrapping
        thoughtLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        thoughtLabel.setContentHuggingPriority(.required, for: .vertical)
        thoughtPanel.addSubview(thoughtScroll)
        thoughtScroll.addSubview(thoughtLabel)

        cancelTranslateButton.accessibilityLabel = String(localized: "Cancel Translation")
        cancelTranslateButton.addTarget(self, action: #selector(cancelTranslationTapped), for: .touchUpInside)
        cancelTranslateButton.setContentHuggingPriority(.required, for: .horizontal)
        cancelTranslateButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        cancelTranslateButton.isHidden = true
        translateButton.tintColor = .secondaryLabel
        translateButton.addTarget(self, action: #selector(translateTapped), for: .touchUpInside)
        translateButton.setContentHuggingPriority(.required, for: .horizontal)
        translateButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        translateRow.axis = .horizontal
        translateRow.alignment = .center
        translateRow.spacing = 8
        translateRow.addArrangedSubview(UIView())
        translateRow.addArrangedSubview(cancelTranslateButton)
        translateRow.addArrangedSubview(translateButton)
        translateRow.isHidden = true
        stack.addArrangedSubview(translateRow)
        stack.addArrangedSubview(thoughtPanel)

        stack.setCustomSpacing(Style.bodySpacing, after: translateRow)
        translateRow.snp.makeConstraints { make in
            make.height.greaterThanOrEqualTo(22).priority(999)
        }

        line.snp.makeConstraints { make in
            make.height.greaterThanOrEqualTo(Style.lineHeight)
        }
        icon.snp.makeConstraints { make in
            make.leading.centerY.equalToSuperview()
            make.size.equalTo(Style.iconSize)
        }
        chevron.snp.makeConstraints { make in
            make.trailing.centerY.equalToSuperview()
            make.size.equalTo(Style.chevronSize + 4)
        }
        titleLabel.snp.makeConstraints { make in
            make.leading.equalTo(icon.snp.trailing).offset(Style.spacing)
            make.centerY.equalToSuperview()
        }
        preview.snp.makeConstraints { make in
            make.leading.equalTo(titleLabel.snp.trailing).offset(Style.spacing)
            make.trailing.equalTo(chevron.snp.leading).offset(-Style.spacing)
            make.centerY.equalToSuperview()
            make.height.equalTo(titleLabel)
        }

        thoughtScroll.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(Style.panelPadding)
        }
        thoughtLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            thoughtLabel.leadingAnchor.constraint(equalTo: thoughtScroll.contentLayoutGuide.leadingAnchor),
            thoughtLabel.trailingAnchor.constraint(equalTo: thoughtScroll.contentLayoutGuide.trailingAnchor),
            thoughtLabel.topAnchor.constraint(equalTo: thoughtScroll.contentLayoutGuide.topAnchor),
            thoughtLabel.bottomAnchor.constraint(equalTo: thoughtScroll.contentLayoutGuide.bottomAnchor),
            thoughtLabel.widthAnchor.constraint(equalTo: thoughtScroll.frameLayoutGuide.widthAnchor),
        ])
        let fits = thoughtScroll.heightAnchor.constraint(equalTo: thoughtLabel.heightAnchor)
        fits.priority = UILayoutPriority(999)
        fits.isActive = true
        fitsHeightConstraint = fits

        let locked = thoughtScroll.heightAnchor.constraint(equalToConstant: 0)
        locked.priority = UILayoutPriority(999)
        locked.isActive = false
        lockedHeightConstraint = locked

        thoughtScroll.heightAnchor.constraint(lessThanOrEqualToConstant: Style.blockHeightLimit).isActive = true
        let holds = thoughtScroll.heightAnchor.constraint(equalToConstant: Style.blockHeightLimit)
        holds.priority = UILayoutPriority(750)
        holds.isActive = true

        shownShape = ChatMessageShape(step)
        configure(step)
        updateChevron(animated: false)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(step:)")
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
        titleLabel.font = Style.titleFont
        thoughtLabel.font = Style.bodyFont
        preview.font = Style.bodyFont
        setNeedsLayout()
    }

    /// The same thought as it grows, or a new one.
    func show(_ step: ChatMessage) {
        let shape = ChatMessageShape(step)
        let translation = ChatThoughtTranslation.revision(for: step.id)
        guard shape != shownShape || translation != shownTranslationRevision else { return }
        shownShape = shape
        self.step = step
        configure(step)
    }

    /// The reader folded or unfolded this thought since its step last
    /// changed: the row follows that without reading the step again.
    /// Answers whether anything changed.
    @discardableResult
    func applyExpansion() -> Bool {
        // 测量视图会连续复用给别的步骤，展开状态必须读取当前步骤。
        guard ChatTraceExpansion.isExpanded(thought: step.id) != showsBody else { return false }
        configure(step)
        updateChevron(animated: false)
        return true
    }

    private func configure(_ step: ChatMessage, animated: Bool = false) {
        titleLabel.text = Self.title(for: step)
        showsBody = ChatTraceExpansion.isExpanded(thought: step.id)
        if showsBody {
            refreshThoughtText()
        } else {
            pendingFollow = false
            pendingOffset = nil
            updateScrollHeightLock()
        }
        shownTranslationRevision = ChatThoughtTranslation.revision(for: step.id)
        translateRow.isHidden = !(showsBody && !step.role.isThinking && !step.text.isEmpty)
        updateTranslateButton()

        thoughtPanel.layer.removeAllAnimations()
        thoughtPanel.alpha = 1
        thoughtPanel.transform = .identity
        thoughtPanel.isHidden = !showsBody
        stack.setCustomSpacing(showsBody ? Style.bodySpacing : 0, after: line)
        stack.setCustomSpacing(Style.bodySpacing, after: translateRow)
        if animated, showsBody, window != nil, !UIAccessibility.isReduceMotionEnabled {
            thoughtPanel.alpha = 0
            thoughtPanel.transform = CGAffineTransform(translationX: 0, y: -6)
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
                self.thoughtPanel.alpha = 1
                self.thoughtPanel.transform = .identity
            }
        }
        preview.isHidden = showsBody || step.text.isEmpty
        preview.running = step.role.isThinking
        preview.text = step.text
        updateAccessibility()
    }

    /// "Thinking…" while it thinks, then how long it thought.
    private static func title(for step: ChatMessage) -> String {
        guard case let .thinking(seconds, _) = step.role, let seconds else {
            return String(localized: "Thinking…")
        }
        return ChatMessage.workTitle(seconds: seconds, tools: 0)
    }

    private func updateTranslateButton() {
        let state = ChatThoughtTranslation.state(for: step.id)
        let title: String
        let running = state?.running == true
        if running {
            title = String(localized: "Translating…")
        } else if state?.failed == true {
            title = String(localized: "Unable to Translate")
        } else if state?.showingOriginal == true {
            title = String(localized: "Show Translation")
        } else if state?.text.isEmpty == false {
            title = String(localized: "Show Original")
        } else {
            title = String(localized: "Translate")
        }
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "character.bubble")
        configuration.imagePadding = 4
        configuration.contentInsets = .zero
        configuration.baseForegroundColor = .secondaryLabel
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .caption1)
        configuration.showsActivityIndicator = running
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .preferredFont(forTextStyle: .caption1)
            return outgoing
        }
        configuration.attributedTitle = AttributedString(title)
        translateButton.configuration = configuration
        translateButton.isEnabled = !running
        updateCancelButton(isVisible: running)
    }

    private func updateCancelButton(isVisible: Bool) {
        cancelTranslateButton.isHidden = !isVisible
        cancelTranslateButton.isEnabled = isVisible
        guard isVisible else { return }
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "xmark")
        configuration.imagePadding = 4
        configuration.contentInsets = .zero
        configuration.baseForegroundColor = .secondaryLabel
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .caption1)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .preferredFont(forTextStyle: .caption1)
            return outgoing
        }
        configuration.attributedTitle = AttributedString(String(localized: "Cancel"))
        cancelTranslateButton.configuration = configuration
    }

    @objc dynamic private func translateTapped() {
        let id = step.id
        if ChatThoughtTranslation.state(for: id)?.running == true { return }
        if ChatThoughtTranslation.toggle(id) {
            applyTranslationUpdate()
            return
        }
        let generation = ChatThoughtTranslation.begin(id)
        applyTranslationUpdate()
        let operation = ThinkingTranslation.translate(
            step.text,
            onChunk: { [weak self] translated in
                guard ChatThoughtTranslation.setText(id, generation: generation, translated),
                      let self, self.step.id == id else { return }
                self.applyTranslationUpdate()
            },
            onFinish: { [weak self] failed in
                guard ChatThoughtTranslation.finish(id, generation: generation, failed: failed),
                      let self, self.step.id == id else { return }
                self.applyTranslationUpdate()
            },
        )
        ChatThoughtTranslation.attach(operation, to: id, generation: generation)
    }

    @objc dynamic private func cancelTranslationTapped() {
        ChatThoughtTranslation.cancel(step.id)
        applyTranslationUpdate(immediately: true)
    }

    /// 合并短时间内的正文更新；读者拖动或惯性滚动时只保留最新快照。
    private func applyTranslationUpdate(immediately: Bool = false) {
        shownTranslationRevision = ChatThoughtTranslation.revision(for: step.id)
        updateTranslateButton()
        guard showsBody else { return }
        translationTextRefreshPending = true
        if immediately {
            translationRefreshWorkItem?.cancel()
            translationRefreshWorkItem = nil
            refreshThoughtText()
        } else {
            scheduleTranslationTextRefresh()
        }
    }

    private func scheduleTranslationTextRefresh() {
        guard translationTextRefreshPending,
              translationRefreshWorkItem == nil,
              BlockScrollView.activeReader !== thoughtScroll else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            translationRefreshWorkItem = nil
            guard translationTextRefreshPending,
                  BlockScrollView.activeReader !== thoughtScroll else { return }
            translationTextRefreshPending = false
            refreshThoughtText()
        }
        translationRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private var shouldLockScrollHeight: Bool {
        guard showsBody, let state = ChatThoughtTranslation.state(for: step.id) else { return false }
        return state.running || (!state.showingOriginal && !state.text.isEmpty)
    }

    /// 翻译期间和显示译文时，以当前宽度下原文的自然高度锁定滚动框。
    private func updateScrollHeightLock() {
        guard shouldLockScrollHeight else {
            lockedHeightConstraint.isActive = false
            fitsHeightConstraint.isActive = true
            return
        }
        let width = thoughtScroll.bounds.width
        guard width > 0 else { return }
        let font = thoughtLabel.font ?? Style.bodyFont
        let natural: CGFloat
        if let cached = originalHeightCache,
           cached.id == step.id,
           cached.text == step.text,
           cached.width == width,
           cached.fontName == font.fontName,
           cached.fontSize == font.pointSize {
            natural = cached.height
        } else {
            Self.originalHeightProbe.font = font
            Self.originalHeightProbe.text = step.text
            natural = Self.originalHeightProbe.sizeThatFits(
                CGSize(width: width, height: .greatestFiniteMagnitude),
            ).height
            originalHeightCache = (
                id: step.id,
                text: step.text,
                width: width,
                fontName: font.fontName,
                fontSize: font.pointSize,
                height: natural,
            )
        }
        lockedHeightConstraint.constant = min(natural, Style.blockHeightLimit)
        fitsHeightConstraint.isActive = false
        lockedHeightConstraint.isActive = true
    }

    /// 面板跟随最新文本，或在读者离开底部时保留原来的阅读位置。
    override func layoutSubviews() {
        super.layoutSubviews()
        guard showsBody else { return }
        updateScrollHeightLock()
        if pendingFollow || pendingOffset != nil { scheduleFollow() }
    }

    @objc dynamic private func refreshThoughtText() {
        // Keep the bottom reachable while a finger or momentum is moving the box.
        // `step` already holds the latest snapshot; the end callback draws it.
        guard BlockScrollView.activeReader !== thoughtScroll else { return }
        translationTextRefreshPending = false
        translationRefreshWorkItem?.cancel()
        translationRefreshWorkItem = nil
        updateScrollHeightLock()
        thoughtLabel.text = ChatThoughtTranslation.text(for: step.id, original: step.text)
        let saved = ChatThoughtScroll.state(for: step.id)
        pendingFollow = saved?.follows ?? true
        pendingOffset = pendingFollow ? nil : saved?.offset
        thoughtScroll.setNeedsLayout()
        setNeedsLayout()
        scheduleFollow()
    }

    @objc dynamic private func thoughtViewportDidLayout() {
        guard window != nil, showsBody, !applyingThoughtOffset,
              BlockScrollView.activeReader !== thoughtScroll else { return }
        if !needsThoughtScrollToLatest,
           abs(thoughtScroll.contentOffset.y - thoughtBottomOffset) > 0.5 {
            pendingFollow = true
        }
        if pendingFollow || pendingOffset != nil { scheduleFollow() }
    }

    @objc dynamic private var thoughtBottomOffset: CGFloat {
        max(0, thoughtScroll.contentSize.height - thoughtScroll.bounds.height)
    }

    @objc dynamic var needsThoughtScrollToLatest: Bool {
        showsBody && ChatThoughtScroll.state(for: step.id)?.follows == false
    }

    @objc dynamic func resumeThoughtScrollFollowing() {
        guard needsThoughtScrollToLatest else { return }
        ChatThoughtScroll.set(step.id, offset: thoughtBottomOffset, follows: true)
        pendingOffset = nil
        pendingFollow = true
        applyThoughtScrollTarget()
        scheduleFollow()
    }

    /// Past the cap, growing text does not change the row height. Apply the
    /// target only after the label and scroll view have their new sizes.
    @objc dynamic private func scheduleFollow() {
        guard window != nil, !followScheduled else { return }
        followScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            followScheduled = false
            applyThoughtScrollTarget()
        }
    }

    @objc dynamic private func applyThoughtScrollTarget() {
        guard window != nil, showsBody, pendingFollow || pendingOffset != nil,
              BlockScrollView.activeReader !== thoughtScroll else { return }
        applyingThoughtOffset = true
        defer { applyingThoughtOffset = false }
        layoutIfNeeded()
        thoughtScroll.layoutIfNeeded()
        guard thoughtScroll.bounds.width > 0, thoughtScroll.bounds.height > 0 else { return }
        let bottom = thoughtBottomOffset
        let offset = pendingFollow ? bottom : min(max(0, pendingOffset ?? 0), bottom)
        pendingFollow = false
        pendingOffset = nil
        if abs(thoughtScroll.contentOffset.y - offset) > 0.5 {
            thoughtScroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
        }
    }

    /// Only a drag or its deceleration can change the saved reading place.
    /// Layout and automatic offsets must not pause or restart following.
    @objc dynamic private func thoughtScrolled(_ offset: CGFloat) {
        guard !applyingThoughtOffset, BlockScrollView.activeReader === thoughtScroll else { return }
        saveThoughtScrollPosition(offset)
    }

    @objc dynamic private func saveThoughtScrollPosition(_ offset: CGFloat) {
        guard showsBody else { return }
        let bottom = thoughtBottomOffset
        let follows = offset >= bottom - 4
        let wasFollowing = ChatThoughtScroll.state(for: step.id)?.follows ?? true
        ChatThoughtScroll.set(step.id, offset: min(max(0, offset), bottom), follows: follows)
        pendingFollow = follows
        pendingOffset = nil
        if follows != wasFollowing { onScrollFollowingChanged?(self) }
    }

    private func updateChevron(animated: Bool) {
        let turn = CGAffineTransform(rotationAngle: showsBody ? .pi / 2 : 0)
        guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled else {
            chevron.transform = turn
            return
        }
        UIView.animate(withDuration: 0.2) { self.chevron.transform = turn }
    }

    /// Folded, the row is one stop that opens the thought; open, the line and
    /// the text are read on their own.
    private func updateAccessibility() {
        if showsBody {
            isAccessibilityElement = false
            line.isAccessibilityElement = true
            line.accessibilityLabel = titleLabel.text
            line.accessibilityTraits = .button
            line.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Collapse")) { [weak self] _ in
                    self?.toggle()
                    return true
                },
            ]
            thoughtLabel.isAccessibilityElement = true
            thoughtLabel.accessibilityTraits = .staticText
        } else {
            isAccessibilityElement = true
            accessibilityLabel = titleLabel.text
            accessibilityValue = preview.isHidden ? nil : preview.shownText
            accessibilityTraits = .button
            line.isAccessibilityElement = false
            thoughtLabel.isAccessibilityElement = false
        }
    }

    override func accessibilityActivate() -> Bool {
        guard !showsBody else { return false }
        toggle()
        return true
    }

    @objc dynamic private func toggle() {
        ChatTraceExpansion.setExpanded(thought: step.id, !showsBody)
        configure(step, animated: true)
        updateChevron(animated: true)
        onToggle?()
    }
}

/// 按思考步骤保存阅读位置，避免行重建后跳回开头。
enum ChatThoughtScroll {
    struct State {
        var offset: CGFloat
        var follows: Bool
    }

    private static var states: [UUID: State] = [:]
    private static var order: [UUID] = []
    private static let limit = 128

    static func state(for id: UUID) -> State? {
        states[id]
    }

    static func set(_ id: UUID, offset: CGFloat, follows: Bool) {
        if states[id] == nil {
            order.append(id)
        }
        states[id] = State(offset: offset, follows: follows)
        while order.count > limit, let oldest = order.first {
            order.removeFirst()
            states[oldest] = nil
        }
    }
}
