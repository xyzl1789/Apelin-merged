import UIKit

/// 输入框上方的一叠小卡片：其它会话里正在等读者的一件事，一个审批或一个问题。
/// 一行一条，最多五条，前面的被隐藏、跳过、回答或完成后，排队的那条补上。
/// 文字先是「审批或者提问：」，再是会话标题；右侧两个按钮：隐藏与跳转。
final class ComposerAsksBar: UIView {
    /// 隐藏这一条。隐藏按审批编号记，同一条不再出现。
    var onHide: ((AskOnHold) -> Void)?
    /// 跳到这条的会话。
    var onOpen: ((AskOnHold) -> Void)?
    /// 回到刚才离开的会话。
    var onReturn: (() -> Void)?
    /// 处理完后留在当前会话，收起那一行。
    var onStay: (() -> Void)?

    /// 五条之外的不显示，排队等着。
    static let maximumRows = 5

    private let stack = UIStackView()
    private var items: [AskOnHold] = []
    /// 刚处理完的那一条：显示成「已处理」，并让读者选留在当前或回去。
    private var handledTitle: String?
    private var returnTitle: String?
    private var returnRow: UIControl?
    /// 行高按字号算，`preferredHeight` 给输入区排版用。
    private(set) var preferredHeight: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        layer.borderWidth = 1 / UIScreen.main.scale
        layer.borderColor = UIColor.separator.cgColor
        clipsToBounds = true

        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    /// 显示这些条目（已按等待时间排序、已去掉隐藏的）与返回原会话的那一行。
    func show(_ items: [AskOnHold], returnTo title: String?) {
        let shown = Array(items.prefix(Self.maximumRows))
        guard shown != self.items || title != returnTitle || handledTitle != nil else { return }
        self.items = shown
        returnTitle = title
        handledTitle = nil
        rebuild()
    }

    /// 刚处理完的一条：一行「已处理：标题」，加「留在当前」「返回原会话」。
    func showHandled(_ title: String?, returnTo back: String?) {
        guard handledTitle != title || returnTitle != back else { return }
        handledTitle = title
        returnTitle = back
        items = []
        rebuild()
    }

    /// 有卡片，或者有一行「返回原会话」。
    var hasContent: Bool { handledTitle != nil || !items.isEmpty || returnTitle != nil }

    private func rebuild() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let handledTitle {
            stack.addArrangedSubview(handledRow(title: handledTitle))
        } else {
            for item in items {
                stack.addArrangedSubview(row(for: item))
            }
            if let returnTitle {
                let back = backRow(title: returnTitle)
                returnRow = back
                stack.addArrangedSubview(back)
            } else {
                returnRow = nil
            }
        }
        let fitting = stack.systemLayoutSizeFitting(
            CGSize(width: bounds.width > 0 ? bounds.width - 20 : 320, height: 0),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel,
        )
        preferredHeight = max(0, fitting.height + 12)
        isHidden = stack.arrangedSubviews.isEmpty
        invalidateIntrinsicContentSize()
        superview?.setNeedsLayout()
    }

    private func row(for item: AskOnHold) -> UIView {
        let row = UIControl()
        row.backgroundColor = .clear
        row.layer.cornerRadius = 8
        row.accessibilityLabel = item.accessibilityLabel
        row.accessibilityTraits = .button
        row.isAccessibilityElement = false

        let symbol = UIImageView(image: UIImage(systemName: item.isQuestion ? "questionmark.bubble" : "checkmark.bubble"))
        symbol.tintColor = .tintColor
        symbol.contentMode = .center
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote, scale: .medium)
        symbol.setContentHuggingPriority(.required, for: .horizontal)

        let label = UILabel()
        label.text = item.label
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let hide = iconButton("xmark.circle.fill", label: String(localized: "Hide"))
        hide.addAction(UIAction { [weak self] _ in self?.onHide?(item) }, for: .touchUpInside)
        let open = iconButton("arrow.uturn.forward.circle.fill", label: String(localized: "Go to the conversation"))
        open.addAction(UIAction { [weak self] _ in self?.onOpen?(item) }, for: .touchUpInside)

        let line = UIStackView(arrangedSubviews: [symbol, label, hide, open])
        line.axis = .horizontal
        line.alignment = .center
        line.spacing = 8
        line.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 4),
            line.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -2),
            line.topAnchor.constraint(equalTo: row.topAnchor, constant: 4),
            line.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -4),
            line.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
        ])
        row.addAction(UIAction { [weak self] _ in self?.onOpen?(item) }, for: .primaryActionTriggered)
        return row
    }

    private func handledRow(title: String) -> UIView {
        let row = UIStackView()
        row.axis = .vertical
        row.spacing = 4

        let label = UILabel()
        label.text = String(localized: "Handled: \(title)")
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail

        let stay = UIButton(type: .system)
        stay.setTitle(String(localized: "Stay here"), for: .normal)
        stay.titleLabel?.font = .preferredFont(forTextStyle: .caption1)
        stay.addAction(UIAction { [weak self] _ in self?.onStay?() }, for: .touchUpInside)

        let back = UIButton(type: .system)
        back.setTitle(String(localized: "Back to the original conversation"), for: .normal)
        back.titleLabel?.font = .preferredFont(forTextStyle: .caption1)
        back.addAction(UIAction { [weak self] _ in self?.onReturn?() }, for: .touchUpInside)

        let buttons = UIStackView(arrangedSubviews: [stay, back])
        buttons.axis = .horizontal
        buttons.alignment = .center
        buttons.spacing = 12

        row.addArrangedSubview(label)
        row.addArrangedSubview(buttons)
        return row
    }

    private func backRow(title: String) -> UIControl {
        let row = UIControl()
        row.accessibilityLabel = String(localized: "Back to the conversation you came from")
        row.accessibilityTraits = .button
        row.addAction(UIAction { [weak self] _ in self?.onReturn?() }, for: .primaryActionTriggered)

        let symbol = UIImageView(image: UIImage(systemName: "arrow.backward.circle"))
        symbol.tintColor = .secondaryLabel
        symbol.contentMode = .center

        let label = UILabel()
        label.text = String(localized: "Back to \(title)")
        label.font = .preferredFont(forTextStyle: .caption1)
        label.textColor = .secondaryLabel
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail

        let line = UIStackView(arrangedSubviews: [symbol, label])
        line.axis = .horizontal
        line.alignment = .center
        line.spacing = 8
        line.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 4),
            line.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -4),
            line.topAnchor.constraint(equalTo: row.topAnchor, constant: 2),
            line.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -2),
        ])
        return row
    }

    private func iconButton(_ name: String, label: String) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: name), for: .normal)
        button.tintColor = .secondaryLabel
        button.accessibilityLabel = label
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        return button
    }
}