import SnapKit
import Then
import UIKit

/// Git 页面的切换栏：玻璃胶囊里并排显示带图标和标题的系统按钮。
final class GitGlassTabs: UIView {
    struct Item {
        let title: String
        let symbol: String
    }

    /// Called when the reader picks a segment.
    var onSelect: ((Int) -> Void)?

    private let glass = UIVisualEffectView()
    private let row = UIStackView()
    private var buttons: [UIButton] = []

    init(items: [Item]) {
        super.init(frame: .zero)

        if #available(iOS 26.0, *) {
            glass.effect = UIGlassEffect(style: .regular)
        } else {
            glass.effect = UIBlurEffect(style: .systemThickMaterial)
        }
        glass.layer.cornerRadius = 23
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        glass.contentView.backgroundColor = .clear
        addSubview(glass)
        glass.snp.makeConstraints { make in make.edges.equalToSuperview() }

        row.axis = .horizontal
        row.alignment = .fill
        row.distribution = .fillEqually
        row.spacing = 2
        glass.contentView.addSubview(row)
        row.snp.makeConstraints { make in make.edges.equalToSuperview().inset(4) }

        for (index, item) in items.enumerated() {
            var configuration = UIButton.Configuration.plain()
            configuration.image = GitIcon.image(item.symbol, pointSize: 14)
            configuration.title = item.title
            configuration.imagePadding = GitTheme.Space.xs
            configuration.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
            configuration.background.cornerRadius = 16
            configuration.titleTextAttributesTransformer = .git(GitTheme.labelMedium)
            let button = UIButton(configuration: configuration)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.8
            button.accessibilityLabel = item.title
            button.addAction(UIAction { [weak self] _ in
                self?.select(index)
                self?.onSelect?(index)
            }, for: .touchUpInside)
            buttons.append(button)
            row.addArrangedSubview(button)
        }
        select(0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The selected page is visibly highlighted and spoken as selected.
    func select(_ index: Int) {
        guard buttons.indices.contains(index) else { return }
        for (buttonIndex, button) in buttons.enumerated() {
            let selected = buttonIndex == index
            var configuration = button.configuration
            configuration?.baseForegroundColor = selected ? GitTheme.primary : GitTheme.onSurfaceVariant
            configuration?.background.backgroundColor = selected ? GitTheme.primaryContainer : .clear
            button.configuration = configuration
            button.isSelected = selected
            button.accessibilityTraits = selected ? [.button, .selected] : .button
        }
    }
}
