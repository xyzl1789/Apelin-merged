import Litext
import SnapKit
import UIKit

/// What a step's page in the trace shows (`TraceStepController`): a thought's
/// text, or a call's arguments and its result.
///
/// The page is a document, not a stack of boxes: a thought is prose on the
/// ground, an argument is a line of label and value, and only the things that
/// are content — a command's output, a file's text, a diff — rise into a
/// panel of their own. Decoded once for each text and size, not again on
/// every layout pass.
@MainActor
enum TraceBody {
    struct Key: Hashable {
        /// The thought's text, the call's detail, or the approval's card text.
        let source: String
        /// A call's title, whose repeat as `reason` is left out; nil for
        /// plain text, a thought's or an approval's.
        let callTitle: String?
        let size: UIContentSizeCategory
    }

    /// One thing to draw on the page.
    enum Block: Equatable {
        /// A thought, or what an approval asked: prose, on the page itself.
        case text(String)
        /// One argument or the result, drawn as a line of the document.
        case section(ToolCallDetail.Section)
    }

    private static var cache: [Key: [Block]] = [:]
    /// Past this many entries the cache starts again: a step that streams is a
    /// new key each time it grows.
    private static let capacity = 64

    /// A step's key, or nil for a step with nothing to show.
    static func key(for message: ChatMessage) -> Key? {
        let size = UIApplication.shared.preferredContentSizeCategory
        switch message.role {
        case .thinking:
            return message.text.isEmpty ? nil : Key(source: message.text, callTitle: nil, size: size)
        case .approval:
            let detail = message.approvalDetail
            return detail.isEmpty ? nil : Key(source: detail, callTitle: nil, size: size)
        default:
            return message.detail.isEmpty ? nil : Key(source: message.detail, callTitle: message.text, size: size)
        }
    }

    static func blocks(for key: Key) -> [Block] {
        if let blocks = cache[key] {
            return blocks
        }
        if cache.count >= capacity {
            cache.removeAll()
        }
        let blocks = build(key)
        cache[key] = blocks
        return blocks
    }

    /// The whole page as one string, for the copy button: what a reader wants
    /// when they take a call away from here.
    static func plainText(for key: Key) -> String {
        blocks(for: key).map { block in
            switch block {
            case let .text(text):
                return text
            case let .section(section):
                return section.name.map { $0 + "\n" + section.value } ?? section.value
            }
        }.joined(separator: "\n\n")
    }

    private static func build(_ key: Key) -> [Block] {
        guard let title = key.callTitle else {
            return key.source.isEmpty ? [] : [.text(key.source)]
        }
        return ToolCallDetail(detail: key.source, title: title).sections.map(Block.section)
    }

    // MARK: - The page's measures

    /// What the page and the lines on it are drawn with. The scale is aimini's
    /// message document: one ground the whole page shares, hairlines between
    /// things, and a panel for content that is more than a line.
    enum Style {
        /// Between one section and the next.
        static let sectionSpacing: CGFloat = 14
        /// The label above a value, and the value under it.
        static let labelSpacing: CGFloat = 3
        /// A block value: its label, and then the panel's own room.
        static let blockSpacing: CGFloat = 6
        /// Inside a block panel.
        static let panelPadding: CGFloat = 10
        static let panelCorner: CGFloat = 8
        /// Between a rule and what follows it.
        static let ruleSpacing: CGFloat = 10

        static var hairline: CGFloat { Hairline.standard }

        /// The label above a value: small, quiet, and never the point.
        static var labelFont: UIFont {
            UIFontMetrics(forTextStyle: .caption1).scaledFont(
                for: .systemFont(ofSize: 11, weight: .semibold),
            )
        }

        /// A value that is a word or a line.
        static var valueFont: UIFont { UIFont.preferredFont(forTextStyle: .subheadline) }

        /// A value that is a path or a command.
        static var monospacedValueFont: UIFont {
            UIFontMetrics(forTextStyle: .subheadline).scaledFont(
                for: .monospacedSystemFont(ofSize: 13, weight: .regular),
            )
        }

        /// A block: the output of a command, a file's text, a diff.
        static var blockFont: UIFont {
            UIFontMetrics(forTextStyle: .footnote).scaledFont(
                for: .monospacedSystemFont(ofSize: 12, weight: .regular),
            )
        }

        /// The ground a block sits on: a shade off the page, never a card's
        /// white lifted above it.
        static var panelColor: UIColor { .secondarySystemFill }
        static var ruleColor: UIColor { .separator }
        static let copySize: CGFloat = 30
        static let copyRow: CGFloat = 34
    }
}

/// One argument or result of a tool call, as a line of the document: a quiet
/// label, then its value. A value that is more than a line — a command's
/// output, a file's text, a diff — drops into a panel of its own, so the page
/// reads as a document with blocks in it rather than a stack of cards.
final class ToolCallSectionView: UIView {
    private let stack = UIStackView()
    private let rule = UIView()
    private let nameLabel = UILabel()
    private let valueLabel = UILabel()
    private let panel = UIView()
    /// A block's text, held whole in a scroll view of its own: the panel is
    /// as tall as the text, or as tall as `maximumBlockHeight` lets it be,
    /// and the rest of the text is reached by scrolling inside it.
    private let panelScroll = BlockScrollView()
    private let panelLabel = UILabel()
    private let measuring: Bool
    private let maximumBlockHeight: CGFloat?
    private var shownSection: ToolCallDetail.Section?
    private var shownTextSize: UIContentSizeCategory?
    private var pendingSection: ToolCallDetail.Section?
    private let copyButton = UIButton(type: .system)
    private var copyText: String?
    private var copyReset: DispatchWorkItem?
    private var pendingScrollOffset: CGFloat?
    var onBlockScroll: ((CGFloat) -> Void)?
    private var scrollTopPlain: NSLayoutConstraint?
    private var scrollTopCopy: NSLayoutConstraint?

    /// `maximumBlockHeight`: the tallest a block is drawn, as aimini's tool
    /// sections are. Nil draws a block as tall as it is, which is what the
    /// trace's page does with the room it has.
    init(section: ToolCallDetail.Section, maximumBlockHeight: CGFloat? = nil, measuring: Bool = false) {
        self.maximumBlockHeight = maximumBlockHeight
        self.measuring = measuring
        super.init(frame: .zero)

        stack.axis = .vertical
        stack.spacing = TraceBody.Style.labelSpacing
        addSubview(stack)
        stack.snp.makeConstraints { x in x.edges.equalToSuperview() }

        rule.backgroundColor = TraceBody.Style.ruleColor
        rule.snp.makeConstraints { x in x.height.equalTo(TraceBody.Style.hairline) }

        nameLabel.font = TraceBody.Style.labelFont
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.textColor = .tertiaryLabel
        nameLabel.numberOfLines = 1
        nameLabel.lineBreakMode = .byTruncatingTail

        valueLabel.numberOfLines = 0

        panel.backgroundColor = TraceBody.Style.panelColor
        panel.layer.cornerRadius = TraceBody.Style.panelCorner
        panel.layer.cornerCurve = .continuous
        panelScroll.alwaysBounceVertical = false
        panelScroll.showsVerticalScrollIndicator = maximumBlockHeight != nil
        panelScroll.delegate = panelScroll
        panelScroll.onScrolled = { [weak self] offset in self?.onBlockScroll?(offset) }
        if !measuring {
            panelScroll.onInteractionEnded = { [weak self] in
                guard let self, let section = pendingSection else { return }
                pendingSection = nil
                showSection(section)
            }
        }
        panelLabel.numberOfLines = 0
        // The text keeps its whole height inside the panel. Without this the
        // cap would compress the label rather than the panel: the text would
        // be cut off inside it, the scroll view would think it had nothing to
        // scroll, and the part below the fold could not be reached at all.
        panelLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        panelLabel.setContentHuggingPriority(.required, for: .vertical)
        var copyConfiguration = UIButton.Configuration.plain()
        copyConfiguration.image = UIImage(systemName: "doc.on.doc")
        copyConfiguration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            textStyle: .caption1,
            scale: .medium,
        )
        copyConfiguration.baseForegroundColor = .secondaryLabel
        copyConfiguration.contentInsets = .zero
        copyButton.configuration = copyConfiguration
        copyButton.accessibilityLabel = String(localized: "Copy")
        copyButton.isHidden = true
        copyButton.addAction(UIAction { [weak self] _ in self?.putOnPasteboard() }, for: .touchUpInside)

        panel.addSubview(copyButton)
        copyButton.snp.makeConstraints { make in
            make.top.equalToSuperview().offset(2)
            make.trailing.equalToSuperview().offset(-2)
            make.width.height.equalTo(TraceBody.Style.copySize)
        }
        panel.addSubview(panelScroll)
        panelScroll.addSubview(panelLabel)
        panelScroll.snp.makeConstraints { make in
            make.leading.trailing.bottom.equalToSuperview().inset(TraceBody.Style.panelPadding)
        }
        scrollTopPlain = panelScroll.topAnchor.constraint(
            equalTo: panel.topAnchor,
            constant: TraceBody.Style.panelPadding,
        )
        scrollTopCopy = panelScroll.topAnchor.constraint(
            equalTo: panel.topAnchor,
            constant: TraceBody.Style.panelPadding + TraceBody.Style.copyRow,
        )
        scrollTopPlain?.isActive = true
        // The text fills the scroll view across, and is as tall as it is: the
        // guides below are UIKit's own, which this SnapKit has no shorthand
        // for.
        panelLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            panelLabel.leadingAnchor.constraint(equalTo: panelScroll.contentLayoutGuide.leadingAnchor),
            panelLabel.trailingAnchor.constraint(equalTo: panelScroll.contentLayoutGuide.trailingAnchor),
            panelLabel.topAnchor.constraint(equalTo: panelScroll.contentLayoutGuide.topAnchor),
            panelLabel.bottomAnchor.constraint(equalTo: panelScroll.contentLayoutGuide.bottomAnchor),
            panelLabel.widthAnchor.constraint(equalTo: panelScroll.frameLayoutGuide.widthAnchor),
        ])

        // The panel is as tall as its text while that fits, and as tall as
        // the limit once it does not: the height it would take from the text
        // is the stronger wish, the limit is what is left when the text is
        // longer, and the view scrolls the part it cannot show. Both are
        // constraints, so the row measured before it is laid out and the row
        // drawn come out the same height.
        let fits = panelScroll.heightAnchor.constraint(equalTo: panelLabel.heightAnchor)
        fits.priority = UILayoutPriority(999)
        fits.isActive = true
        if let maximumBlockHeight {
            panelScroll.heightAnchor.constraint(lessThanOrEqualToConstant: maximumBlockHeight).isActive = true
            let holds = panelScroll.heightAnchor.constraint(equalToConstant: maximumBlockHeight)
            holds.priority = UILayoutPriority(750)
            holds.isActive = true
        }

        for view in [rule as UIView, nameLabel, valueLabel, panel] {
            stack.addArrangedSubview(view)
        }

        configure(section)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(section:)")
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory,
              let section = pendingSection ?? shownSection else { return }
        configure(section)
    }

    /// Restores the position after a growing result rebuilds its row.
    func restoreBlockScroll(to offset: CGFloat) {
        pendingScrollOffset = offset
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let pending = pendingScrollOffset, bounds.width > 0,
              panelScroll.contentSize.height > panelScroll.bounds.height else { return }
        let highest = panelScroll.contentSize.height - panelScroll.bounds.height
        panelScroll.contentOffset = CGPoint(x: 0, y: min(max(0, pending), highest))
        pendingScrollOffset = nil
    }

    func configure(_ section: ToolCallDetail.Section) {
        let textSize = UIApplication.shared.preferredContentSizeCategory
        guard section != shownSection || shownTextSize != textSize else {
            pendingSection = nil
            return
        }
        // 改标签会重置滚动内容及惯性；阅读期间只保留最新一批结果。
        if !measuring, panelScroll.isDragging || panelScroll.isDecelerating {
            pendingSection = section
            return
        }
        pendingSection = nil
        showSection(section)
    }

    private func showSection(_ section: ToolCallDetail.Section) {
        shownSection = section
        shownTextSize = UIApplication.shared.preferredContentSizeCategory
        let hasName = section.name?.isEmpty == false
        nameLabel.text = section.name
        nameLabel.isHidden = !hasName

        let kind = section.kind
        // Blocks are the things that are content; everything else is a line.
        // A command is content too: it sits in a panel of its own, as aimini
        // draws a call's instruction, rather than as a line of the page.
        let isBlock = kind == .code || kind == .diff || kind == .result || kind == .command
        valueLabel.isHidden = isBlock
        panel.isHidden = !isBlock
        if isBlock {
            if measuring, let maximumBlockHeight {
                setSizingText(section.value, cappedAt: maximumBlockHeight)
            } else {
                panelLabel.attributedText = Self.blockText(section, kind: kind)
            }
        } else {
            valueLabel.attributedText = Self.lineText(section, kind: kind)
        }

        // Results are the content worth taking away. Keep arguments as text
        // and expose copying as a custom action for VoiceOver.
        let copies = section.isResult
        copyButton.isHidden = !copies
        copyText = copies ? section.value : nil
        scrollTopPlain?.isActive = !copies
        scrollTopCopy?.isActive = copies
        accessibilityCustomActions = copies
            ? [UIAccessibilityCustomAction(name: String(localized: "Copy")) { [weak self] _ in
                self?.putOnPasteboard() ?? false
            }]
            : nil

        // A result is what the call was for: it gets a hairline above it, so
        // the page says where the arguments end and the answer begins.
        rule.isHidden = !section.isResult
        stack.setCustomSpacing(TraceBody.Style.ruleSpacing, after: rule)
        // A block wants a little more air under its label than a single line.
        stack.setCustomSpacing(
            isBlock ? TraceBody.Style.blockSpacing : TraceBody.Style.labelSpacing,
            after: nameLabel,
        )

        isAccessibilityElement = true
        accessibilityTraits = .staticText
        accessibilityLabel = hasName ? section.name : String(localized: "Details")
        accessibilityValue = section.value
    }

    /// 离屏测高只需足够填满限高面板的行，不构造全文差异着色。
    @objc dynamic private func setSizingText(_ text: String, cappedAt height: CGFloat) {
        let font = TraceBody.Style.blockFont
        let lines = Int(ceil(height / font.lineHeight)) + 2
        panelLabel.numberOfLines = lines
        panelLabel.attributedText = NSAttributedString(
            string: ToolCallDetail.sizingText(text, lines: lines),
            attributes: [.font: font],
        )
    }

    /// A value that is a word or a line, in the face its kind asks for.
    private static func lineText(_ section: ToolCallDetail.Section, kind: ToolCallDetail.Section.Kind) -> NSAttributedString {
        let isMonospaced = kind == .path || kind == .command
        return NSAttributedString(
            string: section.value,
            attributes: [
                .font: isMonospaced ? TraceBody.Style.monospacedValueFont : TraceBody.Style.valueFont,
                .foregroundColor: isMonospaced ? UIColor.secondaryLabel : UIColor.label,
            ],
        )
    }

    /// A value that is a block of text: monospaced, and — for a diff — each
    /// line in the colour it means.
    private static func blockText(
        _ section: ToolCallDetail.Section,
        kind: ToolCallDetail.Section.Kind,
    ) -> NSAttributedString {
        let font = TraceBody.Style.blockFont
        guard kind == .diff else {
            return NSAttributedString(
                string: section.value,
                attributes: [.font: font, .foregroundColor: UIColor.label],
            )
        }
        let result = NSMutableAttributedString(
            string: section.value,
            attributes: [.font: font, .foregroundColor: UIColor.label],
        )
        let text = section.value as NSString
        result.beginEditing()
        defer { result.endEditing() }
        text.enumerateSubstrings(
            in: NSRange(location: 0, length: text.length),
            options: [.byLines, .substringNotRequired],
        ) { _, line, _, _ in
            guard line.length > 0 else { return }
            let first = text.character(at: line.location)
            let colour: UIColor
            switch first {
            case 43, 45: // 加号或减号
                if line.length >= 3, text.character(at: line.location + 1) == first,
                   text.character(at: line.location + 2) == first {
                    colour = .secondaryLabel
                } else {
                    colour = first == 43 ? .systemGreen : .systemRed
                }
            case 64 where line.length >= 2 && text.character(at: line.location + 1) == 64:
                colour = .systemTeal
            default:
                return
            }
            result.addAttribute(.foregroundColor, value: colour, range: line)
        }
        return result
    }
    /// Copies the visible result and gives brief visual and spoken feedback.
    @discardableResult
    @objc dynamic private func putOnPasteboard() -> Bool {
        guard let text = copyText else { return false }
        UIPasteboard.general.string = text
        copyButton.configuration?.image = UIImage(systemName: "checkmark")
        copyButton.accessibilityLabel = String(localized: "Copied")
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
        copyReset?.cancel()
        let reset = DispatchWorkItem { [weak self] in
            self?.copyButton.configuration?.image = UIImage(systemName: "doc.on.doc")
            self?.copyButton.accessibilityLabel = String(localized: "Copy")
        }
        copyReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: reset)
        return true
    }
}

/// A block's text in a scroll view of its own. A scroll view with nothing
/// below the fold still takes the pan, which would stop the transcript under
/// the finger over every panel; this one begins to scroll only when there is
/// something to reach, and leaves the drag to the transcript otherwise.
final class BlockScrollView: UIScrollView, UIScrollViewDelegate {
    /// 内层拖动时外层列表的手势可能完全空闲，须单独识别当前阅读面板。
    @objc dynamic private(set) static weak var activeReader: BlockScrollView?

    @objc dynamic var isReading: Bool {
        isTracking || isDragging || isDecelerating
    }

    var onScrolled: ((CGFloat) -> Void)?
    var onInteractionEnded: (() -> Void)?
    @objc dynamic var onReadingEnded: (() -> Void)?
    @objc dynamic var onViewportLayout: (() -> Void)?

    func scrollViewWillBeginDragging(_: UIScrollView) {
        Self.activeReader = self
    }

    func scrollViewDidEndDragging(_: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { endReading() }
    }

    func scrollViewDidEndDecelerating(_: UIScrollView) {
        endReading()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            if Self.activeReader === self { Self.activeReader = nil }
        } else {
            onInteractionEnded?()
        }
    }

    @objc dynamic private func endReading() {
        if Self.activeReader === self { Self.activeReader = nil }
        onReadingEnded?()
        onInteractionEnded?()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        onScrolled?(scrollView.contentOffset.y)
    }

    /// A block with more text than the panel shows takes the drag; one that
    /// fits leaves it to the transcript under it.
    override func layoutSubviews() {
        super.layoutSubviews()
        let next = contentSize.height > bounds.height + 0.5
        if isScrollEnabled != next { isScrollEnabled = next }
        onViewportLayout?()
    }

    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer === panGestureRecognizer else {
            return super.gestureRecognizerShouldBegin(recognizer)
        }
        return contentSize.height > bounds.height + 0.5
    }
}
