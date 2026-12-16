import UIKit

/// 串行渲染 SVG 缩略图，避免聊天列表一次创建大量网页引擎。
/// SVG 在 img 上下文中渲染，脚本、外部资源及本地文件访问均不可用。
@MainActor
final class AttachmentSVGThumbnails: NSObject, UIWebViewDelegate {
    static let shared = AttachmentSVGThumbnails()
    private struct Job {
        let id = UUID()
        let attachment: ComposerAttachment
        let completion: (UIImage?) -> Void
    }
    private var jobs: [Job] = []
    private var current: Job?
    private var webView: UIWebView?
    private var timeout: DispatchWorkItem?
    private var snapshotScheduled = false

    func render(_ attachment: ComposerAttachment, completion: @escaping (UIImage?) -> Void) {
        jobs.append(Job(attachment: attachment, completion: completion))
        startNext()
    }

    private func startNext() {
        guard current == nil, !jobs.isEmpty else { return }
        let job = jobs.removeFirst()
        current = job
        snapshotScheduled = false
        Task { [weak self] in
            let data = try? await Task.detached(priority: .utility) {
                try AttachmentWebPreviewController.read(job.attachment, limit: 8 * 1024 * 1024)
            }.value
            guard let self, current?.id == job.id else { return }
            guard let data else { finish(nil); return }
            let browser = UIWebView(frame: CGRect(x: 0, y: 0, width: 540, height: 540))
            browser.isOpaque = false
            browser.backgroundColor = .clear
            browser.scrollView.backgroundColor = .clear
            browser.scrollView.isScrollEnabled = false
            browser.isUserInteractionEnabled = false
            browser.delegate = self
            webView = browser
            let deadline = DispatchWorkItem { [weak self] in
                guard let self, current?.id == job.id else { return }
                finish(nil)
            }
            timeout = deadline
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: deadline)
            browser.loadHTMLString("""
            <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'">
            <style>html,body{margin:0;width:100%;height:100%;background:transparent}img{width:100%;height:100%;object-fit:contain}</style></head>
            <body><img id="preview" alt="" src="data:image/svg+xml;base64,\(data.base64EncodedString())"></body></html>
            """, baseURL: nil)
        }
    }

    func webViewDidFinishLoad(_ webView: UIWebView) {
        guard self.webView === webView, let job = current, !snapshotScheduled else { return }
        snapshotScheduled = true
        // 文档完成后留给网页引擎一次绘制机会；此处只画离屏缩略图，不截取设备屏幕。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak webView] in
            guard let self, let webView, current?.id == job.id else { return }
            let dimensions = webView.stringByEvaluatingJavaScript(from: "(function(){var i=document.getElementById('preview');return i&&i.complete?i.naturalWidth+','+i.naturalHeight:''})()") ?? ""
            let numbers = dimensions.split(separator: ",").compactMap { Double($0) }
            guard numbers.count == 2, numbers[0].isFinite, numbers[1].isFinite,
                  numbers[0] > 0, numbers[1] > 0 else { finish(nil); return }
            let ratio = min(20, max(0.05, numbers[0] / numbers[1]))
            let size = ratio >= 1 ? CGSize(width: 540, height: 540 / ratio) : CGSize(width: 540 * ratio, height: 540)
            webView.frame.size = size
            webView.setNeedsLayout()
            webView.layoutIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak webView] in
                guard let self, let webView, current?.id == job.id else { return }
                let format = UIGraphicsImageRendererFormat()
                format.scale = 2
                format.opaque = false
                let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
                    webView.layer.render(in: context.cgContext)
                }
                finish(image)
            }
        }
    }

    func webView(_ webView: UIWebView, didFailLoadWithError error: Error) {
        guard self.webView === webView else { return }
        finish(nil)
    }

    func webView(_ webView: UIWebView, shouldStartLoadWith request: URLRequest, navigationType: UIWebView.NavigationType) -> Bool {
        request.url?.absoluteString == "about:blank"
    }

    private func finish(_ image: UIImage?) {
        guard let job = current else { return }
        timeout?.cancel()
        timeout = nil
        webView?.delegate = nil
        webView?.stopLoading()
        webView = nil
        current = nil
        job.completion(image)
        startNext()
    }
}
