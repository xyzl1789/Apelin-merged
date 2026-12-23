import AVKit
import UniformTypeIdentifiers

/// 视频和音频始终播放原文件；封面或波形只是交付卡片的展示信息。
final class AttachmentMediaPreviewController: AVPlayerViewController {
    private let attachment: ComposerAttachment
    private let directory: URL
    private var statusObservation: NSKeyValueObservation?

    static func supports(_ attachment: ComposerAttachment) -> Bool {
        if attachment.video != nil, attachment.byteCount == 0 { return false }
        let type = attachment.mimeType.flatMap { UTType(mimeType: $0) }
            ?? UTType(filenameExtension: (attachment.name as NSString).pathExtension)
        return type?.conforms(to: .movie) == true || type?.conforms(to: .audio) == true
    }

    init(attachment: ComposerAttachment) throws {
        self.attachment = attachment
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let filename = "media." + (attachment.name as NSString).pathExtension
        let file = directory.appendingPathComponent(filename)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try attachment.export(to: file)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        super.init(nibName: nil, bundle: nil)
        title = attachment.name
        player = AVPlayer(url: file)
        allowsPictureInPicturePlayback = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(attachment:)") }

    deinit {
        statusObservation?.invalidate()
        try? FileManager.default.removeItem(at: directory)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let share = UIBarButtonItem(image: UIImage(systemName: "square.and.arrow.up"), style: .plain, target: self, action: #selector(shareFile))
        share.accessibilityLabel = "分享原文件"
        navigationItem.rightBarButtonItem = share
        statusObservation = player?.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let description = item.error?.localizedDescription ?? "设备不支持此文件的媒体编码，可分享原文件到其他播放器。"
            DispatchQueue.main.async { [weak self] in
                self?.presentNotice(title: "Unable to Preview Attachment", message: description)
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        player?.play()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        player?.pause()
    }

    @objc private func shareFile() { UserAttachmentSharing.present(attachment, from: view) }
}
