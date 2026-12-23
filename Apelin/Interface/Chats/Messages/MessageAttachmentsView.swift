import UIKit
import UniformTypeIdentifiers

/// 图片沿用相册预览；用户上传文件使用独立附件卡片。
/// 用户消息靠后沿、智能体消息靠前沿，均随书写方向镜像排列。
final class MessageAttachmentsView: UIView {
    var onPreview: ((ComposerAttachment) -> Void)?
    var onPreviewImages: (([ComposerAttachment], UUID) -> Void)?
    @objc dynamic var onSizeChange: (() -> Void)?
    @objc dynamic var documentWidthLimit: CGFloat = 350 {
        didSet {
            if documentWidthLimit != oldValue {
                setNeedsLayout()
            }
        }
    }

    /// 文件卡片左右的内缩，让智能体消息里的文件卡片与交付区卡片同宽对齐；图片预览不缩。
    @objc dynamic var documentInset: CGFloat = 0 {
        didSet {
            if documentInset != oldValue {
                setNeedsLayout()
            }
        }
    }

    @objc dynamic var previewHeightLimit: CGFloat = 0 {
        didSet {
            if previewHeightLimit != oldValue {
                setNeedsLayout()
            }
        }
    }

    /// The screen's, as `height(for:…)` was given it.
    @objc dynamic var displayScale: CGFloat = 0 {
        didSet {
            if displayScale != oldValue {
                setNeedsLayout()
            }
        }
    }

    private let grid = MessageImageGrid()
    @objc dynamic private var cards: [MessageDocumentCard] = []
    private var attachments: [ComposerAttachment] = []
    @objc dynamic private var requested: Set<UUID> = []
    @objc dynamic private var trailing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(grid)
        grid.onPreview = { [weak self] item in
            guard let self else { return }
            onPreviewImages?(Self.images(in: attachments, userAttachment: trailing), item.id)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    /// `animated` is the row's to say: a message gaining attachments
    /// cross-fades, a row taking another message out of the pool does not.
    func show(_ attachments: [ComposerAttachment], trailing: Bool, animated: Bool) {
        guard self.attachments != attachments || self.trailing != trailing else { return }
        if self.attachments.map(\.id) != attachments.map(\.id) {
            requested.removeAll()
        }
        self.attachments = attachments
        self.trailing = trailing
        refresh(animated: animated)
        for item in attachments where requested.insert(item.id).inserted {
            MessageAttachmentPreviews.shared.prepare(item) { [weak self] in
                guard let self, self.attachments.contains(where: { $0.id == item.id }) else { return }
                refresh(animated: true)
                onSizeChange?()
            }
        }
    }

    @objc dynamic private func refresh(animated: Bool) {
        if animated, window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.transition(with: self, duration: 0.18, options: [.transitionCrossDissolve, .allowAnimatedContent]) {
                // Only the cross-fade: new tiles and cards start at their
                // places rather than growing out of the corner.
                UIView.performWithoutAnimation {
                    self.updateContent()
                    self.layoutIfNeeded()
                }
            }
        } else {
            UIView.performWithoutAnimation(updateContent)
        }
    }

    @objc dynamic private func updateContent() {
        grid.show(Self.images(in: attachments, userAttachment: trailing))
        cards.forEach { $0.removeFromSuperview() }
        cards = Self.files(in: attachments, userAttachment: trailing).map { item in
            let card = MessageDocumentCard(item: item, userAttachment: true, delivery: !trailing)
            card.addAction(UIAction { [weak self] _ in self?.onPreview?(item) }, for: .touchUpInside)
            addSubview(card)
            return card
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let images = Self.images(in: attachments, userAttachment: trailing)
        grid.maximumSize = CGSize(width: bounds.width, height: previewHeightLimit)
        grid.displayScale = displayScale
        let size = MessageImageGrid.size(
            for: images,
            width: bounds.width,
            maximumHeight: previewHeightLimit,
            displayScale: displayScale,
        )
        grid.frame = directionalFrame(
            CGRect(x: trailing ? bounds.width - size.width : 0, y: 0, width: size.width, height: size.height),
        )
        var y = size.height
        for card in cards {
            if y > 0 {
                y += ChatMarkdownView.blockSpacing
            }
            let maximum = min(bounds.width - documentInset * 2, documentWidthLimit)
            let width = MessageDocumentCard.width(for: card.item, maximum: maximum, userAttachment: true)
            let height = min(previewHeightLimit, MessageDocumentCard.height(for: card.item, width: width, userAttachment: true))
            card.frame = directionalFrame(
                CGRect(
                    x: trailing ? bounds.width - documentInset - width : documentInset,
                    y: y,
                    width: width,
                    height: height,
                ),
            )
            y += height
        }
    }

    static func height(
        for attachments: [ComposerAttachment],
        width: CGFloat,
        documentWidthLimit: CGFloat,
        maximumPreviewHeight: CGFloat,
        displayScale: CGFloat,
        userAttachment: Bool = false,
    ) -> CGFloat {
        var height = MessageImageGrid.size(
            for: images(in: attachments, userAttachment: userAttachment),
            width: width,
            maximumHeight: maximumPreviewHeight,
            displayScale: displayScale,
        ).height
        for item in files(in: attachments, userAttachment: userAttachment) {
            if height > 0 {
                height += ChatMarkdownView.blockSpacing
            }
            let cardWidth = MessageDocumentCard.width(for: item, maximum: min(width, documentWidthLimit), userAttachment: true)
            height += min(maximumPreviewHeight, MessageDocumentCard.height(for: item, width: cardWidth, userAttachment: true))
        }
        return height
    }

    private static func images(in items: [ComposerAttachment], userAttachment: Bool = false) -> [ComposerAttachment] {
        items.filter {
            $0.hasPicture && MessageAttachmentPreviews.shared.image(for: $0) != nil
        }
    }

    private static func files(in items: [ComposerAttachment], userAttachment: Bool = false) -> [ComposerAttachment] {
        items.filter {
            !$0.hasPicture || MessageAttachmentPreviews.shared.image(for: $0) == nil
        }
    }
}

private final class MessageDocumentCard: UIControl {
    let item: ComposerAttachment
    private let userAttachment: Bool
    private let iconView = UIImageView()
    private let metadata = UILabel()
    private let disclosure = UIImageView(image: UIImage(systemName: "chevron.forward"))
    private let name = UILabel()
    private let excerpt = UILabel()
    private static let padding: CGFloat = 12
    private static let previewLines = 3
    private static let sizingExcerpt = UILabel()
    @objc dynamic private static var nameFont: UIFont {
        UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .semibold)
    }

    @objc dynamic private static var excerptFont: UIFont {
        .preferredFont(forTextStyle: .subheadline)
    }

    init(item: ComposerAttachment, userAttachment: Bool = false, delivery: Bool = false) {
        self.item = item
        self.userAttachment = userAttachment
        super.init(frame: .zero)
        // 用户上传的文件使用青色附件底，与蓝色交付卡片区分。
        backgroundColor = userAttachment ? UserAttachmentCardStyle.surfaceColor : Self.surfaceColor
        layer.cornerRadius = userAttachment ? 16 : 12
        layer.cornerCurve = .continuous
        clipsToBounds = true
        layer.borderWidth = 1
        name.font = Self.nameFont
        name.textColor = .label
        name.text = item.name
        name.lineBreakMode = .byTruncatingMiddle
        excerpt.font = Self.excerptFont
        excerpt.textColor = .secondaryLabel
        excerpt.numberOfLines = Self.previewLines
        excerpt.text = Self.previewText(item)
        for label in [name, excerpt] {
            label.isUserInteractionEnabled = false
            addSubview(label)
        }
        if userAttachment {
            name.font = UserAttachmentCardStyle.titleFont
            name.numberOfLines = 2
            name.adjustsFontForContentSizeCategory = true
            excerpt.isHidden = true
            metadata.font = .preferredFont(forTextStyle: .caption1)
            metadata.adjustsFontForContentSizeCategory = true
            metadata.textColor = .secondaryLabel
            metadata.text = UserAttachmentCardStyle.metadata(for: item, delivery: delivery)
            metadata.lineBreakMode = .byTruncatingMiddle
            if let thumbnail = MessageAttachmentPreviews.shared.image(for: item) {
                iconView.image = thumbnail
                iconView.contentMode = .scaleAspectFill
            } else {
                iconView.image = UserAttachmentCardStyle.image(for: item)
                iconView.contentMode = .center
            }
            iconView.tintColor = UserAttachmentCardStyle.color(for: item)
            iconView.backgroundColor = UserAttachmentCardStyle.color(for: item).withAlphaComponent(0.10)
            iconView.layer.cornerRadius = 12
            iconView.clipsToBounds = true
            disclosure.tintColor = .tertiaryLabel
            disclosure.contentMode = .scaleAspectFit
            for view in [iconView, metadata, disclosure] {
                view.isUserInteractionEnabled = false
                addSubview(view)
            }
        }
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = item.pictureLabel
        if userAttachment { accessibilityValue = metadata.text }
        accessibilityHint = userAttachment ? "点按预览，长按显示分享菜单。" : String(localized: "Opens the attachment preview.")
        if userAttachment { addInteraction(UIContextMenuInteraction(delegate: self)) }
        updateBorder()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(item:)")
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard userAttachment else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            return UIMenu(children: [
                UIAction(title: "预览", image: UIImage(systemName: "eye")) { [weak self] _ in
                    self?.sendActions(for: .touchUpInside)
                },
                UIAction(title: "分享", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                    guard let self else { return }
                    UserAttachmentSharing.present(self.item, from: self)
                },
            ])
        }
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let content = bounds.insetBy(dx: Self.padding, dy: Self.padding)
        if userAttachment {
            let iconSide = min(44, max(0, content.height))
            iconView.frame = directionalFrame(CGRect(x: content.minX, y: content.midY - iconSide / 2, width: iconSide, height: iconSide))
            let textX = content.minX + iconSide + 12
            let textWidth = max(0, content.maxX - textX - 20)
            let metaHeight = min(ceil(metadata.font.lineHeight), max(0, content.height))
            let titleHeight = max(0, min(ceil(name.font.lineHeight * 2), content.height - metaHeight - 6))
            name.frame = directionalFrame(CGRect(x: textX, y: content.minY, width: textWidth, height: titleHeight))
            metadata.frame = directionalFrame(CGRect(x: textX, y: content.minY + titleHeight + 6, width: textWidth, height: metaHeight))
            disclosure.frame = directionalFrame(CGRect(x: content.maxX - 10, y: content.midY - 6, width: 8, height: 12))
            return
        }
        let headerHeight = ceil(name.font.lineHeight)
        name.frame = CGRect(x: content.minX, y: content.minY, width: content.width, height: headerHeight)
        excerpt.frame = CGRect(
            x: content.minX,
            y: content.minY + headerHeight + 8,
            width: content.width,
            height: max(0, content.height - headerHeight - 8),
        )
    }

    static func height(for item: ComposerAttachment, width: CGFloat, userAttachment: Bool = false) -> CGFloat {
        if userAttachment { return UserAttachmentCardStyle.height }
        let header = ceil(nameFont.lineHeight)
        guard let text = previewText(item), !text.isEmpty else { return padding * 2 + header }
        sizingExcerpt.font = excerptFont
        sizingExcerpt.numberOfLines = previewLines
        sizingExcerpt.text = text
        let size = sizingExcerpt.sizeThatFits(
            CGSize(width: max(1, width - padding * 2), height: .greatestFiniteMagnitude),
        )
        return padding * 2 + header + 8 + ceil(size.height)
    }

    static func width(for item: ComposerAttachment, maximum: CGFloat, userAttachment: Bool = false) -> CGFloat {
        if userAttachment { return max(1, min(350, maximum)) }
        let nameWidth = (item.name as NSString).size(withAttributes: [.font: nameFont]).width
        let textWidth = ((previewText(item) ?? "") as NSString).size(withAttributes: [.font: excerptFont]).width
        let naturalWidth = ceil(max(nameWidth, textWidth)) + padding * 2
        return max(1, min(350, maximum, naturalWidth))
    }

    private static func previewText(_ item: ComposerAttachment) -> String? {
        guard let text = item.text else { return nil }
        var preview = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(220))
        // Eight passes collapse even a run spanning the entire 220-character preview.
        for _ in 0 ..< 8 {
            guard preview.contains("\n\n") else { break }
            preview = preview.replacingOccurrences(of: "\n\n", with: "\n")
        }
        return preview
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateBorder()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        updateBorder()
    }

    // 系统蓝与文件链接一致，不随应用强调色变黄；深色模式提高底色不透明度。
    private static let surfaceColor = UIColor { traits in
        let opacity: CGFloat = traits.userInterfaceStyle == .dark ? 0.20 : 0.10
        return UIColor.systemBlue.resolvedColor(with: traits).withAlphaComponent(opacity)
    }

    @objc dynamic private func updateBorder() {
        layer.borderColor = userAttachment
            ? UserAttachmentCardStyle.borderColor.resolvedColor(with: traitCollection).cgColor
            : UIColor.systemBlue.resolvedColor(with: traitCollection).cgColor
    }
}

/// 上传附件共用的视觉信息；不读取文件本体，也不修改发送、缓存或持久化数据。
@MainActor
enum UserAttachmentCardStyle {
    static var titleFont: UIFont {
        UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .semibold))
    }

    static var height: CGFloat {
        let title = titleFont.lineHeight * 2
        let detail = UIFont.preferredFont(forTextStyle: .caption1).lineHeight
        return ceil(max(44, title + 6 + detail)) + 24
    }

    static let surfaceColor = UIColor { traits in
        UIColor.systemTeal.resolvedColor(with: traits)
            .withAlphaComponent(traits.userInterfaceStyle == .dark ? 0.14 : 0.07)
    }

    static let borderColor = UIColor { traits in
        UIColor.systemTeal.resolvedColor(with: traits)
            .withAlphaComponent(traits.accessibilityContrast == .high ? 0.8 : 0.35)
    }

    static func metadata(for item: ComposerAttachment, delivery: Bool = false) -> String {
        let base = metadata(forFileName: item.name, byteCount: Int64(item.byteCount), label: delivery ? "交付文件" : "附件")
        let duration = MessageAttachmentPreviews.shared.durationText(for: item).map { " · \($0)" } ?? ""
        return base + duration
    }

    static func metadata(forFileName name: String, byteCount: Int64?, label: String = "交付文件") -> String {
        let suffix = (name as NSString).pathExtension.uppercased()
        let format = suffix.isEmpty || suffix.count > 12 ? "文件" : suffix
        let size = byteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        return [label, format, size].compactMap { $0 }.joined(separator: " · ")
    }

    static func image(for item: ComposerAttachment) -> UIImage? {
        image(forFileName: item.name, mimeType: item.mimeType, isImage: item.isImage)
    }

    static func image(forFileName fileName: String, mimeType: String? = nil, isImage: Bool = false) -> UIImage? {
        UIImage(systemName: appearance(fileName: fileName, mimeType: mimeType, isImage: isImage).symbol,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .medium))
    }

    static func color(for item: ComposerAttachment) -> UIColor {
        color(forFileName: item.name, mimeType: item.mimeType, isImage: item.isImage)
    }

    static func color(forFileName fileName: String, mimeType: String? = nil, isImage: Bool = false) -> UIColor {
        appearance(fileName: fileName, mimeType: mimeType, isImage: isImage).color
    }

    private static func appearance(for item: ComposerAttachment) -> (symbol: String, color: UIColor) {
        appearance(fileName: item.name, mimeType: item.mimeType, isImage: item.isImage)
    }

    private static func appearance(fileName: String, mimeType: String?, isImage: Bool) -> (symbol: String, color: UIColor) {
        let suffix = (fileName as NSString).pathExtension.lowercased()
        switch suffix {
        case "deb", "ipa", "apk": return ("shippingbox.fill", .systemIndigo)
        case "zip", "7z", "rar", "tar", "gz", "bz2", "xz", "zst": return ("archivebox.fill", .systemOrange)
        case "html", "htm": return ("globe", .systemBlue)
        case "pdf": return ("doc.richtext.fill", .systemRed)
        case "swift", "m", "mm", "h", "c", "cpp", "py", "js", "ts", "json", "sh":
            return ("chevron.left.forwardslash.chevron.right", .systemTeal)
        default: break
        }
        let type = mimeType.flatMap { UTType(mimeType: $0) } ?? UTType(filenameExtension: suffix)
        if isImage || type?.conforms(to: .image) == true { return ("photo.fill", .systemPink) }
        if type?.conforms(to: .movie) == true { return ("play.rectangle.fill", .systemPurple) }
        if type?.conforms(to: .audio) == true { return ("waveform", .systemPink) }
        if type?.conforms(to: .text) == true { return ("doc.text.fill", .systemTeal) }
        return ("doc.fill", .systemBlue)
    }
}
