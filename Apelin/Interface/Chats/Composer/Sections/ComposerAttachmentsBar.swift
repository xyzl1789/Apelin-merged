// Lakr233's Inhouse Code, from FlowDown.
// I CAN DO WHAT THE FUCK I WANT.

import UIKit

/// FlowDown's horizontal image and document previews, with removable draft items.
final class ComposerAttachmentsBar: ComposerSectionView, UICollectionViewDataSource,
    UICollectionViewDelegateFlowLayout
{
    @objc dynamic var onRemove: ((UUID) -> Void)?
    var onPreview: ((ComposerAttachment) -> Void)?
    private let inset = UIEdgeInsets(top: 10, left: 10, bottom: 0, right: 10)

    private var items: [ComposerAttachment] = []
    private let collectionView = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())

    @objc override dynamic func initializeViews() {
        super.initializeViews()
        clipsToBounds = true
        let layout = collectionView.collectionViewLayout as! UICollectionViewFlowLayout
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 10
        layout.sectionInset = UIEdgeInsets(top: 0, left: inset.left, bottom: 0, right: inset.right)
        collectionView.backgroundColor = .clear
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.alwaysBounceHorizontal = true
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(AttachmentCell.self, forCellWithReuseIdentifier: "attachment")
        addSubview(collectionView)
    }

    private var itemHeight: CGFloat { max(80, UserAttachmentCardStyle.height) }

    func show(_ attachments: [ComposerAttachment]) {
        items = attachments
        collectionView.reloadData()
        collectionView.collectionViewLayout.invalidateLayout()
        heightPublisher.send(items.isEmpty ? 0 : itemHeight + inset.top + inset.bottom)
        setNeedsLayout()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            show(items)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        collectionView.frame = CGRect(x: 0, y: inset.top, width: bounds.width, height: itemHeight)
    }

    @objc dynamic func collectionView(_: UICollectionView, numberOfItemsInSection _: Int) -> Int {
        items.count
    }

    @objc dynamic func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath,
    ) -> UICollectionViewCell {
        let item = items[indexPath.item]
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: "attachment",
            for: indexPath,
        ) as! AttachmentCell
        cell.show(item)
        cell.remove = { [weak self] in self?.onRemove?(item.id) }
        return cell
    }

    @objc dynamic func collectionView(_: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        onPreview?(items[indexPath.item])
    }

    @objc dynamic func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemAt indexPath: IndexPath,
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        let item = items[indexPath.item]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self, weak collectionView] _ in
            guard let self, let collectionView else { return nil }
            return UIMenu(children: [
                UIAction(title: "预览", image: UIImage(systemName: "eye")) { [weak self] _ in
                    self?.onPreview?(item)
                },
                UIAction(title: "分享", image: UIImage(systemName: "square.and.arrow.up")) { [weak collectionView] _ in
                    guard let collectionView else { return }
                    UserAttachmentSharing.present(item, from: collectionView)
                },
                UIAction(title: "移除附件", image: UIImage(systemName: "xmark"), attributes: .destructive) { [weak self] _ in
                    self?.onRemove?(item.id)
                },
            ])
        }
    }

    @objc dynamic func collectionView(
        _: UICollectionView,
        layout _: UICollectionViewLayout,
        sizeForItemAt indexPath: IndexPath,
    ) -> CGSize {
        CGSize(width: items[indexPath.item].hasPicture ? itemHeight : min(280, max(160, bounds.width - 24)), height: itemHeight)
    }
}

private final class AttachmentCell: UICollectionViewCell {
    private let imageView = UIImageView()
    private let playMark = VideoPlayMark()
    private let iconView = UIImageView()
    private var currentID: UUID?
    private var showsPhoto = false
    private let nameLabel = UILabel()
    private let textLabel = UILabel()
    private let deleteButton = UIButton(type: .system)
    @objc dynamic var remove: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = UserAttachmentCardStyle.surfaceColor
        contentView.layer.cornerRadius = 16
        contentView.layer.cornerCurve = .continuous
        contentView.layer.borderWidth = 1
        contentView.clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        iconView.contentMode = .center
        iconView.layer.cornerRadius = 12
        iconView.clipsToBounds = true
        nameLabel.font = UserAttachmentCardStyle.titleFont
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.numberOfLines = 2
        textLabel.font = .preferredFont(forTextStyle: .caption1)
        textLabel.adjustsFontForContentSizeCategory = true
        textLabel.textColor = .secondaryLabel
        nameLabel.lineBreakMode = .byTruncatingMiddle
        textLabel.numberOfLines = 1
        textLabel.lineBreakMode = .byTruncatingMiddle
        for view in [imageView, playMark, iconView, nameLabel, textLabel, deleteButton] {
            contentView.addSubview(view)
        }
        updateBorder()
        // A glass disc, as the system draws one on iOS 26: the mark sits on a
        // photograph the app did not choose, so it needs a ground of its own
        // that the photograph can be read through. Before 26 the same shape is
        // a thin blur under a white glyph, which is what that photograph
        // needed there.
        var configuration: UIButton.Configuration
        if #available(iOS 26, *) {
            configuration = .glass()
            configuration.baseForegroundColor = .label
        } else {
            configuration = .plain()
            configuration.baseForegroundColor = .white
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
            blur.isUserInteractionEnabled = false
            configuration.background.customView = blur
        }
        configuration.image = UIImage(
            systemName: "xmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold),
        )
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        deleteButton.configuration = configuration
        deleteButton.accessibilityLabel = String(localized: "Remove Attachment")
        deleteButton.addAction(UIAction { [weak self] _ in self?.remove?() }, for: .touchUpInside)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func show(_ item: ComposerAttachment) {
        currentID = item.id
        showsPhoto = item.hasPicture
        playMark.isHidden = item.video == nil || !showsPhoto
        imageView.isHidden = !showsPhoto
        iconView.isHidden = showsPhoto
        imageView.image = showsPhoto ? MessageAttachmentPreviews.shared.image(for: item) : nil
        iconView.image = UserAttachmentCardStyle.image(for: item)
        iconView.tintColor = UserAttachmentCardStyle.color(for: item)
        iconView.backgroundColor = UserAttachmentCardStyle.color(for: item).withAlphaComponent(0.10)
        nameLabel.text = showsPhoto ? nil : item.name
        textLabel.text = showsPhoto ? nil : UserAttachmentCardStyle.metadata(for: item)
        accessibilityLabel = item.pictureLabel
        accessibilityValue = UserAttachmentCardStyle.metadata(for: item)
        accessibilityHint = String(localized: "Opens the attachment preview.")
        accessibilityCustomActions = [UIAccessibilityCustomAction(
            name: String(localized: "Remove Attachment"),
        ) { [weak self] _ in
            self?.remove?()
            return true
        }]
        setNeedsLayout()
        updateThumbnail(for: item)
        MessageAttachmentPreviews.shared.prepare(item) { [weak self] in
            guard let self, self.currentID == item.id else { return }
            self.updateThumbnail(for: item)
        }
    }

    private func updateThumbnail(for item: ComposerAttachment) {
        accessibilityValue = UserAttachmentCardStyle.metadata(for: item)
        guard !showsPhoto else { return }
        textLabel.text = UserAttachmentCardStyle.metadata(for: item)
        if let thumbnail = MessageAttachmentPreviews.shared.image(for: item) {
            iconView.image = thumbnail
            iconView.contentMode = .scaleAspectFill
        } else {
            iconView.image = UserAttachmentCardStyle.image(for: item)
            iconView.contentMode = .center
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle
            || previousTraitCollection?.accessibilityContrast != traitCollection.accessibilityContrast
        {
            updateBorder()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        imageView.image = nil
        iconView.image = nil
        currentID = nil
        remove = nil
        accessibilityValue = nil
        accessibilityCustomActions = nil
    }

    private func updateBorder() {
        contentView.layer.borderColor = UserAttachmentCardStyle.borderColor.resolvedColor(with: traitCollection).cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = contentView.bounds
        playMark.place(in: contentView.bounds)
        let inset: CGFloat = 12
        if showsPhoto {
            iconView.frame = .zero
            nameLabel.frame = .zero
            textLabel.frame = .zero
        } else {
            let side: CGFloat = 44
            iconView.frame = contentView.directionalFrame(CGRect(x: inset, y: (bounds.height - side) / 2, width: side, height: side))
            let textX = inset + side + 12
            let trailingRoom: CGFloat = 42
            let textWidth = max(0, bounds.width - textX - trailingRoom)
            let titleHeight = min(ceil(nameLabel.font.lineHeight * 2), bounds.height - 36)
            let metaHeight = ceil(textLabel.font.lineHeight)
            let blockHeight = titleHeight + 6 + metaHeight
            let top = max(6, (bounds.height - blockHeight) / 2)
            nameLabel.frame = contentView.directionalFrame(CGRect(x: textX, y: top, width: textWidth, height: titleHeight))
            textLabel.frame = contentView.directionalFrame(CGRect(x: textX, y: top + titleHeight + 6, width: textWidth, height: metaHeight))
        }
        // the remove button at the trailing corner, the name before it
        deleteButton.frame = contentView.directionalFrame(CGRect(x: bounds.width - 32, y: 5, width: 26, height: 26))
    }
}
