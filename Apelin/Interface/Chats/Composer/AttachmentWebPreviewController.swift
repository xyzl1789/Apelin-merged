import Foundation
import UIKit
import UniformTypeIdentifiers

/// 附件网页只读取本次交付的内存副本；不向网页暴露本地路径或插件桥。
final class AttachmentWebResources: URLProtocol {
    static let scheme = "apelin-attachment-preview"
    struct Resource: Sendable {
        let data: Data
        let mime: String
    }
    private static let lock = NSLock()
    private static var registered = false
    private static var sessions: [String: [String: Resource]] = [:]

    static let policy = "default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval' apelin-attachment-preview: data: blob:; style-src 'unsafe-inline' apelin-attachment-preview: data:; img-src apelin-attachment-preview: data: blob:; font-src apelin-attachment-preview: data:; media-src apelin-attachment-preview: data: blob:; connect-src apelin-attachment-preview:; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"

    static func register(_ resources: [String: Resource], host: String) {
        lock.lock()
        defer { lock.unlock() }
        if !registered {
            URLProtocol.registerClass(AttachmentWebResources.self)
            registered = true
        }
        sessions[host] = resources
    }

    static func remove(host: String) {
        lock.lock()
        defer { lock.unlock() }
        sessions.removeValue(forKey: host)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme?.lowercased() == scheme
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              url.user == nil, url.password == nil,
              request.httpMethod == nil || request.httpMethod == "GET"
        else { fail(); return }
        lockResources(url: url, host: host)
    }

    private func lockResources(url: URL, host: String) {
        Self.lock.lock()
        let resource = Self.sessions[host]?[url.path]
        Self.lock.unlock()
        guard let resource,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": resource.mime,
                "Content-Security-Policy": Self.policy,
                "Access-Control-Allow-Origin": "*",
                "Cache-Control": "no-store",
                "X-Content-Type-Options": "nosniff",
              ]) else { fail(); return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: resource.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func fail() { client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)) }
    override func stopLoading() {}
}

/// 使用应用现有的进程内网页引擎；iframe 禁止同源访问、弹窗、表单与顶层导航。
/// 本地脚本、CSS 动画和 Canvas 可运行，远程资源不在附件预览中自动联网加载。
final class AttachmentWebPreviewController: UIViewController, UIWebViewDelegate {
    private let attachment: ComposerAttachment
    private let companions: [ComposerAttachment]
    private let paths: [UUID: String]
    private let host = UUID().uuidString.lowercased()
    private let webView = UIWebView(frame: .zero)
    private let status = UILabel()
    private var loadingTask: Task<Void, Never>?
    private var registered = false

    static func supports(_ attachment: ComposerAttachment) -> Bool {
        let ext = (attachment.name as NSString).pathExtension.lowercased()
        return ["html", "htm", "svg"].contains(ext)
            || attachment.mimeType == "text/html" || attachment.mimeType == "image/svg+xml"
    }

    init(attachment: ComposerAttachment, companions: [ComposerAttachment] = [], paths: [UUID: String] = [:]) {
        self.attachment = attachment
        self.companions = companions
        self.paths = paths
        super.init(nibName: nil, bundle: nil)
        title = attachment.name
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(attachment:companions:)") }

    deinit {
        loadingTask?.cancel()
        AttachmentWebResources.remove(host: host)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        webView.delegate = self
        webView.backgroundColor = .white
        webView.isOpaque = false
        webView.dataDetectorTypes = []
        webView.allowsInlineMediaPlayback = true
        webView.mediaPlaybackRequiresUserAction = true
        webView.scalesPageToFit = false
        view.addSubview(webView)
        status.numberOfLines = 0
        status.font = .preferredFont(forTextStyle: .footnote)
        status.adjustsFontForContentSizeCategory = true
        status.textColor = .secondaryLabel
        status.text = "正在打开网页预览…"
        view.addSubview(status)
        let reload = UIBarButtonItem(image: UIImage(systemName: "arrow.clockwise"), style: .plain, target: self, action: #selector(reloadPage))
        reload.accessibilityLabel = "重新播放"
        let share = UIBarButtonItem(image: UIImage(systemName: "square.and.arrow.up"), style: .plain, target: self, action: #selector(shareFile))
        share.accessibilityLabel = "分享原文件"
        navigationItem.rightBarButtonItems = [share, reload]
        loadResources()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let area = view.bounds.inset(by: view.safeAreaInsets)
        let height = ceil(status.sizeThatFits(CGSize(width: max(1, area.width - 32), height: .greatestFiniteMagnitude)).height) + 20
        status.frame = CGRect(x: area.minX + 16, y: area.minY, width: max(0, area.width - 32), height: height)
        webView.frame = CGRect(x: area.minX, y: area.minY + height, width: area.width, height: max(0, area.height - height))
    }

    private func loadResources() {
        let selected = attachment
        let companions = companions
        let paths = paths
        loadingTask = Task { [weak self] in
            do {
                let resources = try await Task.detached(priority: .userInitiated) {
                    try Self.resources(selected: selected, companions: companions, paths: paths)
                }.value
                guard !Task.isCancelled, let self else { return }
                AttachmentWebResources.register(resources, host: host)
                registered = true
                reloadPage()
            } catch {
                guard !Task.isCancelled, let self else { return }
                status.text = "无法打开网页预览：\(error.localizedDescription)"
                view.setNeedsLayout()
            }
        }
    }

    nonisolated private static func resources(selected: ComposerAttachment, companions: [ComposerAttachment], paths: [UUID: String]) throws -> [String: AttachmentWebResources.Resource] {
        let selectedData = try read(selected, limit: 32 * 1024 * 1024)
        let ext = (selected.name as NSString).pathExtension.lowercased()
        let svg = ext == "svg" || selected.mimeType == "image/svg+xml"
        let document: String
        if svg {
            // SVG 以图片上下文显示，禁止 SVG 脚本访问网页；原动画由图片引擎播放。
            document = "<html><head><meta name='viewport' content='width=device-width,initial-scale=1'></head><body style='margin:0;display:grid;place-items:center;min-height:100vh'><img alt='SVG 图片' style='max-width:100%;max-height:100vh' src='data:image/svg+xml;base64,\(selectedData.base64EncodedString())'></body></html>"
        } else {
            guard let text = String(data: selectedData, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            document = text
        }
        // 策略放在任何原始内容之前，原文件保持不变。
        let prefix = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(AttachmentWebResources.policy)\">"
        let entryName = svg ? "preview.html" : resourcePath(selected, paths: paths)
        var result = ["/" + entryName: AttachmentWebResources.Resource(data: Data((prefix + document).utf8), mime: "text/html; charset=utf-8")]
        var budget = 64 * 1024 * 1024 - selectedData.count
        let grouped = Dictionary(grouping: companions.filter { $0.id != selected.id }, by: { resourcePath($0, paths: paths) })
        for (name, items) in grouped where items.count == 1 && name != entryName {
            guard let item = items.first, item.byteCount <= budget,
                  let data = try? read(item, limit: min(budget, 32 * 1024 * 1024)) else { continue }
            budget -= data.count
            let ext = (item.name as NSString).pathExtension.lowercased()
            let mime: String
            switch ext {
            case "js", "mjs": mime = "application/javascript"
            case "css": mime = "text/css"
            case "json": mime = "application/json"
            case "svg": mime = "image/svg+xml"
            default: mime = item.mimeType ?? UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
            }
            result["/" + name] = AttachmentWebResources.Resource(data: data, mime: mime)
        }
        return result
    }

    nonisolated static func read(_ attachment: ComposerAttachment, limit: Int) throws -> Data {
        guard limit > 0, attachment.byteCount <= limit else { throw CocoaError(.fileReadTooLarge) }
        if let url = attachment.fileURL {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
            return data
        }
        return attachment.data
    }

    nonisolated private static func resourcePath(_ item: ComposerAttachment, paths: [UUID: String]) -> String {
        guard let value = paths[item.id], !value.hasPrefix("/"), !value.contains("\0"),
              URLComponents(string: value)?.scheme == nil else { return safeName(item.name) }
        let components = value.split(separator: "/").map(String.init)
        guard !components.contains(".."), !components.isEmpty else { return safeName(item.name) }
        // file_show 的随机存储副本不代表用户资源目录，改用原文件名。
        if components.first == "Attachments" { return safeName(item.name) }
        return components.filter { $0 != "." }.joined(separator: "/")
    }

    nonisolated private static func safeName(_ value: String) -> String {
        let name = (value as NSString).lastPathComponent
        return name.isEmpty || name == "." || name == ".." || name.contains("\0") ? "preview.html" : name
    }

    @objc private func reloadPage() {
        guard registered else { return }
        let svg = (attachment.name as NSString).pathExtension.lowercased() == "svg" || attachment.mimeType == "image/svg+xml"
        var parts = URLComponents()
        parts.scheme = AttachmentWebResources.scheme
        parts.host = host
        parts.path = "/" + (svg ? "preview.html" : Self.resourcePath(attachment, paths: paths))
        guard let url = parts.url else { return }
        let source = url.absoluteString.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
        webView.loadHTMLString("""
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; frame-src apelin-attachment-preview:; style-src 'unsafe-inline'; base-uri 'none'">
        <style>html,body{margin:0;width:100%;height:100%;overflow:hidden}iframe{border:0;width:100%;height:100%}</style></head>
        <body><iframe sandbox="allow-scripts" title="附件预览" src="\(source)"></iframe></body></html>
        """, baseURL: nil)
        status.text = "本地动态预览 · 仅加载一同交付的资源，不自动联网。"
        view.setNeedsLayout()
    }

    @objc private func shareFile() { UserAttachmentSharing.present(attachment, from: view) }

    func webView(_ webView: UIWebView, shouldStartLoadWith request: URLRequest, navigationType: UIWebView.NavigationType) -> Bool {
        guard let url = request.url else { return false }
        return url.absoluteString == "about:blank"
            || (url.scheme == AttachmentWebResources.scheme && url.host == host)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            loadingTask?.cancel()
            webView.stopLoading()
            webView.loadHTMLString("", baseURL: nil)
            AttachmentWebResources.remove(host: host)
        }
    }
}
