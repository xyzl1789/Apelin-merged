import ApelinProtocol
import Then
import UIKit

/// 输出格式紧跟应用模板；辅助功能字号下纵向排列，保留分段控件各自的语义。
final class ProjectOutputFormatCell: UITableViewCell {
    private let titleLabel = UILabel().then {
        $0.text = String(localized: "Output")
        $0.font = .preferredFont(forTextStyle: .body)
        $0.adjustsFontForContentSizeCategory = true
        $0.numberOfLines = 0
        $0.setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    private let control = UISegmentedControl(items: [".deb", ".ipa"]).then {
        $0.accessibilityLabel = String(localized: "Output")
        $0.setContentHuggingPriority(.required, for: .horizontal)
    }
    private let stack = UIStackView().then {
        $0.spacing = 12
        $0.translatesAutoresizingMaskIntoConstraints = false
    }
    private let formats: [ProjectOutputFormat] = [.deb, .ipa]
    private let onSelect: (ProjectOutputFormat) -> Void

    init(onSelect: @escaping (ProjectOutputFormat) -> Void) {
        self.onSelect = onSelect
        super.init(style: .default, reuseIdentifier: nil)
        selectionStyle = .none
        isAccessibilityElement = false
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(control)
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        control.addAction(UIAction { [weak self] _ in
            guard let self, formats.indices.contains(control.selectedSegmentIndex) else { return }
            onSelect(formats[control.selectedSegmentIndex])
        }, for: .valueChanged)
        updateLayoutAxis()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("使用 init(onSelect:)") }

    func setFormat(_ format: ProjectOutputFormat) {
        if let index = formats.firstIndex(of: format), control.selectedSegmentIndex != index {
            control.selectedSegmentIndex = index
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory { updateLayoutAxis() }
    }

    private func updateLayoutAxis() {
        let accessibility = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        stack.axis = accessibility ? .vertical : .horizontal
        stack.alignment = accessibility ? .fill : .center
    }
}
