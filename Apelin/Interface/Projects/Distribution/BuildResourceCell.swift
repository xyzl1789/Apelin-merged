import UIKit

@MainActor
final class BuildResourceCell: UITableViewCell {
    static let reuseID = "BuildWorkflowResources"

    private let cpuTitle = UILabel()
    private let cpuValue = UILabel()
    private let cpuProgress = UIProgressView(progressViewStyle: .default)
    private let memoryTitle = UILabel()
    private let memoryValue = UILabel()
    private let memoryProgress = UIProgressView(progressViewStyle: .default)

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        cpuTitle.text = String(localized: String.LocalizationValue("CPU"))
        memoryTitle.text = String(localized: String.LocalizationValue("RAM"))
        for label in [cpuTitle, cpuValue, memoryTitle, memoryValue] {
            label.font = .preferredFont(forTextStyle: .footnote)
            label.adjustsFontForContentSizeCategory = true
        }
        cpuTitle.textColor = .secondaryLabel
        memoryTitle.textColor = .secondaryLabel
        cpuValue.font = .monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .regular)
        memoryValue.font = cpuValue.font
        cpuValue.textAlignment = .right
        memoryValue.textAlignment = .right
        cpuProgress.progressTintColor = .systemBlue
        memoryProgress.progressTintColor = .systemOrange
        cpuProgress.trackTintColor = .tertiarySystemFill
        memoryProgress.trackTintColor = .tertiarySystemFill

        let cpuLine = UIStackView(arrangedSubviews: [cpuTitle, UIView(), cpuValue])
        let memoryLine = UIStackView(arrangedSubviews: [memoryTitle, UIView(), memoryValue])
        let stack = UIStackView(arrangedSubviews: [cpuLine, cpuProgress, memoryLine, memoryProgress])
        stack.axis = .vertical
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
            cpuProgress.heightAnchor.constraint(equalToConstant: 4),
            memoryProgress.heightAnchor.constraint(equalToConstant: 4),
        ])
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "System Resources")
        accessibilityTraits = .updatesFrequently
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(style:reuseIdentifier:)") }

    func show(_ sample: BuildResourceSample?) {
        guard let sample else {
            cpuValue.text = "—"
            memoryValue.text = "—"
            cpuProgress.setProgress(0, animated: false)
            memoryProgress.setProgress(0, animated: false)
            accessibilityValue = "—"
            return
        }
        if let cpu = sample.cpuPercent {
            cpuValue.text = "\(Int(cpu.rounded()))%"
            cpuProgress.setProgress(Float(cpu / 100), animated: window != nil && !UIAccessibility.isReduceMotionEnabled)
        } else {
            cpuValue.text = "—"
            cpuProgress.setProgress(0, animated: false)
        }
        memoryValue.text = sample.memoryDescription
        memoryProgress.setProgress(Float(sample.memoryFraction), animated: window != nil && !UIAccessibility.isReduceMotionEnabled)
        accessibilityValue = "\(String(localized: String.LocalizationValue("CPU"))) \(cpuValue.text ?? "—"), \(String(localized: String.LocalizationValue("RAM"))) \(sample.memoryDescription)"
    }
}
