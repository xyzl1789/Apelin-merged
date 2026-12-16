import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import PDFKit
import QuickLookThumbnailing
import UIKit

/// 分享原始附件；分享结束前保留独立临时副本。
enum UserAttachmentSharing {
    @MainActor
    static func present(_ attachment: ComposerAttachment, from sourceView: UIView) {
        let root = sourceView.window?.rootViewController
        var presenter = root
        while let current = presenter?.presentedViewController {
            presenter = current
        }
        if let navigation = presenter as? UINavigationController { presenter = navigation.visibleViewController ?? navigation }
        if let tab = presenter as? UITabBarController { presenter = tab.selectedViewController ?? tab }
        guard let presenter, presenter.viewIfLoaded?.window != nil else { return }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Apelin-Attachment-Share-\(UUID().uuidString)", isDirectory: true)
        let name = (attachment.name as NSString).lastPathComponent
        let safeName = name.isEmpty || name == "." || name == ".." || name.contains("\0") ? "附件" : name
        let file = directory.appendingPathComponent(safeName)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let original = attachment.fileURL {
                try FileManager.default.copyItem(at: original, to: file)
            } else {
                try attachment.data.write(to: file, options: .atomic)
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            presenter.presentNotice(title: "Unable to Share", message: error.localizedDescription)
            return
        }
        let activity = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        activity.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: directory)
        }
        if let popover = activity.popoverPresentationController {
            popover.sourceView = sourceView
            popover.sourceRect = sourceView.bounds
        }
        presenter.present(activity, animated: true)
    }
}

/// Presentation thumbnails never replace the original attachment or its MIME type.
@MainActor
final class MessageAttachmentPreviews {
    static let shared = MessageAttachmentPreviews()
    private final class Result: NSObject {
        let image: UIImage?
        /// The original's pixels, upright, when ImageIO read it: the
        /// thumbnail is never larger than 1080 pixels a side.
        let pixelSize: CGSize?
        init(_ image: UIImage?, pixelSize: CGSize? = nil) {
            self.image = image
            self.pixelSize = pixelSize
        }
    }

    private let cache = NSCache<NSUUID, Result>()
    private var pending: [UUID: [() -> Void]] = [:]
    private let durations = NSCache<NSUUID, NSNumber>()
    private var pendingDurations: [UUID: [() -> Void]] = [:]

    /// 时长独立缓存，缩略图完成或失败都不会覆盖它。
    func durationText(for attachment: ComposerAttachment) -> String? {
        guard let number = durations.object(forKey: attachment.id as NSUUID), number.doubleValue >= 0 else { return nil }
        let seconds = Int(number.doubleValue.rounded())
        if seconds >= 3600 {
            return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func prepareDuration(_ attachment: ComposerAttachment, completion: @escaping () -> Void) {
        let type = attachment.mimeType.flatMap { UTType(mimeType: $0) }
            ?? UTType(filenameExtension: (attachment.name as NSString).pathExtension)
        guard type?.conforms(to: .movie) == true || type?.conforms(to: .audio) == true,
              durations.object(forKey: attachment.id as NSUUID) == nil
        else { return }
        if pendingDurations[attachment.id] != nil {
            pendingDurations[attachment.id]?.append(completion)
            return
        }
        pendingDurations[attachment.id] = [completion]
        Task { @MainActor [self] in
            var temporary: URL?
            let mediaURL: URL?
            if let url = attachment.fileURL {
                mediaURL = url
            } else {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                temporary = folder
                let file = folder.appendingPathComponent("media." + (attachment.name as NSString).pathExtension)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try attachment.export(to: file)
                    mediaURL = file
                } catch { mediaURL = nil }
            }
            defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
            let duration: CMTime?
            if let mediaURL { duration = try? await AVURLAsset(url: mediaURL).load(.duration) }
            else { duration = nil }
            let seconds = duration.map { CMTimeGetSeconds($0) } ?? -1
            let value = seconds.isFinite && seconds >= 0 && seconds < 1_000_000_000 ? seconds : -1
            durations.setObject(NSNumber(value: value), forKey: attachment.id as NSUUID)
            let callbacks = pendingDurations.removeValue(forKey: attachment.id) ?? []
            callbacks.forEach { $0() }
        }
    }

    private init() {
        cache.countLimit = 128
        durations.countLimit = 128
        cache.totalCostLimit = 32 * 1024 * 1024
    }

    func image(for attachment: ComposerAttachment) -> UIImage? {
        result(for: attachment).image
    }

    /// The original image's size in pixels, upright; nil for a PDF page or a
    /// Quick Look thumbnail.
    func pixelSize(for attachment: ComposerAttachment) -> CGSize? {
        result(for: attachment).pixelSize
    }

    private func result(for attachment: ComposerAttachment) -> Result {
        if let result = cache.object(forKey: attachment.id as NSUUID) {
            return result
        }
        let result: Result
        if let source = attachment.imageSource(),
           let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceThumbnailMaxPixelSize: 1080,
               kCGImageSourceCreateThumbnailWithTransform: true,
           ] as CFDictionary)
        {
            result = Result(UIImage(cgImage: thumbnail), pixelSize: Self.uprightPixelSize(source))
        } else if attachment.mimeType == "application/pdf" || attachment.data.starts(with: Data("%PDF".utf8)),
                  let page = (attachment.fileURL.flatMap { PDFDocument(url: $0) } ?? PDFDocument(data: attachment.data))?.page(at: 0)
        {
            result = Result(page.thumbnail(of: CGSize(width: 540, height: 720), for: .mediaBox))
        } else {
            // left uncached, so `prepare` can still ask Quick Look
            return Result(nil)
        }
        store(result, for: attachment.id)
        return result
    }

    private static func uprightPixelSize(_ source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0
        else { return nil }
        // EXIF orientations 5 to 8 turn the picture a quarter
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5 ... 8).contains(orientation)
            ? CGSize(width: height, height: width)
            : CGSize(width: width, height: height)
    }

    func prepare(_ attachment: ComposerAttachment, completion: @escaping () -> Void) {
        prepareDuration(attachment, completion: completion)
        guard image(for: attachment) == nil,
              cache.object(forKey: attachment.id as NSUUID) == nil
        else { return }
        if pending[attachment.id] != nil {
            pending[attachment.id]?.append(completion)
            return
        }
        if (attachment.name as NSString).pathExtension.lowercased() == "svg" || attachment.mimeType == "image/svg+xml" {
            pending[attachment.id] = [completion]
            AttachmentSVGThumbnails.shared.render(attachment) { [weak self] image in
                self?.finish(image, for: attachment.id)
            }
            return
        }
        // 不能解码的图片仍尝试系统缩略图；只有真正的纯文本保留类型图标。
        guard attachment.text == nil || attachment.isImage,
              !ChatInlineFiles.isTextPath(attachment.name) || attachment.isImage
        else { return }
        pending[attachment.id] = [completion]
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = directory.appendingPathComponent((attachment.name as NSString).lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try attachment.export(to: file)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            DispatchQueue.main.async { [self] in finish(nil, for: attachment.id) }
            return
        }
        let request = QLThumbnailGenerator.Request(
            fileAt: file,
            size: CGSize(width: 540, height: 540),
            scale: 2,
            representationTypes: .thumbnail,
        )
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
            let image = representation?.type == .thumbnail ? representation?.uiImage : nil
            DispatchQueue.main.async { [self] in
                try? FileManager.default.removeItem(at: directory)
                finish(image, for: attachment.id)
            }
        }
    }

    @objc dynamic private func store(_ result: Result, for id: UUID) {
        let cost = result.image?.cgImage.map { $0.bytesPerRow * $0.height } ?? 1
        cache.setObject(result, forKey: id as NSUUID, cost: cost)
    }

    @objc dynamic private func finish(_ image: UIImage?, for id: UUID) {
        store(Result(image), for: id)
        let callbacks = pending.removeValue(forKey: id) ?? []
        callbacks.forEach { $0() }
    }
}
