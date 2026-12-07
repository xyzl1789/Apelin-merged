import ApelinCore
import UIKit

/// 布局取自 Luros 93341227 的 DesktopPetLayerView；设置预览不创建 HUD。
@MainActor
private final class PetHUDLayerView: UIView {
    let petLayer = LPNewPreviewLayer()
    @objc dynamic var onGeometryChanged: (() -> Void)?
    @objc private dynamic var lastSize: CGSize = .zero
    @objc private dynamic var lastScale: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        petLayer.frame = CGRect(x: 0, y: 0, width: 72, height: 72)
        petLayer.contentsScale = UIScreen.main.scale
        layer.addSublayer(petLayer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(frame:)") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncLayerGeometry()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncLayerGeometry()
    }

    @objc private dynamic func syncLayerGeometry() {
        let scale = window?.screen.scale ?? UIScreen.main.scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if bounds.width > 0, bounds.height > 0 {
            petLayer.frame = bounds
        }
        petLayer.contentsScale = scale
        CATransaction.commit()
        if bounds.width > 0, bounds.height > 0, bounds.size != lastSize || scale != lastScale {
            lastSize = bounds.size
            lastScale = scale
            onGeometryChanged?()
        }
    }
}

/// 原版 DesktopPetPreviewHeader 的约束、字体和无障碍文字，不附加说明。
@MainActor
final class PetHUDPreviewView: UIView {
    private let card = UIView()
    private let petContainer = PetHUDLayerView()
    private let nameLabel = UILabel()
    private let statusLabel = UILabel()
    @objc private dynamic var currentAvatarID: String?
    @objc private dynamic var currentFPS: Double = 8
    @objc private dynamic var currentActive = false
    @objc private dynamic var suspended = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 14
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        petContainer.translatesAutoresizingMaskIntoConstraints = false
        petContainer.onGeometryChanged = { [weak self] in self?.applyAnimation() }
        card.addSubview(petContainer)
        nameLabel.font = .preferredFont(forTextStyle: .headline)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(nameLabel)
        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.textColor = .secondaryLabel
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            petContainer.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            petContainer.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            petContainer.widthAnchor.constraint(equalToConstant: 72),
            petContainer.heightAnchor.constraint(equalToConstant: 72),
            nameLabel.leadingAnchor.constraint(equalTo: petContainer.trailingAnchor, constant: 16),
            nameLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            nameLabel.bottomAnchor.constraint(equalTo: card.centerYAnchor, constant: -2),
            statusLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor),
            statusLabel.topAnchor.constraint(equalTo: card.centerYAnchor, constant: 4),
        ])
        isAccessibilityElement = true
        NotificationCenter.default.addObserver(self, selector: #selector(pausePreview), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resumePreview), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applyAnimation), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(frame:)") }
    deinit { NotificationCenter.default.removeObserver(self) }

    @objc dynamic func configure(avatarID: String, avatarName: String, statusText: String, fps: Double, active: Bool) {
        nameLabel.text = avatarName
        statusLabel.text = statusText
        accessibilityLabel = avatarName
        accessibilityValue = statusText
        currentAvatarID = avatarID
        currentFPS = fps
        currentActive = active
        applyAnimation()
    }

    @objc dynamic func invalidateAppearance() {
        LPClearExternalAvatarCache()
        applyAnimation()
    }

    @objc dynamic func pausePreview() {
        suspended = true
        petContainer.petLayer.removeAllAnimations()
    }

    @objc dynamic func resumePreview() {
        suspended = false
        applyAnimation()
    }

    @objc private dynamic func applyAnimation() {
        guard !suspended, let avatarID = currentAvatarID else { return }
        let mood: LPMood = currentActive ? .happy : .idle
        LPAnimateLayerWithAvatar(
            petContainer.petLayer,
            avatarID,
            mood,
            currentFPS,
            UIAccessibility.isReduceMotionEnabled,
            .free,
            DataFolder.app.root.appendingPathComponent("Pets", isDirectory: true).path
        )
    }
}
