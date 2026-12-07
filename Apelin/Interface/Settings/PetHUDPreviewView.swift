import ApelinCore
import UIKit

/// 只在设置页内渲染，不创建 HUD、不写偏好；与 HUD 共用角色帧和动画实现。
@MainActor
final class PetHUDPreviewView: UIView {
    private let card = UIView()
    private let canvas = UIView()
    private let sprite = LPNewPreviewLayer()
    private let nameLabel = UILabel()
    private let statusLabel = UILabel()
    @objc private dynamic var avatarID = "builtin.cat"
    @objc private dynamic var rate = 9.0
    @objc private dynamic var petSize = 80.0
    @objc private dynamic var suspended = false
    @objc private dynamic var signature = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 14
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.widthAnchor.constraint(equalToConstant: 72).isActive = true
        canvas.heightAnchor.constraint(equalToConstant: 72).isActive = true
        canvas.layer.addSublayer(sprite)
        canvas.isAccessibilityElement = false
        nameLabel.font = .preferredFont(forTextStyle: .headline)
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.numberOfLines = 0
        nameLabel.textAlignment = .natural
        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .natural
        let labels = UIStackView(arrangedSubviews: [nameLabel, statusLabel])
        labels.axis = .vertical
        labels.spacing = 6
        let stack = UIStackView(arrangedSubviews: [canvas, labels])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            card.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16)
        ])
        isAccessibilityElement = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(pausePreview), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(resumePreview), name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(refreshAnimation), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用 init(frame:)") }
    deinit { NotificationCenter.default.removeObserver(self) }

    @objc dynamic func configure(avatarID: String, name: String, status: String, size: Double, fps: Double) {
        self.avatarID = avatarID
        petSize = size
        rate = fps
        nameLabel.text = name
        statusLabel.text = status
        accessibilityLabel = "角色预览，\(name)"
        accessibilityValue = statusLabel.text
        setNeedsLayout()
        refreshAnimation()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        signature = ""
        refreshAnimation()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(CGFloat(72), canvas.bounds.width, canvas.bounds.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sprite.frame = CGRect(x: (canvas.bounds.width - side) / 2, y: (canvas.bounds.height - side) / 2, width: side, height: side)
        sprite.contentsScale = window?.screen.scale ?? traitCollection.displayScale
        CATransaction.commit()
        refreshAnimation()
    }

    @objc dynamic func invalidateAppearance() {
        signature = ""
        LPClearExternalAvatarCache()
        refreshAnimation()
    }

    @objc dynamic func pausePreview() {
        suspended = true
        signature = ""
        sprite.removeAllAnimations()
    }
    @objc dynamic func resumePreview() {
        suspended = false
        signature = ""
        refreshAnimation()
    }
    @objc private dynamic func refreshAnimation() {
        guard window != nil, !suspended, sprite.bounds.width > 0 else {
            sprite.removeAllAnimations()
            signature = ""
            return
        }
        let key = "\(avatarID)|\(rate)|\(sprite.bounds.size)|\(sprite.contentsScale)|\(UIAccessibility.isReduceMotionEnabled)"
        guard signature != key else { return }
        signature = key
        LPAnimateLayerWithAvatar(sprite, avatarID, .idle, rate, UIAccessibility.isReduceMotionEnabled, .free,
                                 DataFolder.app.root.appendingPathComponent("Pets", isDirectory: true).path)
    }
}
