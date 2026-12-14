import UIKit

@MainActor
final class BuildWorkflowLogCell: UITableViewCell, UITextViewDelegate {
    static let reuseID = "BuildWorkflowLog"
    private static let panelHeight: CGFloat = 300
    private static let controlsHeight: CGFloat = 44
    static let estimatedHeight = panelHeight + controlsHeight + 6 + 8 + 4
    private let panel = UIView()
    // Use TextKit 1 explicitly: line fragments drive the gutter and error jumps.
    private let log = UITextView(usingTextLayoutManager: false)
    private let gutter = BuildLogGutter(frame: .zero)
    private var attempt: UUID?
    private lazy var latest = UIButton(configuration: button(String(localized: "Back to Latest"), icon: "arrow.down"), primaryAction: UIAction { [weak self] _ in
        self?.resumeFollowing()
    })
    private lazy var nextError = UIButton(configuration: button(String(localized: "Next Error"), icon: "exclamationmark.circle"), primaryAction: UIAction { [weak self] _ in
        self?.jumpToNextError()
    })
    private let empty = UILabel()
    private var queued: [BuildWorkflowLog.Line] = []
    private var displayed: [BuildWorkflowLog.Line] = []
    private var ranges: [NSRange] = []
    private var refresh: Task<Void, Never>?
    private var follows = true
    private var updating = false
    private var needsTailLayout = false
    private var focusedNumber: Int?
    private var focusedRange: NSRange?
    private var errors: [Int] = []

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        isAccessibilityElement = false
        panel.backgroundColor = .tertiarySystemFill
        panel.layer.cornerRadius = 10
        panel.clipsToBounds = true
        log.backgroundColor = .clear
        log.isEditable = false
        log.isSelectable = true
        log.alwaysBounceVertical = true
        log.contentInsetAdjustmentBehavior = .never
        log.layoutManager.limitsLayoutForSuspiciousContents = true
        log.textContainerInset = UIEdgeInsets(top: 10, left: 44, bottom: 10, right: 10)
        log.textContainer.lineFragmentPadding = 0
        log.delegate = self
        gutter.log = log
        gutter.isAccessibilityElement = false
        gutter.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapLineNumber(_:))))
        let controls = UIStackView(arrangedSubviews: [UIView(), nextError, latest])
        controls.spacing = 6
        controls.alignment = .center
        let stack = UIStackView(arrangedSubviews: [panel, controls])
        stack.axis = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        log.translatesAutoresizingMaskIntoConstraints = false
        gutter.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        panel.addSubview(log)
        panel.addSubview(gutter)
        empty.text = String(localized: "No Logs")
        empty.font = .preferredFont(forTextStyle: .footnote)
        empty.adjustsFontForContentSizeCategory = true
        empty.textColor = .secondaryLabel
        empty.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(empty)
        NSLayoutConstraint.activate([
            empty.centerXAnchor.constraint(equalTo: panel.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: panel.centerYAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            panel.heightAnchor.constraint(equalToConstant: Self.panelHeight),
            controls.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.controlsHeight),
            latest.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.controlsHeight),
            nextError.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.controlsHeight),
            log.topAnchor.constraint(equalTo: panel.topAnchor),
            log.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            log.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            log.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            gutter.topAnchor.constraint(equalTo: panel.topAnchor),
            gutter.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            gutter.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            gutter.widthAnchor.constraint(equalToConstant: 40),
        ])
        updateControls()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(style:reuseIdentifier:)") }

    override func prepareForReuse() {
        super.prepareForReuse()
        attempt = nil
        resetLog()
    }

    @objc private dynamic func resetLog() {
        refresh?.cancel()
        refresh = nil
        queued = []
        displayed = []
        errors = []
        ranges = []
        focusedNumber = nil
        focusedRange = nil
        gutter.lines = []
        updating = true
        log.text = ""
        log.selectedRange = NSRange(location: 0, length: 0)
        log.setContentOffset(.zero, animated: false)
        updating = false
        follows = true
        needsTailLayout = false
        gutter.setNeedsDisplay()
        updateControls()
    }

    func show(_ lines: [BuildWorkflowLog.Line], attempt: UUID) {
        if self.attempt != attempt {
            resetLog()
            self.attempt = attempt
        }
        // Swift Array equality on every streamed line would scan the whole window.
        guard queued.first?.number != lines.first?.number || queued.last?.number != lines.last?.number else { return }
        queued = lines
        applyLog()
    }

    @objc private dynamic func scheduleRefresh() {
        guard refresh == nil, log.selectedRange.length == 0 else { return }
        refresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self else { return }
            refresh = nil
            applyLog()
        }
    }

    @objc private dynamic func applyLog() {
        guard log.bounds.width > log.textContainerInset.left + log.textContainerInset.right,
              log.selectedRange.length == 0, !log.isDragging, !log.isDecelerating
        else { return }
        guard displayed.first?.number != queued.first?.number || displayed.last?.number != queued.last?.number else { return }
        let offset = log.contentOffset
        let pinnedLine = follows ? nil : firstVisibleLine()
        let oldEnd = displayed.count
        let appending = !displayed.isEmpty && displayed.first?.number == queued.first?.number && oldEnd <= queued.count
        updating = true
        clearHighlight()
        if !appending {
            ranges.removeAll(keepingCapacity: true)
            errors.removeAll(keepingCapacity: true)
        }
        let start = appending ? oldEnd : 0
        let added = NSMutableAttributedString(string: "")
        let storageLength = appending ? log.textStorage.length : 0
        let preferred = UIFont.preferredFont(forTextStyle: .footnote)
        let font = UIFont.monospacedSystemFont(ofSize: preferred.pointSize, weight: .regular)
        for index in start..<queued.count {
            let line = queued[index]
            let color: UIColor
            switch line.tone {
            case .normal: color = .label
            case .warning: color = .systemOrange
            case .error: color = .systemRed
            }
            let text = NSAttributedString(string: line.text + "\n", attributes: [.font: font, .foregroundColor: color])
            ranges.append(NSRange(location: storageLength + added.length, length: text.length))
            if line.tone == .error { errors.append(index) }
            added.append(text)
        }
        if appending { log.textStorage.append(added) } else { log.textStorage.setAttributedString(added) }
        displayed = queued
        gutter.lines = displayed.indices.map { index in
            let line = displayed[index]
            return (ranges[index].location, line.number, line.tone == .error)
        }
        log.layoutManager.ensureLayout(for: log.textContainer)
        if follows {
            needsTailLayout = true
            scrollToBottom()
            setNeedsLayout()
        } else if !appending, let pinnedLine,
                  let index = displayed.firstIndex(where: { $0.number >= pinnedLine.number }), let bounds = lineRect(index) {
            log.setContentOffset(CGPoint(x: 0, y: max(0, min(bottom, bounds.minY + pinnedLine.offset))), animated: false)
        } else {
            log.setContentOffset(CGPoint(x: offset.x, y: max(0, min(bottom, offset.y))), animated: false)
        }
        if let focusedNumber, let index = displayed.firstIndex(where: { $0.number == focusedNumber }) {
            mark(index)
        }
        updating = false
        gutter.setNeedsDisplay()
        updateControls()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The cell provider can supply text before the first sizing pass.
        if !updating { applyLog() }
        if needsTailLayout, log.bounds.height > 0 {
            needsTailLayout = false
            if follows { scrollToBottom() }
        }
        gutter.setNeedsDisplay()
    }

    private var bottom: CGFloat { max(0, log.contentSize.height - log.bounds.height) }

    @objc private dynamic func scrollToBottom() {
        log.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
    }

    @objc private dynamic func resumeFollowing() {
        follows = true
        focusedNumber = nil
        updating = true
        clearHighlight()
        log.selectedRange = NSRange(location: 0, length: 0)
        updating = false
        applyLog()
        scrollToBottom()
        updateControls()
    }

    @objc private dynamic func jumpToNextError() {
        guard !errors.isEmpty else { return }
        let index = focusedNumber.flatMap { focused in errors.first(where: { displayed[$0].number > focused }) } ?? errors[0]
        jump(to: index)
    }

    @objc private dynamic func tapLineNumber(_ gesture: UITapGestureRecognizer) {
        let y = gesture.location(in: log).y
        guard let index = errors.first(where: { index in
            guard let rect = lineRect(index) else { return false }
            return y >= rect.minY && y < rect.maxY
        }) else { return }
        jump(to: index)
    }

    @objc private dynamic func jump(to index: Int) {
        guard let bounds = lineRect(index) else { return }
        follows = false
        updating = true
        log.selectedRange = NSRange(location: 0, length: 0)
        clearHighlight()
        focusedNumber = displayed[index].number
        mark(index)
        log.setContentOffset(CGPoint(x: 0, y: max(0, min(bottom, bounds.midY - log.bounds.height / 2))), animated: false)
        updating = false
        gutter.setNeedsDisplay()
        updateControls()
        scheduleRefresh()
    }

    private func firstVisibleLine() -> (number: Int, offset: CGFloat)? {
        let point = CGPoint(x: 0, y: max(0, log.contentOffset.y - log.textContainerInset.top))
        guard !ranges.isEmpty else { return nil }
        let glyph = log.layoutManager.glyphIndex(for: point, in: log.textContainer)
        guard glyph < log.layoutManager.numberOfGlyphs else { return nil }
        let character = log.layoutManager.characterIndexForGlyph(at: glyph)
        guard let index = ranges.lastIndex(where: { $0.location <= character }), let rect = lineRect(index) else { return nil }
        return (displayed[index].number, log.contentOffset.y - rect.minY)
    }

    private func lineRect(_ index: Int) -> CGRect? {
        guard ranges.indices.contains(index) else { return nil }
        let glyphs = log.layoutManager.glyphRange(forCharacterRange: ranges[index], actualCharacterRange: nil)
        return log.layoutManager.boundingRect(forGlyphRange: glyphs, in: log.textContainer)
            .offsetBy(dx: log.textContainerInset.left, dy: log.textContainerInset.top)
    }

    @objc private dynamic func mark(_ index: Int) {
        let range = ranges[index]
        log.textStorage.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.32), range: range)
        focusedRange = range
    }

    @objc private dynamic func clearHighlight() {
        guard let range = focusedRange else { return }
        focusedRange = nil
        log.textStorage.removeAttribute(.backgroundColor, range: range)
    }

    @objc private dynamic func updateControls() {
        empty.isHidden = !displayed.isEmpty
        latest.isHidden = follows && log.selectedRange.length == 0
        nextError.isHidden = errors.isEmpty
    }

    func scrollViewDidScroll(_: UIScrollView) {
        gutter.setNeedsDisplay()
        if !updating, log.isDragging || log.isDecelerating {
            follows = bottom - log.contentOffset.y < 12
        }
        updateControls()
    }

    func scrollViewDidEndDragging(_: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scheduleRefresh() }
    }

    func scrollViewDidEndDecelerating(_: UIScrollView) { scheduleRefresh() }

    func textViewDidChangeSelection(_: UITextView) {
        guard !updating else { return }
        updateControls()
        if log.selectedRange.length == 0 { scheduleRefresh() }
    }

    private func button(_ title: String, icon: String) -> UIButton.Configuration {
        var config = UIButton.Configuration.tinted()
        config.title = title
        config.image = UIImage(systemName: icon)
        config.imagePadding = 4
        config.buttonSize = .small
        config.cornerStyle = .capsule
        return config
    }
}

/// Draw only visible first fragments; wrapped text and selection never contain numbers.
private final class BuildLogGutter: UIView {
    @objc dynamic weak var log: UITextView?
    var lines: [(offset: Int, number: Int, isError: Bool)] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(frame:)") }

    override func draw(_ rect: CGRect) {
        guard let log, !lines.isEmpty, log.textContainer.size.width > 0 else { return }
        let manager = log.layoutManager
        let y = log.textContainerInset.top - log.contentOffset.y
        let visible = CGRect(x: 0, y: max(0, rect.minY - y), width: log.textContainer.size.width, height: rect.height)
        let glyphs = manager.glyphRange(forBoundingRect: visible, in: log.textContainer)
        let preferred = UIFont.preferredFont(forTextStyle: .caption2)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: preferred.pointSize, weight: .regular),
            .foregroundColor: UIColor.secondaryLabel,
        ]
        manager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, fragment, _ in
            guard fragment.location < manager.numberOfGlyphs else { return }
            let character = manager.characterIndexForGlyph(at: fragment.location)
            guard let index = self.index(of: character) else { return }
            let number = String(self.lines[index].number) as NSString
            var style = attributes
            if self.lines[index].isError { style[.foregroundColor] = UIColor.systemRed }
            let width = number.size(withAttributes: style).width
            number.draw(at: CGPoint(x: self.bounds.width - width - 3, y: used.minY + y), withAttributes: style)
        }
    }

    private func index(of offset: Int) -> Int? {
        var low = 0
        var high = lines.count
        while low < high {
            let middle = low + (high - low) / 2
            if lines[middle].offset < offset { low = middle + 1 } else { high = middle }
        }
        return low < lines.count && lines[low].offset == offset ? low : nil
    }
}
