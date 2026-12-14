import ApelinCore
import UIKit

/// 搜索条持有一次全会话快照，当前焦点由消息、出现序号和 UTF-16 区间共同确定。
@MainActor
final class ChatInlineSearch {
    typealias Match = ChatSearchResults.Match

    enum Notice {
        case wrappedToFirst
        case wrappedToLast

        var text: String {
            switch self {
            case .wrappedToFirst: String(localized: "Wrapped to the first result")
            case .wrappedToLast: String(localized: "Wrapped to the last result")
            }
        }
    }

    private(set) var isActive = false
    private(set) var query = ""
    private(set) var results: ChatSearchResults?
    private(set) var currentIndex: Int?
    private(set) var isSearching = false
    var onUpdate: (() -> Void)?
    var onNavigate: ((Match) -> Void)?
    var onNotice: ((String) -> Void)?

    var current: Match? {
        guard let currentIndex else { return nil }
        return results?.match(at: currentIndex)
    }

    var hasResults: Bool { (results?.count ?? 0) > 0 }

    var counterText: String? {
        guard let index = currentIndex, let results else { return nil }
        return "\(index + 1)/\(results.count)"
    }

    func activate() { isActive = true }

    func deactivate() {
        isActive = false
        begin("")
    }

    func begin(_ text: String) {
        query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        results = nil
        currentIndex = nil
        isSearching = !query.isEmpty
        onUpdate?()
    }

    func accept(_ snapshot: ChatSearchResults?) {
        let previous = current
        let oldIndex = currentIndex ?? 0
        results = snapshot
        isSearching = false
        if let snapshot, snapshot.count > 0 {
            currentIndex = previous.flatMap { snapshot.position(of: $0) } ?? min(oldIndex, snapshot.count - 1)
        } else {
            currentIndex = nil
        }
        onUpdate?()
    }

    func next() { step(forward: true) }
    func previous() { step(forward: false) }

    private func step(forward: Bool) {
        guard let count = results?.count, count > 0 else { return }
        let index = currentIndex ?? 0
        let moved = index + (forward ? 1 : -1)
        currentIndex = (moved + count) % count
        if moved < 0 || moved == count {
            let text = (forward ? Notice.wrappedToFirst : Notice.wrappedToLast).text
            onNotice?(text)
            if UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(notification: .announcement, argument: text)
            }
        }
        onUpdate?()
        if let current { onNavigate?(current) }
    }
}

/// 搜索条本身：查询框、计数、上/下、完成，挂在聊天页顶部（导航栏下），
/// 打开时收起输入框。样式照 Minis 的 ChatSearchBar。
final class ChatInlineSearchBar: UIView {
    let field = UITextField()
    private let counterLabel = UILabel()
    private let activity = UIActivityIndicatorView(style: .medium)
    private let previousButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let doneButton = UIButton(type: .system)
    private let noticeLabel = UILabel()
    private let noticeBackground = UIView()

    var onQueryChange: ((String) -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onDone: (() -> Void)?

    init() {
        super.init(frame: .zero)
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous

        field.placeholder = String(localized: "Search this chat")
        field.clearButtonMode = .whileEditing
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.returnKeyType = .search
        field.font = .preferredFont(forTextStyle: .body)
        field.accessibilityIdentifier = "chatSearchField"
        field.addTarget(self, action: #selector(fieldChanged), for: .editingChanged)
        field.addTarget(self, action: #selector(fieldSubmitted), for: .editingDidEndOnExit)
        addSubview(field)

        counterLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        counterLabel.textColor = .secondaryLabel
        counterLabel.accessibilityIdentifier = "chatSearchCounter"
        addSubview(counterLabel)

        activity.hidesWhenStopped = true
        addSubview(activity)

        let config = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        previousButton.setImage(UIImage(systemName: "chevron.up", withConfiguration: config), for: .normal)
        previousButton.accessibilityLabel = String(localized: "Previous Result")
        previousButton.accessibilityIdentifier = "chatSearchPrevious"
        previousButton.addTarget(self, action: #selector(previousPressed), for: .touchUpInside)
        addSubview(previousButton)

        nextButton.setImage(UIImage(systemName: "chevron.down", withConfiguration: config), for: .normal)
        nextButton.accessibilityLabel = String(localized: "Next Result")
        nextButton.accessibilityIdentifier = "chatSearchNext"
        nextButton.addTarget(self, action: #selector(nextPressed), for: .touchUpInside)
        addSubview(nextButton)

        doneButton.setTitle(String(localized: "Done"), for: .normal)
        doneButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        doneButton.accessibilityIdentifier = "chatSearchDone"
        doneButton.addTarget(self, action: #selector(donePressed), for: .touchUpInside)
        addSubview(doneButton)

        // 到头绕回的短提示，照 Minis 的 noticeView：黑胶囊，1.6s 消失。
        noticeBackground.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        noticeBackground.layer.cornerRadius = 14
        noticeBackground.isHidden = true
        noticeBackground.isUserInteractionEnabled = false
        noticeBackground.isAccessibilityElement = false
        noticeLabel.font = .preferredFont(forTextStyle: .footnote)
        noticeLabel.textColor = .white
        noticeBackground.addSubview(noticeLabel)
        addSubview(noticeBackground)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    @objc private func fieldChanged() {
        guard field.markedTextRange == nil else { return }
        onQueryChange?(field.text ?? "")
    }

    /// Return = 下一个结果，键盘不收（正在逐条看结果）。
    @objc private func fieldSubmitted() {
        field.becomeFirstResponder()
        onNext?()
    }

    @objc private func nextPressed() { onNext?() }
    @objc private func previousPressed() { onPrevious?() }
    @objc private func donePressed() { onDone?() }

    func showNotice(_ text: String) {
        noticeLabel.text = text
        noticeBackground.isHidden = false
        alpha = 1
        UIView.animate(withDuration: 0.2) { self.noticeBackground.alpha = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let self else { return }
            UIView.animate(
                withDuration: 0.2,
                animations: { self.noticeBackground.alpha = 0 },
            ) { _ in
                self.noticeBackground.isHidden = true
            }
        }
    }

    func update(counter: String?, hasResults: Bool, busy: Bool = false) {
        if busy { activity.startAnimating() } else { activity.stopAnimating() }
        counterLabel.text = busy ? nil : (counter ?? String(localized: "No results"))
        counterLabel.isHidden = busy || (counter == nil && (field.text ?? "").isEmpty)
        setNeedsLayout()
        previousButton.isEnabled = hasResults
        nextButton.isEnabled = hasResults
        let tint: UIColor = hasResults ? .systemBlue : .tertiaryLabel
        previousButton.tintColor = tint
        nextButton.tintColor = tint
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = bounds.height
        let inset: CGFloat = 10
        doneButton.sizeToFit()
        let doneWidth = doneButton.bounds.width
        doneButton.frame = CGRect(
            x: bounds.maxX - inset - doneWidth,
            y: 0,
            width: doneWidth,
            height: height,
        )
        nextButton.frame = CGRect(x: doneButton.frame.minX - 38, y: 0, width: 36, height: height)
        previousButton.frame = CGRect(x: nextButton.frame.minX - 36, y: 0, width: 36, height: height)
        let counterSize = activity.isAnimating ? CGSize(width: 24, height: 20) : counterLabel.intrinsicContentSize
        counterLabel.frame = CGRect(
            x: previousButton.frame.minX - 6 - counterSize.width,
            y: (height - counterSize.height) / 2,
            width: counterSize.width,
            height: counterSize.height,
        )
        let fieldTrailing = counterLabel.frame.minX - 8
        field.frame = CGRect(x: inset, y: 0, width: max(0, fieldTrailing - inset), height: height)
        activity.center = CGPoint(x: field.frame.maxX + 12, y: height / 2)

        let noticeSize = noticeLabel.intrinsicContentSize
        let noticeWidth = noticeSize.width + 24
        noticeBackground.frame = CGRect(
            x: (bounds.width - noticeWidth) / 2,
            y: bounds.maxY + 8,
            width: noticeWidth,
            height: noticeSize.height + 12,
        )
        noticeLabel.frame = noticeBackground.bounds.insetBy(dx: 12, dy: 6)
    }
}
