import ListViewKit
import Litext
import MarkdownView
import UIKit

/// User messages use FlowDown's trailing, accent-tinted bubble geometry.
/// Assistant text uses MarkdownView, with received images in an album below it.
/// Laid out left to right and mirrored right to left, where the bubble
/// and its attachments sit on the left.
final class ChatMessageRow: ListRowView, ChatSearchRow {
    static let horizontalPadding: CGFloat = 20
    /// The widest a row's content gets: the composer's card at its widest
    /// (750 pt less its 10 pt gap each side), so text lines up with it. The
    /// list spans the page's safe area side to side, so the margins beside
    /// the content still scroll.
    static let readableWidth: CGFloat = 730

    /// A row's insets at `width`: the padding, or more to centre the content
    /// in the readable width.
    static func insets(for width: CGFloat, generatedFilesFollowing: Bool = false) -> UIEdgeInsets {
        let side = max(horizontalPadding, ((width - readableWidth) / 2).rounded(.down))
        let following = generatedFilesFollowing ? generatedFilesFollowingSpacing : 0
        return UIEdgeInsets(
            top: ChatMarkdownView.blockSpacing / 2,
            left: side,
            bottom: ChatMarkdownView.blockSpacing / 2 + following,
            right: side,
        )
    }

    private static let userContentPadding: CGFloat = 20
    private static let textPadding: CGFloat = 12
    /// Between the sender line and what it is over.
    private static let senderSpacing: CGFloat = 4

    private let bubble = MessageAccentGradientView()
    /// Over a message another conversation's agent sent: which one. A
    /// label, so VoiceOver reads it before the message.
    private let senderLabel = UILabel()
    /// The message this row shows: only a change to it animates, never the
    /// row taking another message out of the pool.
    private var shownID: UUID?
    /// 相同文本和字号不再重复生成 attributed string。
    private var shownText: String?
    private var shownTextSize: CGFloat?
    private var shownCommandRange: NSRange?
    private let label = TextLabelView()
    /// The element VoiceOver reads a message by: where the chat's "Your
    /// Messages" rotor puts the cursor.
    var spokenElement: UIView { searchText.spokenElement ?? label }
    /// A generated-files reply gets a quiet container so the links read as one result group.
    private static let generatedFilesCardHorizontalPadding: CGFloat = 12
    private static let generatedFilesCardTopPadding: CGFloat = 12
    private static let generatedFilesCardBottomPadding: CGFloat = 1
    private static let generatedFilesCardCornerRadius: CGFloat = 16
    private static let generatedFilesFollowingSpacing: CGFloat = 12
    private static let generatedArtifactCardSpacing: CGFloat = 8
    private let generatedFilesCard = UIView()
    private let generatedFilesHeading = UILabel()
    private var generatedArtifactLinks: [GeneratedArtifactLink] = []
    /// 本轮交付的文件实体；和构件同卡片呈现，图片仍留在附件区。
    private var deliveryDocuments: [ComposerAttachment] = []
    private var generatedArtifactCards: [GeneratedArtifactCard] = []
    private var showsGeneratedFilesCard = false
    private var structuredDelivery = false
    private let markdownView = ChatMarkdownView()
    private var markdownText: String?
    private var requestedMarkdown: MarkdownContent?
    /// 只发布已经应用的快照高度，不能把上一批文档记到新文本名下。
    private var publishedDocumentHeight: (size: CGSize, textSize: UIContentSizeCategory)?
    private var estimatedDocumentHeight: CGSize?
    var onDocumentHeightChange: (() -> Void)?
    /// The reply has finished, but its last text is still fading in.
    private var finishesStreamWhenStill = false
    let searchText = ChatSearchText()
    private var searchBody: ChatSearchResults.Highlight?
    private var revealObservation: NSKeyValueObservation?
    private let attachmentsView = MessageAttachmentsView()
    /// The line under the message (`MessageFooterView`).
    private let footer = MessageFooterView()
    private let retryButton = UIButton(type: .system)
    private var showsFooter = false
    /// Between what the message shows and the line under it.
    private static let footerSpacing: CGFloat = 4
    private static let retrySpacing: CGFloat = 8
    private static var retryButtonHeight: CGFloat {
        max(36, ceil(UIFont.preferredFont(forTextStyle: .body).lineHeight) + 12)
    }
    @objc dynamic var onRetry: (() -> Void)?
    var onCopy: (() -> Void)? {
        get { footer.onCopy }
        set { footer.onCopy = newValue }
    }

    var onRewind: (() -> Void)? {
        get { footer.onRewind }
        set { footer.onRewind = newValue }
    }

    var onTimeline: (() -> Void)? {
        get { footer.onTimeline }
        set { footer.onTimeline = newValue }
    }

    var onMore: (() -> Void)? {
        get { footer.onMore }
        set { footer.onMore = newValue }
    }

    @objc dynamic func celebrateReply(_ id: UUID) {
        if !footer.isHidden { footer.celebrateReply(id) }
    }

    @objc dynamic func stopReplyCelebration() {
        footer.stopReplyCelebration()
    }

    /// Copy said Copied, under this message.
    func showCopied() {
        footer.showCopied()
    }
    var attachmentHeightLimit: CGFloat = 0 {
        didSet {
            if attachmentHeightLimit != oldValue {
                setNeedsLayout()
            }
        }
    }

    /// The screen's, the one `height(for:…)` was given, rather than the
    /// row's own traits, which a row not yet in its window may not have:
    /// the row lays its images out at the height it was measured at.
    var displayScale: CGFloat = 0 {
        didSet {
            if displayScale != oldValue {
                setNeedsLayout()
            }
        }
    }

    private var attachments: [ComposerAttachment] = []
    private var isUser = false
    private static var sizingMarkdown = ChatMarkdownView()
    private static var sizingMarkdownTextSize = UIApplication.shared.preferredContentSizeCategory
    private static let sizingLabel = TextLabelView()
    var onAttachmentLayoutChanged: (() -> Void)?
    var onPreview: ((ComposerAttachment) -> Void)?
    var onPreviewImages: (([ComposerAttachment], UUID) -> Void)?
    var onOpenArtifact: ((String) -> Void)?
    var onOpenDelivery: ((ChatMessage.DeliveryLocation) -> Void)?
    private var deliveryLocation: ChatMessage.DeliveryLocation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Selection handles extend beyond a transcript row.
        clipsToBounds = false
        bubble.layer.cornerRadius = 12
        bubble.layer.cornerCurve = .continuous
        bubble.clipsToBounds = true
        bubble.isHidden = true
        addSubview(bubble)
        senderLabel.font = Self.senderFont
        senderLabel.adjustsFontForContentSizeCategory = true
        senderLabel.textColor = .secondaryLabel
        senderLabel.textAlignment = .right
        senderLabel.lineBreakMode = .byTruncatingTail
        senderLabel.isHidden = true
        addSubview(senderLabel)
        label.isSelectable = true
        label.delegate = self
        label.isAccessibilityElement = true
        addSubview(label)
        generatedFilesCard.layer.cornerRadius = Self.generatedFilesCardCornerRadius
        generatedFilesCard.layer.cornerCurve = .continuous
        generatedFilesCard.layer.borderWidth = 1
        generatedFilesCard.isHidden = true
        generatedFilesCard.isAccessibilityElement = false
        generatedFilesHeading.text = String(localized: "Files generated this turn:")
        generatedFilesHeading.font = .preferredFont(forTextStyle: .footnote)
        generatedFilesHeading.adjustsFontForContentSizeCategory = true
        generatedFilesHeading.textColor = .secondaryLabel
        generatedFilesHeading.isAccessibilityElement = true
        generatedFilesHeading.accessibilityTraits = .header
        generatedFilesCard.addSubview(generatedFilesHeading)
        updateGeneratedFilesCardAppearance()
        addSubview(generatedFilesCard)
        addSubview(markdownView)
        markdownView.onDocumentApplied = { [weak self] in
            // MarkdownView applies a new document before UIKit's next layout;
            // let the row publish that document's measured height on that pass.
            self?.setNeedsLayout()
        }
        markdownView.linkHandler = { [weak self] link, _, _ in
            let url: URL? = switch link {
            case let .url(value): value
            case let .string(value): URL(string: value)
            }
            guard let url else { return }
            if url.scheme?.lowercased() == "apelin-delivery" {
                guard let self, let location = deliveryLocation,
                      url.absoluteString == location.link else { return }
                onOpenDelivery?(location)
                return
            }
            if url.scheme?.lowercased() == "apelin-artifact",
               url.host == "share",
               let id = url.pathComponents.dropFirst().first
            {
                self?.onOpenArtifact?(id)
                return
            }
            // an apelin:// link opens its conversation in place
            if ApelinLinkRouter.open(url, in: self?.window?.windowScene) {
                return
            }
            if ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                UIApplication.shared.open(url)
            }
        }
        attachmentsView.onPreview = { [weak self] item in self?.onPreview?(item) }
        attachmentsView.onPreviewImages = { [weak self] items, selectedID in self?.onPreviewImages?(items, selectedID) }
        attachmentsView.onSizeChange = { [weak self] in self?.onAttachmentLayoutChanged?() }
        addSubview(attachmentsView)
        footer.isHidden = true
        addSubview(footer)
        var retryConfiguration = UIButton.Configuration.gray()
        retryConfiguration.title = "重试发送"
        retryConfiguration.image = UIImage(systemName: "arrow.clockwise")
        retryConfiguration.imagePadding = 6
        retryConfiguration.cornerStyle = .capsule
        retryConfiguration.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12)
        retryButton.configuration = retryConfiguration
        retryButton.isHidden = true
        retryButton.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .touchUpInside)
        addSubview(retryButton)
        revealObservation = markdownView.streamLabel.observe(\.isAnimating) { [weak self] _, _ in
            // Called while the label is still taking its animation down.
            DispatchQueue.main.async { [weak self] in
                guard let self, finishesStreamWhenStill, !markdownView.streamLabel.isAnimating else { return }
                finishStream()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard previousTraitCollection?.hasDifferentColorAppearance(comparedTo: traitCollection) == true else { return }
        updateGeneratedFilesCardAppearance()
    }

    private func updateGeneratedFilesCardAppearance() {
        if !structuredDelivery {
            generatedFilesCard.backgroundColor = UIColor.secondarySystemBackground
            generatedFilesCard.layer.borderColor = UIColor.separator.withAlphaComponent(0.35).resolvedColor(with: traitCollection).cgColor
        } else {
            generatedFilesCard.backgroundColor = .clear
            generatedFilesCard.layer.borderColor = UIColor.clear.cgColor
        }
        generatedArtifactCards.forEach { $0.updateAppearance() }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        label.clearSelection()
        label.attributedText = NSAttributedString()
        label.accessibilityLabel = nil
        bubble.isHidden = true
        bubble.showsConversationBorder = false
        senderLabel.text = nil
        senderLabel.isHidden = true
        shownID = nil
        shownText = nil
        shownTextSize = nil
        shownCommandRange = nil
        finishesStreamWhenStill = false
        markdownView.reset()
        markdownView.isStreaming = false
        markdownView.accent?.resetAccent()
        markdownView.streamIdentity = nil
        searchBody = nil
        searchText.show(nil, in: self)
        markdownText = nil
        requestedMarkdown = nil
        publishedDocumentHeight = nil
        estimatedDocumentHeight = nil
        showsGeneratedFilesCard = false
        structuredDelivery = false
        generatedFilesCard.isHidden = true
        generatedArtifactCards.forEach { $0.removeFromSuperview() }
        generatedArtifactCards = []
        generatedArtifactLinks = []
        deliveryDocuments = []
        generatedFilesHeading.isHidden = true
        onDocumentHeightChange = nil
        attachments = []
        markdownView.usesFileLinkColors = false
        attachmentsView.show([], trailing: false, animated: false)
        onAttachmentLayoutChanged = nil
        onPreview = nil
        onPreviewImages = nil
        onOpenArtifact = nil
        onOpenDelivery = nil
        deliveryLocation = nil
        footer.reset()
        footer.isHidden = true
        retryButton.isHidden = true
        onRetry = nil
        showsFooter = false
    }

    func show(_ message: ChatMessage, isStreaming: Bool = false, commandNameRange: NSRange? = nil) {
        let isSameMessage = shownID == message.id
        deliveryLocation = message.deliveryLocation
        let shouldStream = isStreaming && !message.isGeneratedFiles && message.deliveryLocation == nil
        markdownView.usesFileLinkColors = message.isGeneratedFiles
        showsGeneratedFilesCard = message.role == .assistant && message.isGeneratedFiles
        generatedArtifactLinks = message.searchBody == nil && showsGeneratedFilesCard ? Self.generatedArtifactLinks(in: message.text) : []
        deliveryDocuments = showsGeneratedFilesCard ? Self.deliveryDocuments(in: message) : []
        structuredDelivery = Self.usesStructuredDelivery(message, links: generatedArtifactLinks, documents: deliveryDocuments)
        updateGeneratedArtifactCards()
        updateGeneratedFilesCardAppearance()
        generatedFilesCard.isHidden = !showsGeneratedFilesCard
        if !isSameMessage || message.text.isEmpty {
            publishedDocumentHeight = nil
            estimatedDocumentHeight = nil
        }
        isUser = message.role == .user
        if isUser {
            let textSize = Self.font.pointSize
            if shownText != message.text || shownTextSize != textSize || shownCommandRange != commandNameRange {
                shownText = message.text
                shownTextSize = textSize
                shownCommandRange = commandNameRange
                label.attributedText = Self.attributedText(message.text, commandNameRange: commandNameRange)
            }
            label.accessibilityLabel = message.text
        }
        // A message the run has not taken yet waits faded, and settles in
        // place once it does.
        let waiting = isUser && message.isQueued
        let alpha: CGFloat = waiting ? 0.5 : 1
        if bubble.alpha != alpha {
            let fade = { [self] in
                bubble.alpha = alpha
                label.alpha = alpha
            }
            if isSameMessage, window != nil, ChatMotion.allows(.master) {
                UIView.animate(withDuration: 0.25, animations: fade)
            } else {
                fade()
            }
        }
        shownID = message.id
        searchBody = message.searchBody
        searchText.show(searchBody, in: self)
        label.accessibilityValue = waiting ? String(localized: "Waiting to Send") : nil
        bubble.isHidden = !isUser || message.text.isEmpty
        bubble.showsConversationBorder = isUser && message.sender != nil
        senderLabel.text = isUser ? message.sender : nil
        senderLabel.isHidden = senderLabel.text == nil
        senderLabel.alpha = alpha
        label.isHidden = !isUser || searchBody != nil
        let usesGeneratedArtifactCards = structuredDelivery
        markdownView.isHidden = isUser || searchBody != nil || usesGeneratedArtifactCards
        if message.role == .assistant, searchBody == nil {
            let firstFill = markdownView.streamIdentity != AnyHashable(message.id)
            let textSizeChanged = markdownView.refreshTextSize()
            if firstFill {
                finishesStreamWhenStill = false
            }
            markdownView.streamIdentity = message.id
            let appended = !firstFill && !textSizeChanged && (markdownText.map {
                message.text.utf8.count > $0.utf8.count && message.text.hasPrefix($0)
            } ?? false)
            if shouldStream, appended, ChatMotion.allows(.comet) || ChatMotion.allows(.code) {
                markdownView.accentChunk(message.text)
            } else if !shouldStream {
                markdownView.accent?.finishAccent()
            } else if firstFill || textSizeChanged || markdownText != message.text {
                markdownView.accent?.resetAccent()
            }
            let animates = ChatMotion.allows(.ink) && (appended || firstFill || markdownText == message.text)
            if shouldStream, animates { markdownView.prepareInk() }
            // The update that ends a reply often brings its last chunk too.
            // Turning streaming off now would show that chunk and the text
            // still fading at once, so it stays on until the label is still.
            if !shouldStream, animates, !firstFill, markdownView.isStreaming {
                finishesStreamWhenStill = true
            } else {
                finishesStreamWhenStill = false
                markdownView.isStreaming = shouldStream && animates
            }
            if firstFill || markdownText != message.text || textSizeChanged {
                ChatPerformance.measure("markdown") {
                    let content = markdownView.document(id: message.id, text: message.text)
                    requestedMarkdown = content
                    markdownText = message.text
                    if firstFill || !markdownView.isStreaming || textSizeChanged {
                        markdownView.setContentImmediately(content)
                    } else {
                        markdownView.setContent(content)
                    }
                }
            }
            if finishesStreamWhenStill, !markdownView.streamLabel.isAnimating {
                finishStream()
            }
        }
        attachments = Self.mediaAttachments(of: message)
        attachmentsView.show(attachments, trailing: isUser, animated: isSameMessage)
        showsFooter = MessageFooterView.shows(message)
        footer.isHidden = !showsFooter
        retryButton.isHidden = message.failure == nil
        if showsFooter {
            footer.show(message)
        }
        setNeedsLayout()
    }

    private func updateGeneratedArtifactCards() {
        generatedFilesHeading.isHidden = !structuredDelivery
        let entries = Self.deliveryCards(artifacts: generatedArtifactLinks, documents: deliveryDocuments)
        guard generatedArtifactCards.map(\.entry) != entries else { return }
        generatedArtifactCards.forEach { $0.removeFromSuperview() }
        generatedArtifactCards = entries.map { entry in
            let card = GeneratedArtifactCard(entry: entry)
            card.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                if let id = entry.artifactID {
                    onOpenArtifact?(id)
                } else if let item = entry.attachment {
                    onPreview?(item)
                }
            }, for: .touchUpInside)
            generatedFilesCard.addSubview(card)
            return card
        }
        generatedFilesHeading.isHidden = !structuredDelivery
        updateGeneratedFilesCardAppearance()
        setNeedsLayout()
    }

    /// 文件卡片的宽度：用户消息沿用原宽度，智能体消息去掉两侧内缩，与交付区卡片同宽。
    private static func attachmentCardWidth(for attachmentWidth: CGFloat, user: Bool) -> CGFloat {
        let inset = user ? 0 : generatedFilesCardHorizontalPadding * 2
        return min(350, max(1, attachmentWidth - inset))
    }

    /// 构建产物在前，本轮交付的文件随后；两者是同一张卡片，只有动作不同。
    private static func deliveryCards(
        artifacts: [GeneratedArtifactLink],
        documents: [ComposerAttachment],
    ) -> [DeliveryCardEntry] {
        artifacts.map { link in
            DeliveryCardEntry(
                name: link.name,
                metadata: UserAttachmentCardStyle.metadata(
                    forFileName: link.name,
                    byteCount: DistributionPackages.artifactByteCount(id: link.id),
                ),
                artifactID: link.id,
                attachment: nil,
            )
        } + documents.map { item in
            DeliveryCardEntry(
                name: item.name,
                metadata: UserAttachmentCardStyle.metadata(for: item, delivery: true),
                artifactID: nil,
                attachment: item,
            )
        }
    }

    /// 交付区承载本轮交付的文件；图片仍交给附件区的预览。
    private static func deliveryDocuments(in message: ChatMessage) -> [ComposerAttachment] {
        guard message.role == .assistant, message.isGeneratedFiles, message.searchBody == nil else { return [] }
        return message.attachments.filter { !$0.isImage }
    }

    /// 附件区只画图片；交付文件由交付区卡片负责，同一条消息不再出现两张大小不同的卡。
    private static func mediaAttachments(of message: ChatMessage) -> [ComposerAttachment] {
        guard message.role == .assistant, message.isGeneratedFiles, message.searchBody == nil else {
            return message.attachments
        }
        return message.attachments.filter { $0.isImage }
    }

    private static func generatedArtifactLinks(in text: String) -> [GeneratedArtifactLink] {
        let pattern = #"\[((?:\\.|[^\]])+)\]\(apelin-artifact://share/([A-Za-z0-9._-]+)\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let nameRange = Range(match.range(at: 1), in: text),
                  let idRange = Range(match.range(at: 2), in: text)
            else { return nil }
            return GeneratedArtifactLink(name: unescapeGeneratedFileName(String(text[nameRange])), id: String(text[idRange]))
        }
    }

    private static func unescapeGeneratedFileName(_ value: String) -> String {
        let characters = Array(value)
        var result = ""
        var index = 0
        while index < characters.count {
            if characters[index] == "\\", index + 1 < characters.count {
                index += 1
            }
            result.append(characters[index])
            index += 1
        }
        return result
    }

    private static func usesStructuredDelivery(
        _ message: ChatMessage,
        links: [GeneratedArtifactLink],
        documents: [ComposerAttachment],
    ) -> Bool {
        message.role == .assistant && message.isGeneratedFiles && message.searchBody == nil
            && (!links.isEmpty || !documents.isEmpty
                || message.text.trimmingCharacters(in: .whitespacesAndNewlines) == String(localized: "Files generated this turn:"))
    }

    private static func generatedArtifactContentHeight(count: Int) -> CGFloat {
        let heading = ceil(UIFont.preferredFont(forTextStyle: .footnote).lineHeight)
        guard count > 0 else { return heading }
        return heading + generatedArtifactCardSpacing + CGFloat(count) * UserAttachmentCardStyle.height
            + CGFloat(max(0, count - 1)) * generatedArtifactCardSpacing
    }

    func flightTarget(for id: UUID, in host: UIView) -> CGRect? {
        guard shownID == id, isUser, window != nil else { return nil }
        let destination: UIView = bubble.isHidden ? attachmentsView : bubble
        guard !destination.isHidden, !destination.bounds.isEmpty else { return nil }
        return destination.convert(destination.bounds, to: host)
    }

    @objc dynamic func endStreamAccents(animated: Bool) {
        if animated { markdownView.accent?.finishAccent() }
        else { markdownView.accent?.resetAccent() }
    }

    private func finishStream() {
        finishesStreamWhenStill = false
        markdownView.isStreaming = false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let content = bounds.inset(by: Self.insets(for: bounds.width, generatedFilesFollowing: showsGeneratedFilesCard))
        let hasText = searchBody != nil || (isUser ? label.attributedText.length > 0 : markdownText?.isEmpty == false)
        let available = Self.textWidth(for: bounds.width, user: true)
        let textSize: CGSize?
        if let searchBody, isUser {
            textSize = ChatSearchText.size(searchBody.text, width: available)
        } else {
            textSize = isUser && hasText ? label.sizeThatFits(CGSize(width: available, height: 0)) : nil
        }
        let documentWidth = isUser ? Self.bubbleWidth(textSize: textSize, available: available) : 350
        let attachmentWidth = isUser ? available + Self.textPadding * 2 : content.width
        // 附件有自己的卡片宽度，不随一两个字的消息缩成小气泡。
        // 智能体消息的文件卡片按交付区卡片的内缩与宽度摆放，两种卡片大小一致。
        let attachmentCardWidth = Self.attachmentCardWidth(for: attachmentWidth, user: isUser)
        attachmentsView.documentWidthLimit = attachmentCardWidth
        attachmentsView.documentInset = isUser ? 0 : Self.generatedFilesCardHorizontalPadding
        attachmentsView.previewHeightLimit = attachmentHeightLimit
        attachmentsView.displayScale = displayScale
        let attachmentHeight = MessageAttachmentsView.height(
            for: attachments,
            width: attachmentWidth,
            documentWidthLimit: attachmentCardWidth,
            maximumPreviewHeight: attachmentHeightLimit,
            displayScale: displayScale,
            userAttachment: isUser,
        )
        let gap = hasText && attachmentHeight > 0 ? ChatMarkdownView.blockSpacing : 0
        let footerHeight = showsFooter ? MessageFooterView.height + Self.footerSpacing : 0
        let retryReserve = retryButton.isHidden ? 0 : Self.retrySpacing + Self.retryButtonHeight
        if isUser {
            let textHeight = textSize.map { ceil($0.height) + Self.textPadding * 2 } ?? 0
            let width = documentWidth
            let senderHeight = senderLabel.isHidden ? 0 : Self.senderHeight
            // over the bubble, at its trailing edge
            senderLabel.textAlignment = laysOutRightToLeft ? .left : .right
            senderLabel.frame = CGRect(
                x: content.minX,
                y: content.minY,
                width: content.width,
                height: ceil(Self.senderFont.lineHeight),
            )
            let top = content.minY + senderHeight
            attachmentsView.frame = directionalFrame(CGRect(
                x: content.maxX - attachmentWidth,
                y: top,
                width: attachmentWidth,
                height: attachmentHeight,
            ))
            bubble.frame = directionalFrame(CGRect(
                x: content.maxX - width,
                y: top + attachmentHeight + gap,
                width: width,
                height: textHeight,
            ))
            label.frame = bubble.frame.insetBy(dx: Self.textPadding, dy: Self.textPadding)
            searchText.place(in: label.frame)
            if showsFooter {
                // under the bubble, at its trailing edge
                let footerWidth = min(footer.contentWidth, content.width)
                footer.frame = directionalFrame(CGRect(
                    x: content.maxX - footerWidth,
                    y: top + attachmentHeight + gap + textHeight + Self.footerSpacing,
                    width: footerWidth,
                    height: MessageFooterView.height,
                ))
            }
        } else {
            let usesGeneratedArtifactCards = structuredDelivery
            let cardHorizontalPadding = showsGeneratedFilesCard && !usesGeneratedArtifactCards ? Self.generatedFilesCardHorizontalPadding : 0
            let cardTopPadding = showsGeneratedFilesCard && !usesGeneratedArtifactCards ? Self.generatedFilesCardTopPadding : 0
            let cardBottomPadding = showsGeneratedFilesCard ? Self.generatedFilesCardBottomPadding : 0
            let textHeight = usesGeneratedArtifactCards
                ? Self.generatedArtifactContentHeight(count: generatedArtifactCards.count)
                : hasText ? max(0, content.height - attachmentHeight - gap - footerHeight - retryReserve - cardTopPadding - cardBottomPadding) : 0
            if showsGeneratedFilesCard {
                generatedFilesCard.frame = CGRect(
                    x: content.minX,
                    y: content.minY,
                    width: content.width,
                    height: textHeight + cardTopPadding + cardBottomPadding,
                )
                if usesGeneratedArtifactCards {
                    let headingHeight = ceil(generatedFilesHeading.font.lineHeight)
                    generatedFilesHeading.frame = generatedFilesCard.directionalFrame(CGRect(
                        x: Self.generatedFilesCardHorizontalPadding,
                        y: 0,
                        width: max(1, generatedFilesCard.bounds.width - Self.generatedFilesCardHorizontalPadding * 2),
                        height: headingHeight,
                    ))
                    var cardY = headingHeight + Self.generatedArtifactCardSpacing
                    let cardWidth = min(350, max(1, generatedFilesCard.bounds.width - Self.generatedFilesCardHorizontalPadding * 2))
                    for card in generatedArtifactCards {
                        card.frame = generatedFilesCard.directionalFrame(CGRect(
                            x: Self.generatedFilesCardHorizontalPadding,
                            y: cardY,
                            width: cardWidth,
                            height: UserAttachmentCardStyle.height,
                        ))
                        cardY += UserAttachmentCardStyle.height + Self.generatedArtifactCardSpacing
                    }
                    markdownView.frame = .zero
                } else {
                    markdownView.frame = CGRect(
                        x: generatedFilesCard.frame.minX + cardHorizontalPadding,
                        y: generatedFilesCard.frame.minY + cardTopPadding,
                        width: generatedFilesCard.frame.width - cardHorizontalPadding * 2,
                        height: textHeight,
                    )
                    generatedFilesHeading.frame = .zero
                    generatedArtifactCards.forEach { $0.frame = .zero }
                }
            } else {
                generatedFilesCard.frame = .zero
                markdownView.frame = CGRect(x: content.minX, y: content.minY, width: content.width, height: textHeight)
            }
            if searchBody != nil {
                searchText.place(in: markdownView.frame)
            } else if !usesGeneratedArtifactCards {
                markdownView.trackedScrollView = superview as? UIScrollView
                publishDocumentHeight()
            }
            attachmentsView.frame = CGRect(
                x: content.minX,
                y: content.minY + textHeight + cardTopPadding + cardBottomPadding + gap,
                width: content.width,
                height: attachmentHeight,
            )
            if showsFooter {
                // under the reply, at its leading edge
                let footerWidth = min(footer.contentWidth, content.width)
                footer.frame = directionalFrame(CGRect(
                    x: content.minX,
                    y: content.minY + textHeight + cardTopPadding + cardBottomPadding + gap + attachmentHeight + Self.footerSpacing,
                    width: footerWidth,
                    height: MessageFooterView.height,
                ))
            }
            if !retryButton.isHidden {
                retryButton.sizeToFit()
                let buttonWidth = min(content.width, max(110, ceil(retryButton.intrinsicContentSize.width)))
                let retryY = content.minY + textHeight + cardTopPadding + cardBottomPadding + gap + attachmentHeight
                    + (showsFooter ? Self.footerSpacing + MessageFooterView.height : 0) + Self.retrySpacing
                retryButton.frame = directionalFrame(CGRect(
                    x: content.minX,
                    y: retryY,
                    width: buttonWidth,
                    height: Self.retryButtonHeight,
                ))
            }
        }
    }

    /// 仅把已经应用的快照写入测高缓存；等待中的新文本不借用旧文档标签。
    private func publishDocumentHeight() {
        let width = markdownView.bounds.width
        let textSize = UIApplication.shared.preferredContentSizeCategory
        guard width > 1, let text = markdownText, !text.isEmpty, let id = shownID,
              markdownView.content === requestedMarkdown
        else { return }
        let height: CGFloat
        if let cached = ChatRowHeights.height(id: id, text: text, width: width, textSize: textSize.rawValue) {
            height = cached
        } else {
            height = ChatPerformance.measure("document") {
                markdownView.boundingSize(for: width).height
            }
            guard height.isFinite, height >= 0 else { return }
            ChatRowHeights.store(height, id: id, text: text, width: width, textSize: textSize.rawValue)
        }
        publishedDocumentHeight = (CGSize(width: width, height: height), textSize)
        if let estimate = estimatedDocumentHeight {
            estimatedDocumentHeight = nil
            if estimate.width == width, ceil(estimate.height) != ceil(height) {
                onDocumentHeightChange?()
            }
        }
    }

    /// 文档尚未应用就离屏时，不能把临时高度永久留在列表的行高缓存里。
    @objc dynamic func discardEstimatedHeight() {
        guard estimatedDocumentHeight != nil else { return }
        estimatedDocumentHeight = nil
        onDocumentHeightChange?()
    }

    private func liveDocumentHeight(for message: ChatMessage, width: CGFloat) -> CGFloat? {
        guard shownID == message.id, markdownView.isStreaming,
              let measurement = publishedDocumentHeight, measurement.size.width == width,
              measurement.textSize == UIApplication.shared.preferredContentSizeCategory
        else { return nil }
        estimatedDocumentHeight = measurement.size
        return measurement.size.height
    }

    static func height(
        for message: ChatMessage,
        width: CGFloat,
        maximumAttachmentHeight: CGFloat,
        displayScale: CGFloat,
        commandNameRange: NSRange? = nil,
        mountedRow: ChatMessageRow? = nil,
    ) -> CGFloat {
        let user = message.role == .user
        let textSizeCategory = UIApplication.shared.preferredContentSizeCategory
        if sizingMarkdownTextSize != textSizeCategory {
            sizingMarkdownTextSize = textSizeCategory
            sizingMarkdown = ChatMarkdownView()
        }
        sizingMarkdown.usesFileLinkColors = message.isGeneratedFiles
        let available = textWidth(for: width, user: user)
        let artifactLinks = !user && message.isGeneratedFiles && message.searchBody == nil
            ? Self.generatedArtifactLinks(in: message.text)
            : []
        let documents = user ? [] : Self.deliveryDocuments(in: message)
        let usesGeneratedArtifactCards = Self.usesStructuredDelivery(message, links: artifactLinks, documents: documents)
        let cardContentHeight = usesGeneratedArtifactCards
            ? Self.generatedArtifactContentHeight(count: artifactLinks.count + documents.count)
            : 0
        let cardHorizontalPadding = !user && message.isGeneratedFiles && !usesGeneratedArtifactCards ? generatedFilesCardHorizontalPadding : 0
        let markdownWidth = max(1, available - cardHorizontalPadding * 2)
        let userTextSize: CGSize?
        if user, let body = message.searchBody {
            userTextSize = ChatSearchText.size(body.text, width: available)
        } else {
            userTextSize = user && !message.text.isEmpty ? textSize(message.text, width: available, commandNameRange: commandNameRange) : nil
        }
        let textHeight: CGFloat
        if usesGeneratedArtifactCards {
            textHeight = cardContentHeight
        } else if let userTextSize {
            textHeight = ceil(userTextSize.height) + textPadding * 2
        } else if let body = message.searchBody {
            textHeight = ChatSearchText.size(body.text, width: markdownWidth).height
        } else if message.text.isEmpty {
            textHeight = 0
        } else if let document = ChatRowHeights.height(id: message.id, text: message.text, width: markdownWidth,
                                                      textSize: textSizeCategory.rawValue) {
            textHeight = ceil(document)
        } else if let current = mountedRow?.liveDocumentHeight(for: message, width: markdownWidth) {
            textHeight = ceil(current)
        } else {
            let document = ChatPerformance.measure("height") { () -> CGFloat in
                let content = sizingMarkdown.document(id: message.id, text: message.text)
                if sizingMarkdown.content !== content {
                    sizingMarkdown.setContentImmediately(content)
                }
                return sizingMarkdown.boundingSize(for: markdownWidth).height
            }
            ChatRowHeights.store(document, id: message.id, text: message.text, width: markdownWidth,
                                 textSize: textSizeCategory.rawValue)
            textHeight = ceil(document)
        }
        let insets = Self.insets(for: width, generatedFilesFollowing: !user && message.isGeneratedFiles)
        let contentWidth = max(1, width - insets.left - insets.right)
        let attachmentWidth = user ? available + textPadding * 2 : contentWidth
        let attachmentCardWidth = Self.attachmentCardWidth(for: attachmentWidth, user: user)
        let attachmentHeight = MessageAttachmentsView.height(
            for: user ? message.attachments : Self.mediaAttachments(of: message),
            width: attachmentWidth,
            documentWidthLimit: attachmentCardWidth,
            maximumPreviewHeight: maximumAttachmentHeight,
            displayScale: displayScale,
            userAttachment: user,
        )
        let gap = textHeight > 0 && attachmentHeight > 0 ? ChatMarkdownView.blockSpacing : 0
        let senderHeight = user && message.sender != nil ? Self.senderHeight : 0
        let footerHeight = MessageFooterView.shows(message) ? MessageFooterView.height + footerSpacing : 0
        let retryReserve = message.failure == nil ? 0 : Self.retrySpacing + Self.retryButtonHeight
        let generatedFilesCardHeight = !user && message.isGeneratedFiles
            ? (usesGeneratedArtifactCards ? generatedFilesCardBottomPadding : generatedFilesCardTopPadding + generatedFilesCardBottomPadding)
            : 0
        return senderHeight + textHeight + generatedFilesCardHeight + attachmentHeight + gap + footerHeight + retryReserve + insets.top + insets.bottom
    }

    private static var senderFont: UIFont {
        .preferredFont(forTextStyle: .footnote)
    }

    /// The sender line and the space under it.
    private static var senderHeight: CGFloat {
        ceil(senderFont.lineHeight) + senderSpacing
    }

    /// A bubble fits its text; one with no text leaves its attachments the full width.
    private static func bubbleWidth(textSize: CGSize?, available: CGFloat) -> CGFloat {
        (textSize.map { ceil($0.width) } ?? available) + textPadding * 2
    }

    private static func textWidth(for width: CGFloat, user: Bool) -> CGFloat {
        let insets = Self.insets(for: width)
        let available = width - insets.left - insets.right
        return max(user ? min(800, available - userContentPadding * 2) - textPadding * 2 : available, 1)
    }

    /// Measured by Litext, which draws the text with CoreText and pins its first
    /// line to the top of the label. TextKit's `boundingRect` gives shorter
    /// lines wherever a fallback font brings a taller ascent and descent, as
    /// PingFang does for Chinese, and the text then sat low in its bubble.
    private static func textSize(_ text: String, width: CGFloat, commandNameRange: NSRange? = nil) -> CGSize {
        sizingLabel.attributedText = attributedText(text, commandNameRange: commandNameRange)
        return sizingLabel.sizeThatFits(CGSize(width: width, height: 0))
    }

    private static func attributedText(_ text: String, commandNameRange: NSRange? = nil) -> NSAttributedString {
        let value = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.label])
        if let range = commandNameRange, range.location >= 0, range.length > 0, NSMaxRange(range) <= value.length {
            value.addAttributes(ComposerCommandStyle.attributes(font: font), range: range)
        }
        return value
    }

    private static var font: UIFont {
        .preferredFont(forTextStyle: .body)
    }
}

private struct GeneratedArtifactLink: Equatable {
    var name: String
    var id: String
}

/// 交付区一张卡片：构建产物或本轮交付的文件，外观完全一致。
private struct DeliveryCardEntry: Equatable {
    let name: String
    /// 与文件类型一起算好：交付文件带时长，构建产物只有类型和大小。
    let metadata: String
    /// 构建产物走分享；文件走预览。两者只留其一。
    let artifactID: String?
    let attachment: ComposerAttachment?
}

private final class GeneratedArtifactCard: UIControl {
    let entry: DeliveryCardEntry
    private let icon = UIImageView()
    private let name = UILabel()
    private let metadata = UILabel()
    private let disclosure = UIImageView(image: UIImage(systemName: "chevron.forward"))

    init(entry: DeliveryCardEntry) {
        self.entry = entry
        super.init(frame: .zero)
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        clipsToBounds = true

        icon.layer.cornerRadius = 12
        icon.clipsToBounds = true
        icon.contentMode = .center
        name.font = UserAttachmentCardStyle.titleFont
        name.adjustsFontForContentSizeCategory = true
        name.numberOfLines = 2
        name.lineBreakMode = .byTruncatingMiddle
        name.text = entry.name
        metadata.font = .preferredFont(forTextStyle: .caption1)
        metadata.adjustsFontForContentSizeCategory = true
        metadata.textColor = .secondaryLabel
        metadata.lineBreakMode = .byTruncatingMiddle
        metadata.text = entry.metadata
        disclosure.contentMode = .scaleAspectFit
        disclosure.tintColor = .tertiaryLabel
        for view in [icon, name, metadata, disclosure] {
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = entry.name
        accessibilityValue = metadata.text
        if entry.attachment != nil {
            addInteraction(UIContextMenuInteraction(delegate: self))
        }
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(entry:)")
    }

    func updateAppearance() {
        backgroundColor = UserAttachmentCardStyle.surfaceColor
        layer.borderColor = UserAttachmentCardStyle.borderColor.resolvedColor(with: traitCollection).cgColor
        let color = UserAttachmentCardStyle.color(forFileName: entry.name)
        icon.image = UserAttachmentCardStyle.image(forFileName: entry.name)
        icon.tintColor = color
        icon.backgroundColor = color.withAlphaComponent(0.10)
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard previousTraitCollection?.hasDifferentColorAppearance(comparedTo: traitCollection) == true
                || previousTraitCollection?.accessibilityContrast != traitCollection.accessibilityContrast
        else { return }
        updateAppearance()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let content = bounds.insetBy(dx: 12, dy: 12)
        let iconSide = min(44, content.height)
        icon.frame = directionalFrame(CGRect(x: content.minX, y: content.midY - iconSide / 2, width: iconSide, height: iconSide))
        let textX = content.minX + iconSide + 12
        let textWidth = max(0, content.maxX - textX - 20)
        let metadataHeight = min(ceil(metadata.font.lineHeight), content.height)
        let nameHeight = max(0, min(ceil(name.font.lineHeight * 2), content.height - metadataHeight - 6))
        name.frame = directionalFrame(CGRect(x: textX, y: content.minY, width: textWidth, height: nameHeight))
        metadata.frame = directionalFrame(CGRect(x: textX, y: content.minY + nameHeight + 6, width: textWidth, height: metadataHeight))
        disclosure.frame = directionalFrame(CGRect(x: content.maxX - 10, y: content.midY - 6, width: 8, height: 12))
    }
}

extension GeneratedArtifactCard {
    /// 交付文件保留原来的长按：预览与分享；构建产物没有这一项。
    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation _: CGPoint,
    ) -> UIContextMenuConfiguration? {
        guard let attachment = entry.attachment else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            return UIMenu(children: [
                UIAction(title: "预览", image: UIImage(systemName: "eye")) { [weak self] _ in
                    self?.sendActions(for: .touchUpInside)
                },
                UIAction(title: "分享", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                    guard let self else { return }
                    UserAttachmentSharing.present(attachment, from: self)
                },
            ])
        }
    }
}

extension ChatMessageRow: TextLabelViewDelegate {
    func textLabelView(
        _ label: TextLabelView,
        editMenuForSelection selection: NSRange,
        suggestedActions: [UIMenuElement],
    ) -> UIMenu? {
        ChatSelectionMenu.menu(for: label, selection: selection, suggestedActions: suggestedActions)
    }
}
