import SnapKit
import Then
import UIKit

/// The one row at the foot of the sidebar, as aimini's drawer has there: a
/// card the width of the page holding the way out to Settings.
///
/// A card rather than a bar button, because the pages above it scroll and a
/// bar button would slide away with them; the reader is as likely to want
/// Settings while reading a file as while reading a conversation.
final class SidebarFooterRow: UIView {
    private let action: () -> Void
    private let surface = UIView()
    private var transparencyObserver: NSObjectProtocol?

    init(symbol: String, title: String, action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        // 抽屉本身已有玻璃；行内使用语义填充，避免重复采样背景。
        surface.isUserInteractionEnabled = false
        surface.layer.cornerRadius = 12
        surface.layer.cornerCurve = .continuous
        surface.clipsToBounds = true
        addSubview(surface)
        surface.snp.makeConstraints { x in x.edges.equalToSuperview() }
        transparencyObserver = NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.applySurfaceAppearance()
        }
        applySurfaceAppearance()

        let icon = UIImageView(image: UIImage(systemName: symbol)).then {
            $0.tintColor = .label
            $0.contentMode = .scaleAspectFit
            $0.setContentHuggingPriority(.required, for: .horizontal)
        }
        let label = UILabel().then {
            $0.text = title
            $0.font = UIFont.preferredFont(forTextStyle: .body)
            $0.textColor = .label
            $0.adjustsFontForContentSizeCategory = true
        }
        let chevron = UIImageView(image: UIImage(systemName: "chevron.forward")).then {
            $0.tintColor = .tertiaryLabel
            $0.contentMode = .scaleAspectFit
            $0.setContentHuggingPriority(.required, for: .horizontal)
        }

        let button = UIButton(type: .system).then {
            $0.accessibilityLabel = title
            $0.addAction(
                UIAction { [weak self] _ in self?.action() },
                for: .touchUpInside,
            )
        }

        addSubview(icon)
        addSubview(label)
        addSubview(chevron)
        addSubview(button)
        bringSubviewToFront(icon)
        bringSubviewToFront(label)
        bringSubviewToFront(chevron)
        bringSubviewToFront(button)

        icon.snp.makeConstraints { x in
            x.leading.equalToSuperview().offset(14)
            x.centerY.equalToSuperview()
            x.size.equalTo(20)
        }
        label.snp.makeConstraints { x in
            x.leading.equalTo(icon.snp.trailing).offset(12)
            x.centerY.equalToSuperview()
            x.trailing.lessThanOrEqualTo(chevron.snp.leading).offset(-8)
        }
        chevron.snp.makeConstraints { x in
            x.trailing.equalToSuperview().offset(-14)
            x.centerY.equalToSuperview()
            x.size.equalTo(13)
        }
        button.snp.makeConstraints { x in x.edges.equalToSuperview() }
        snp.makeConstraints { x in x.height.equalTo(48) }

        // The row already says what it does; the label beside the symbol
        // would be read twice.
        isAccessibilityElement = false
    }

    deinit {
        if let transparencyObserver { NotificationCenter.default.removeObserver(transparencyObserver) }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        applySurfaceAppearance()
    }

    @objc private dynamic func applySurfaceAppearance() {
        let reduced = UIAccessibility.isReduceTransparencyEnabled
        let highContrast = traitCollection.accessibilityContrast == .high
        surface.backgroundColor = reduced ? .secondarySystemGroupedBackground : .secondarySystemFill
        surface.layer.borderWidth = reduced || highContrast ? Hairline.length(for: self) : 0
        surface.layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
