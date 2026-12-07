import UIKit

/// 滑动时保留原控件；数值标签与 VoiceOver 值同步，提交只回传本项。
@MainActor
final class PetHUDSliderCell: UITableViewCell {
    private let titleLabel = UILabel()
    private let valueLabel = UILabel()
    private let slider = UISlider()
    @objc private dynamic var step: Float = 1
    @objc private dynamic var unit = ""
    @objc private dynamic var onChange: ((Float) -> Void)?
    @objc private dynamic var onCommit: ((Float) -> Void)?
    @objc dynamic var isTrackingValue: Bool { slider.isTracking }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        valueLabel.font = .preferredFont(forTextStyle: .subheadline)
        valueLabel.adjustsFontForContentSizeCategory = true
        valueLabel.textColor = .secondaryLabel
        valueLabel.numberOfLines = 0
        valueLabel.textAlignment = .right
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let labels = UIStackView(arrangedSubviews: [titleLabel, valueLabel])
        labels.axis = .horizontal
        labels.alignment = .firstBaseline
        labels.spacing = 8
        let stack = UIStackView(arrangedSubviews: [labels, slider])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.layoutMarginsGuide.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: contentView.layoutMarginsGuide.bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor)
        ])
        slider.isContinuous = true
        slider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderCommitted), for: [.touchUpInside, .touchUpOutside, .touchCancel])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用 init(style:reuseIdentifier:)") }

    @objc dynamic func configure(title: String, value: Float, lower: Float, upper: Float, step: Float, unit: String,
                   onChange: @escaping (Float) -> Void, onCommit: @escaping (Float) -> Void) {
        titleLabel.text = title
        slider.accessibilityLabel = title
        slider.minimumValue = lower
        slider.maximumValue = upper
        self.step = step
        self.unit = unit
        self.onChange = onChange
        self.onCommit = onCommit
        if !slider.isTracking { slider.value = value }
        updateValueText()
    }

    @objc private dynamic func updateValueText() {
        let text = "\(Int(slider.value.rounded())) \(unit)"
        valueLabel.text = text
        slider.accessibilityValue = text
    }
    @objc private dynamic func sliderChanged() {
        slider.value = min(slider.maximumValue, max(slider.minimumValue, (slider.value / step).rounded() * step))
        updateValueText()
        onChange?(slider.value)
        // VoiceOver 的调节不一定产生 touchUp，非触摸调节也要写入并回读。
        if !slider.isTracking { onCommit?(slider.value) }
    }
    @objc private dynamic func sliderCommitted() { onCommit?(slider.value) }
}
