import UIKit

@MainActor
final class BuildWorkflowStepCell: UITableViewCell {
    static let reuseID = "BuildWorkflowStep"
    private let chevron = UIImageView()
    private let statusRing = ProgressRing(frame: .zero)
    private let name = UILabel()
    private let duration = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        chevron.contentMode = .center
        chevron.tintColor = .secondaryLabel
        chevron.preferredSymbolConfiguration = .init(textStyle: .caption1, scale: .small)
        name.font = .preferredFont(forTextStyle: .body)
        name.adjustsFontForContentSizeCategory = true
        name.numberOfLines = 0
        duration.textColor = .secondaryLabel
        duration.setContentCompressionResistancePriority(.required, for: .horizontal)
        duration.setContentHuggingPriority(.required, for: .horizontal)
        let stack = UIStackView(arrangedSubviews: [chevron, statusRing, name, duration])
        stack.alignment = .center
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        let margins = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            chevron.widthAnchor.constraint(equalToConstant: 14),
            statusRing.widthAnchor.constraint(equalToConstant: ProgressRing.diameter),
            statusRing.heightAnchor.constraint(equalToConstant: ProgressRing.diameter),
        ])
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(style:reuseIdentifier:)") }

    override func prepareForReuse() {
        super.prepareForReuse()
        statusRing.set(.waiting, animated: false)
    }

    @objc dynamic func show(title: String, status: String?, time: String?, symbol: String?, expanded: Bool) {
        name.text = title
        duration.font = .monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .regular)
        duration.text = time
        chevron.image = UIImage(systemName: expanded ? "chevron.down" : "chevron.forward")
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let appearance: ProgressRing.Appearance
        switch symbol {
        case "hourglass":
            statusRing.tintColor = tintColor
            appearance = reduceMotion ? .glyph("hourglass") : .working(0)
        case "checkmark.circle.fill":
            statusRing.tintColor = .systemGreen
            appearance = .glyph("checkmark.circle.fill")
        case "exclamationmark.circle.fill":
            statusRing.tintColor = .systemRed
            appearance = .glyph("exclamationmark.circle.fill")
        case "stop.circle":
            statusRing.tintColor = .secondaryLabel
            appearance = .glyph("stop.circle")
        default:
            appearance = .waiting
        }
        statusRing.set(appearance, animated: window != nil && !UIAccessibility.isReduceMotionEnabled)
        accessibilityTraits = expanded ? [.button, .selected] : .button
        accessibilityLabel = title
        accessibilityValue = [status, time == "—" ? nil : time].compactMap(\.self).joined(separator: ", ")
    }
}
