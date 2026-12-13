import ApelinProtocol
import SnapKit
import UIKit

/// One call inside a summary's steps: a line naming it — the tool's symbol,
/// what the call is called, the reason the agent gave it — and, once the
/// reader opens it, what the call was told and what it answered
/// (`ToolCallDetail`, drawn as the trace's own page draws it). The line wraps
/// at the reading width rather than cutting a long name or reason off at the
/// arrow. aimini's chat lists a run this way: every call on one line, its
/// instruction and its result folded under it, one call at a time.
final class ChatToolCallRow: UIView {
    /// The call was folded or unfolded: the row holding this has to measure
    /// itself again.
    @objc dynamic var onToggle: (() -> Void)?
    let stepID: UUID

    private var step: ChatMessage
    private struct SectionID: Hashable {
        let name: String?
        let isResult: Bool
        var occurrence = 0
        let maximumHeight: CGFloat
    }

    private struct BlockID: Hashable {
        let call: UUID
        let section: SectionID
    }

    /// 只跨卸载或重新展开保存读点；挂载时由原滚动视图保有手势和惯性。
    private static var blockOffsets: [BlockID: CGFloat] = [:]
    private static var blockOffsetOrder: [BlockID] = []
    private let measuring: Bool
    private var sectionOrder: [SectionID] = []
    private var sectionViews: [SectionID: ToolCallSectionView] = [:]
    private let line = UIControl()
    private let icon = UIImageView()
    /// The call's name and, after it in a smaller grey, the reason the agent
    /// gave: one label, so a name or reason longer than the line wraps
    /// instead of being cut short at the trailing edge.
    private let titleLabel = UILabel()
    private var showsReason = false
    private var reasonText: String?
    private let chevron = UIImageView()
    private let body = UIStackView()
    private var showsBody = false
    /// What this row was last given, without its strings.
    private var shownShape: ChatMessageShape?

    /// What the line and the folded sections are drawn with.
    private enum Style {
        /// The line is never shorter than a touch target's worth of room.
        static let lineHeight: CGFloat = 28
        static let iconSize: CGFloat = 15
        static let chevronSize: CGFloat = 11
        /// Between the symbol, the name, the reason and the arrow.
        static let spacing: CGFloat = 6
        /// Above and below the line's text inside its touch-target height.
        static let verticalPadding: CGFloat = 4
        /// Between the line and the sections under it.
        static let bodySpacing: CGFloat = 8
        static let sectionSpacing: CGFloat = 12
        /// The tallest a call's instruction is drawn: a command is a line or
        /// two, and a box the size of a result's would take the page.
        static let commandHeightLimit: CGFloat = 120
        /// The tallest a call's result is drawn: past it the text scrolls
        /// inside its panel, as aimini's do.
        static let blockHeightLimit: CGFloat = 180

        static var titleFont: UIFont {
            UIFontMetrics(forTextStyle: .subheadline).scaledFont(
                for: .systemFont(ofSize: 14, weight: .medium),
            )
        }

        static var reasonFont: UIFont {
            UIFont.preferredFont(forTextStyle: .footnote)
        }
    }

    init(step: ChatMessage, measuring: Bool = false) {
        stepID = step.id
        self.step = step
        self.measuring = measuring
        super.init(frame: .zero)

        line.isAccessibilityElement = false
        line.addTarget(self, action: #selector(toggle), for: .touchUpInside)
        addSubview(line)

        icon.contentMode = .scaleAspectFit
        icon.tintColor = .secondaryLabel
        icon.isAccessibilityElement = false
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.addSubview(icon)

        titleLabel.font = Style.titleFont
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 0
        titleLabel.lineBreakMode = .byWordWrapping
        line.addSubview(titleLabel)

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

        body.axis = .vertical
        body.spacing = Style.sectionSpacing
        body.isHidden = true
        addSubview(body)

        line.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.height.greaterThanOrEqualTo(Style.lineHeight).priority(999)
        }
        body.snp.makeConstraints { make in
            make.top.equalTo(line.snp.bottom)
            make.leading.trailing.bottom.equalToSuperview()
        }
        icon.snp.makeConstraints { make in
            make.leading.equalToSuperview()
            make.centerY.equalToSuperview()
            make.size.equalTo(Style.iconSize)
        }
        chevron.snp.makeConstraints { make in
            make.trailing.equalToSuperview()
            make.centerY.equalToSuperview()
            make.size.equalTo(Style.chevronSize + 4)
        }
        titleLabel.snp.makeConstraints { make in
            make.leading.equalTo(icon.snp.trailing).offset(Style.spacing)
            make.trailing.equalTo(chevron.snp.leading).offset(-Style.spacing)
            make.centerY.equalToSuperview()
            make.top.greaterThanOrEqualToSuperview().offset(Style.verticalPadding)
            make.bottom.lessThanOrEqualToSuperview().offset(-Style.verticalPadding)
        }

        configure(step)
        updateChevron(animated: false)
        shownShape = ChatMessageShape(step)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(step:)")
    }

    /// The same call with more of its result, or a new one: what the line
    /// says changes in place, and a call the reader opened stays open.
    func show(_ step: ChatMessage) {
        let shape = ChatMessageShape(step)
        guard shape != shownShape else {
            if measuring, showsBody {
                updateBody(Self.sections(for: step))
            }
            return
        }
        shownShape = shape
        self.step = step
        configure(step)
        updateChevron(animated: false)
    }

    /// The reader folded or unfolded this call since its step last changed:
    /// the row follows that, leaving a step that has not changed alone.
    /// Answers whether anything changed.
    @discardableResult
    func applyExpansion() -> Bool {
        // 测量视图会连续复用给别的步骤，展开状态必须读取当前步骤。
        guard ChatTraceExpansion.isExpanded(call: step.id) != showsBody else { return false }
        configure(step)
        updateChevron(animated: false)
        return true
    }

    private func configure(_ step: ChatMessage, animated: Bool = false) {
        icon.image = UIImage(systemName: ToolSymbol.name(for: step.tool))
            ?? UIImage(systemName: "wrench.and.screwdriver")
        let reason = (step.banner?.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        showsReason = !reason.isEmpty && reason != step.text
        reasonText = showsReason ? reason : nil
        applyLine()
        showsBody = ChatTraceExpansion.isExpanded(call: step.id)
        updateBody(showsBody ? Self.sections(for: step) : [])
        if animated {
            animateBody()
        }
        updateAccessibility()
    }

    /// The call's name and, after it, the reason as a grey run in the same
    /// paragraph: one label wraps where the words run out, which two labels
    /// side by side could not — the reason's box was cut off at the arrow.
    private func applyLine() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 1
        let text = NSMutableAttributedString(string: step.text, attributes: [
            .font: Style.titleFont,
            .foregroundColor: UIColor.label,
            .paragraphStyle: paragraph,
        ])
        if let reasonText {
            text.append(NSAttributedString(string: " " + reasonText, attributes: [
                .font: Style.reasonFont,
                .foregroundColor: UIColor.secondaryLabel,
                .paragraphStyle: paragraph,
            ]))
        }
        titleLabel.attributedText = text
    }

    /// The two fonts are scaled by hand, so a new text size rebuilds the run
    /// rather than letting the label scale what it was given.
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
        applyLine()
    }

    /// 显示和测量共用最近几次调用的解码结果，不用大段输出作哈希键。
    private struct DecodedSections {
        let title: String
        let detail: String
        let tool: String?
        let values: [ToolCallDetail.Section]
    }

    private static var decoded: [UUID: DecodedSections] = [:]
    private static var decodedOrder: [UUID] = []

    private static func sections(for step: ChatMessage) -> [ToolCallDetail.Section] {
        if let entry = decoded[step.id], entry.detail == step.detail,
           entry.title == step.text, entry.tool == step.tool {
            return entry.values
        }
        let values = ToolCallSections.sections(of: step)
        if decoded[step.id] == nil {
            if decodedOrder.count >= 8 { decoded[decodedOrder.removeFirst()] = nil }
            decodedOrder.append(step.id)
        }
        decoded[step.id] = DecodedSections(title: step.text, detail: step.detail, tool: step.tool, values: values)
        return values
    }

    private func updateBody(_ sections: [ToolCallDetail.Section]) {
        var counts: [SectionID: Int] = [:]
        let nextOrder = sections.map { section in
            let key = SectionID(
                name: section.name,
                isResult: section.isResult,
                maximumHeight: section.kind == .command ? Style.commandHeightLimit : Style.blockHeightLimit,
            )
            let occurrence = counts[key, default: 0]
            counts[key] = occurrence + 1
            var id = key
            id.occurrence = occurrence
            return id
        }
        if sectionOrder != nextOrder {
            let edits = nextOrder.difference(from: sectionOrder).inferringMoves()
            for edit in edits.removals {
                guard case let .remove(_, id, movedTo) = edit, let view = sectionViews[id] else { continue }
                body.removeArrangedSubview(view)
                if movedTo == nil {
                    view.removeFromSuperview()
                    sectionViews[id] = nil
                }
            }
            for edit in edits.insertions {
                guard case let .insert(index, id, _) = edit else { continue }
                let view = sectionViews[id] ?? makeSectionView(sections[index], id: id)
                body.insertArrangedSubview(view, at: index)
                sectionViews[id] = view
            }
            sectionOrder = nextOrder
        }
        for (id, section) in zip(nextOrder, sections) {
            sectionViews[id]?.configure(section)
        }
        let hidesBody = sections.isEmpty
        if body.isHidden != hidesBody {
            body.isHidden = hidesBody
            body.snp.updateConstraints { make in
                make.top.equalTo(line.snp.bottom).offset(hidesBody ? 0 : Style.bodySpacing)
            }
            if hidesBody {
                body.layer.removeAllAnimations()
                body.alpha = 1
                body.transform = .identity
            }
        }
    }

    private func makeSectionView(_ section: ToolCallDetail.Section, id: SectionID) -> ToolCallSectionView {
        let view = ToolCallSectionView(section: section, maximumBlockHeight: id.maximumHeight, measuring: measuring)
        if !measuring {
            let key = BlockID(call: step.id, section: id)
            if let offset = Self.blockOffsets[key] { view.restoreBlockScroll(to: offset) }
            view.onBlockScroll = { offset in Self.rememberBlockOffset(offset, key: key) }
        }
        return view
    }

    /// The sections arriving, as aimini unfolds them: they fade in and
    /// settle down into place. The list gives the row its new height in one
    /// step, so growing it here is not ours to animate.
    private func animateBody() {
        guard showsBody, window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        body.alpha = 0
        body.transform = CGAffineTransform(translationX: 0, y: -6)
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
            self.body.alpha = 1
            self.body.transform = .identity
        }
    }

    private func updateChevron(animated: Bool) {
        let turn = CGAffineTransform(rotationAngle: showsBody ? .pi / 2 : 0)
        guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled else {
            chevron.transform = turn
            return
        }
        UIView.animate(withDuration: 0.2) { self.chevron.transform = turn }
    }

    /// Folded, the row is one stop that opens the call; open, the row is a
    /// container so every section under it is read on its own.
    private func updateAccessibility() {
        let value = showsReason ? reasonText : nil
        if showsBody {
            isAccessibilityElement = false
            line.isAccessibilityElement = true
            line.accessibilityLabel = step.text
            line.accessibilityValue = value
            line.accessibilityTraits = .button
            line.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Collapse")) { [weak self] _ in
                    self?.toggle()
                    return true
                },
            ]
        } else {
            isAccessibilityElement = true
            accessibilityLabel = step.text
            accessibilityValue = value
            accessibilityTraits = .button
            accessibilityCustomActions = nil
            line.isAccessibilityElement = false
        }
    }

    override func accessibilityActivate() -> Bool {
        guard !showsBody else { return false }
        toggle()
        return true
    }

    @objc dynamic private func toggle() {
        ChatTraceExpansion.setExpanded(call: step.id, !showsBody)
        configure(step, animated: true)
        updateChevron(animated: true)
        onToggle?()
    }

    private static func rememberBlockOffset(_ offset: CGFloat, key: BlockID) {
        if blockOffsets[key] == nil {
            blockOffsetOrder.append(key)
        }
        blockOffsets[key] = offset
        while blockOffsetOrder.count > 128 {
            blockOffsets[blockOffsetOrder.removeFirst()] = nil
        }
    }
}
