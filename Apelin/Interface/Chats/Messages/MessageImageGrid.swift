import UIKit

private final class AttachmentImageButton: UIButton {
    private let attachment: ComposerAttachment

    init(attachment: ComposerAttachment) {
        self.attachment = attachment
        super.init(frame: .zero)
        guard attachment.video == nil || attachment.byteCount > 0 else { return }
        addInteraction(UIContextMenuInteraction(delegate: self))
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: "分享原文件", actionHandler: { [weak self] _ in
            guard let self else { return false }
            UserAttachmentSharing.present(attachment, from: self)
            return true
        })]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(attachment:)") }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            return UIMenu(children: [
                UIAction(title: "预览", image: UIImage(systemName: "eye")) { [weak self] _ in
                    self?.sendActions(for: .touchUpInside)
                },
                UIAction(title: "分享原文件", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                    guard let self else { return }
                    UserAttachmentSharing.present(attachment, from: self)
                },
            ])
        }
    }
}

/// Previewable attachments share one aspect-aware album in either message role.
final class MessageImageGrid: UIView {
    var onPreview: ((ComposerAttachment) -> Void)?
    @objc dynamic var maximumSize: CGSize = .zero {
        didSet {
            if maximumSize != oldValue {
                setNeedsLayout()
            }
        }
    }

    /// The screen's, as the row was measured with (`size(for:…)`).
    @objc dynamic var displayScale: CGFloat = 0 {
        didSet {
            if displayScale != oldValue {
                setNeedsLayout()
            }
        }
    }

    private var attachments: [ComposerAttachment] = []
    @objc dynamic private var tiles: [UIButton] = []
    @objc dynamic private var aspectRatios: [CGFloat] = []
    private var pixelSizes: [CGSize?] = []
    private let background = MessageAccentGradientView()
    private let content = UIView()
    private static let contentInset: CGFloat = 1
    private static let cornerRadius: CGFloat = 12

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerCurve = .continuous
        clipsToBounds = true
        addSubview(background)
        content.layer.cornerCurve = .continuous
        content.clipsToBounds = true
        addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func show(_ images: [ComposerAttachment]) {
        guard images != attachments else { return }
        attachments = images
        tiles.forEach { $0.removeFromSuperview() }
        tiles = []
        aspectRatios = []
        pixelSizes = []
        for attachment in images {
            let image = MessageAttachmentPreviews.shared.image(for: attachment)
            aspectRatios.append(image.map { $0.size.width / max($0.size.height, 1) } ?? 1)
            pixelSizes.append(MessageAttachmentPreviews.shared.pixelSize(for: attachment))
            let tile = AttachmentImageButton(attachment: attachment)
            let imageView = UIImageView(image: image)
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.isUserInteractionEnabled = false
            imageView.frame = tile.bounds
            imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            tile.addSubview(imageView)
            if attachment.video != nil {
                let mark = VideoPlayMark()
                imageView.addSubview(mark)
                mark.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    mark.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
                    mark.centerYAnchor.constraint(equalTo: imageView.centerYAnchor),
                    mark.widthAnchor.constraint(equalToConstant: 36), mark.heightAnchor.constraint(equalTo: mark.widthAnchor),
                ])
            }
            tile.accessibilityLabel = attachment.pictureLabel
            tile.accessibilityHint = attachment.video != nil && attachment.byteCount == 0
                ? String(localized: "Opens the attachment preview.") : "点按预览，长按分享原文件。"
            tile.addAction(UIAction { [weak self] _ in self?.onPreview?(attachment) }, for: .touchUpInside)
            content.addSubview(tile)
            tiles.append(tile)
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // an album as small as an icon is rounded as one
        let radius = min(Self.cornerRadius, min(bounds.width, bounds.height) / 4)
        layer.cornerRadius = radius
        content.layer.cornerRadius = max(0, radius - Self.contentInset)
        background.frame = bounds
        content.frame = CGRect(
            x: Self.contentInset,
            y: Self.contentInset,
            width: max(0, bounds.width - Self.contentInset * 2),
            height: max(0, bounds.height - Self.contentInset * 2),
        )
        let frames = Self.contentFrames(
            aspectRatios: aspectRatios,
            pixelSizes: pixelSizes,
            displayScale: displayScale,
            width: maximumSize.width,
            maximumHeight: maximumSize.height,
        )
        // the album reads from the leading edge: right to left, its first
        // image on the right
        for (tile, frame) in zip(tiles, frames) {
            tile.frame = content.directionalFrame(frame)
        }
    }

    /// `displayScale` is the screen's, which makes an image's pixels its own
    /// size in points: one of its pixels to each of the screen's.
    static func size(
        for images: [ComposerAttachment],
        width: CGFloat,
        maximumHeight: CGFloat,
        displayScale: CGFloat,
    ) -> CGSize {
        let previews = MessageAttachmentPreviews.shared
        let ratios = images.map { attachment -> CGFloat in
            guard let image = previews.image(for: attachment) else { return 1 }
            return image.size.width / max(image.size.height, 1)
        }
        let frames = contentFrames(
            aspectRatios: ratios,
            pixelSizes: images.map { previews.pixelSize(for: $0) },
            displayScale: displayScale,
            width: width,
            maximumHeight: maximumHeight,
        )
        guard !frames.isEmpty else { return .zero }
        return CGSize(
            width: (frames.map(\.maxX).max() ?? 0) + contentInset * 2,
            height: (frames.map(\.maxY).max() ?? 0) + contentInset * 2,
        )
    }

    private static func contentFrames(
        aspectRatios: [CGFloat],
        pixelSizes: [CGSize?],
        displayScale: CGFloat,
        width: CGFloat,
        maximumHeight: CGFloat,
    ) -> [CGRect] {
        MessageImageLayout.frames(
            aspectRatios: aspectRatios,
            // with no scale yet, the album is as large as the limits
            naturalSizes: pixelSizes.map { pixels in
                guard let pixels, displayScale > 0 else { return nil }
                return CGSize(width: pixels.width / displayScale, height: pixels.height / displayScale)
            },
            width: max(0, min(540, width) - contentInset * 2),
            maximumHeight: max(0, maximumHeight - contentInset * 2),
        )
    }
}
