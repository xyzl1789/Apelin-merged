import UIKit

/// 原版 DesktopPetSliderCell 的布局与连续值回调；值文本保持原版 pt/fps。
@MainActor
final class PetHUDSliderCell: UITableViewCell {
    private let titleLabel = UILabel()
    private let valueLabel = UILabel()
    private let slider = UISlider()
    @objc private dynamic var step: Float = 1
    @objc private dynamic var onChange: ((Float) -> Void)?
    @objc dynamic var isTrackingValue: Bool { slider.isTracking }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        clipsToBounds = false
        contentView.clipsToBounds = false
        titleLabel.font = .preferredFont(forTextStyle: .body)
        valueLabel.font = .preferredFont(forTextStyle: .subheadline)
        valueLabel.textColor = .secondaryLabel
        valueLabel.textAlignment = .right
        let topRow = UIStackView(arrangedSubviews: [titleLabel, valueLabel])
        topRow.axis = .horizontal
        topRow.spacing = 8
        slider.isContinuous = true
        slider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
        let stack = UIStackView(arrangedSubviews: [topRow, slider])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.layoutMarginsGuide.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: contentView.layoutMarginsGuide.bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(style:reuseIdentifier:)") }

    @objc dynamic func configure(title: String, valueText: String, value: Float, min: Float, max: Float, step: Float, onChange: @escaping (Float) -> Void) {
        titleLabel.text = title
        valueLabel.text = valueText
        self.step = step
        self.onChange = onChange
        slider.minimumValue = min
        slider.maximumValue = max
        if abs(slider.value - value) > 0.01, !slider.isTracking { slider.value = value }
        slider.accessibilityLabel = title
        slider.accessibilityValue = valueText
    }

    @objc private dynamic func sliderChanged() {
        let stepped = (slider.value / step).rounded() * step
        slider.setValue(stepped, animated: false)
        // 保留跟踪中的现有 cell；回读快照之前先同步原版值文字。
        let text: String
        if slider.maximumValue == 100 { text = "\(Int(stepped))%" }
        else { text = "\(Int(stepped)) \(slider.maximumValue == 144 ? "pt" : "fps")" }
        valueLabel.text = text
        slider.accessibilityValue = text
        onChange?(stepped)
    }
}
