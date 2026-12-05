import ApelinProtocol
import CoreFoundation
import Foundation
import WebKit

private let pluginPanelScheme = "apelin-plugin"
private let pluginPanelHandlerName = "lurosPlugin"

/// WebKit 只读取启动时冻结的字节；任何 URL 都不转换为文件路径。
private final class PluginPanelSchemeHandler: NSObject, WKURLSchemeHandler {
    private let panel: PluginHTMLPanelSnapshot
    private let host: String

    init(panel: PluginHTMLPanelSnapshot) {
        self.panel = panel
        host = panel.binding.instanceID.uuidString.lowercased()
        super.init()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              url.scheme?.lowercased() == pluginPanelScheme,
              url.host?.lowercased() == host,
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              !components.percentEncodedPath.contains("%"),
              !components.percentEncodedPath.contains("\\"),
              components.percentEncodedPath.hasPrefix("/ui/"),
              let data = panel.files[String(components.percentEncodedPath.dropFirst())] else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
            return
        }

        let path = String(components.percentEncodedPath.dropFirst())
        let fileName = path.split(separator: "/").last ?? ""
        let ext = fileName.split(separator: ".").last.map { String($0).lowercased() } ?? ""
        let mime = Self.mimeType(ext)
        let body: Data
        if ["html", "htm"].contains(ext) {
            guard let securedBody = Self.withContentPolicy(data) else {
                urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotDecodeContentData))
                return
            }
            body = securedBody
        } else {
            body = data
        }
        let response = URLResponse(url: url, mimeType: mime.type, expectedContentLength: body.count,
                                   textEncodingName: mime.encoding)
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(body)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    private static func mimeType(_ ext: String) -> (type: String, encoding: String?) {
        switch ext {
        case "html", "htm": return ("text/html", "utf-8")
        case "css": return ("text/css", "utf-8")
        case "js", "mjs": return ("application/javascript", "utf-8")
        case "json": return ("application/json", "utf-8")
        case "svg": return ("image/svg+xml", "utf-8")
        case "png": return ("image/png", nil)
        case "jpg", "jpeg": return ("image/jpeg", nil)
        case "gif": return ("image/gif", nil)
        case "webp": return ("image/webp", nil)
        case "ico": return ("image/x-icon", nil)
        case "woff": return ("font/woff", nil)
        case "woff2": return ("font/woff2", nil)
        case "ttf": return ("font/ttf", nil)
        case "otf": return ("font/otf", nil)
        default: return ("application/octet-stream", nil)
        }
    }

    /// CSP 随响应注入，不改存储字节或审核摘要；禁止网络、表单、对象与跨域 frame。
    private static func withContentPolicy(_ data: Data) -> Data? {
        guard let html = String(data: data, encoding: .utf8) else { return nil }
        let meta = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self' data:; media-src 'self' data:; connect-src 'none'; frame-src 'self'; form-action 'none'; object-src 'none'; base-uri 'none'\">"
        // 仅保留开头的标准文档类型；策略必须先于任何插件标签生效。
        let doctype = html.range(of: #"^\s*<!doctype\s+html\s*>"#, options: [.regularExpression, .caseInsensitive])
        let content = html[(doctype?.upperBound ?? html.startIndex)...]
        return Data(("<!doctype html>" + meta + content).utf8)
    }
}

@MainActor
final class PluginWebPanelController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandlerWithReply {
    private let panel: PluginHTMLPanelSnapshot
    private let status = UILabel()
    private var webView: WKWebView?
    private var schemeHandler: PluginPanelSchemeHandler?
    private var networkBlocker: WKContentRuleList?
    private var observer: NSObjectProtocol?
    private var wasInteractable = false
    private var retired = false
    private var panelMessageBusy = false

    init(panel: PluginHTMLPanelSnapshot) {
        self.panel = panel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定当前插件实例的固定面板") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = panel.title
        view.backgroundColor = .systemBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "关闭", primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            if navigationController?.presentingViewController != nil {
                navigationController?.dismiss(animated: !UIAccessibility.isReduceMotionEnabled)
            } else {
                navigationController?.popViewController(animated: !UIAccessibility.isReduceMotionEnabled)
            }
        })

        status.translatesAutoresizingMaskIntoConstraints = false
        status.font = .preferredFont(forTextStyle: .body)
        status.adjustsFontForContentSizeCategory = true
        status.textColor = .secondaryLabel
        status.textAlignment = .center
        status.numberOfLines = 0
        status.isAccessibilityElement = true
        status.accessibilityLabel = "插件面板状态"
        status.text = "正在准备受限面板…"
        status.accessibilityValue = status.text
        view.addSubview(status)
        NSLayoutConstraint.activate([
            status.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            status.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            status.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            status.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24)
        ])
        observer = NotificationCenter.default.addObserver(forName: .apelinPluginUIChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshInteractionState() }
        }
        compileNetworkBlocker()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        refreshInteractionState()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isMovingFromParent || navigationController?.isBeingDismissed == true else { return }
        retired = true
        webView?.stopLoading()
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: pluginPanelHandlerName, contentWorld: .page)
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
    }

    private func compileNetworkBlocker() {
        let rules = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#
        let identifier = "com.xyzl.apelin.plugin-panel.block-http-v1"
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rules) { [weak self] ruleList, _ in
            Task { @MainActor [weak self] in
                guard let self, !retired, let ruleList else {
                    self?.showStatus("无法确认面板联网屏蔽规则；内容未加载。")
                    return
                }
                networkBlocker = ruleList
                buildWebView(with: ruleList)
            }
        }
    }

    private func buildWebView(with ruleList: WKContentRuleList) {
        guard webView == nil,
              PluginUISlotManager.shared.canInteract,
              PluginUISlotManager.shared.current(panel.binding) != nil,
              let entryURL = panelURL() else {
            showStatus("插件实例已停止或面板已暂停；不会自动启动宿主。")
            return
        }
        let content = WKUserContentController()
        content.add(ruleList)
        content.addScriptMessageHandler(self, contentWorld: .page, name: pluginPanelHandlerName)
        content.addUserScript(WKUserScript(source: bridgeScript(), injectionTime: .atDocumentStart,
                                           forMainFrameOnly: true, in: .page))

        let configuration = WKWebViewConfiguration()
        configuration.userContentController = content
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let handler = PluginPanelSchemeHandler(panel: panel)
        // 设置只读 scheme handler 后再创建 WebView，不能向 WebKit 传入来源目录。
        configuration.setURLSchemeHandler(handler, forURLScheme: pluginPanelScheme)
        schemeHandler = handler

        let web = WKWebView(frame: .zero, configuration: configuration)
        web.translatesAutoresizingMaskIntoConstraints = false
        web.backgroundColor = .systemBackground
        web.isOpaque = false
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = false
        webView = web
        view.insertSubview(web, belowSubview: status)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor)
        ])
        wasInteractable = true
        web.load(URLRequest(url: entryURL))
    }

    private func panelURL() -> URL? {
        var components = URLComponents()
        components.scheme = pluginPanelScheme
        components.host = panel.binding.instanceID.uuidString.lowercased()
        components.path = "/" + panel.entry
        return components.url
    }

    private func bridgeScript() -> String {
        func quoted(_ value: String) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: [value], options: [.fragmentsAllowed])) ?? Data("[\"\"]".utf8)
            let text = String(decoding: data, as: UTF8.self)
            return String(text.dropFirst().dropLast())
        }
        let id = quoted(panel.binding.pluginID)
        let name = quoted(panel.title)
        let version = quoted(panel.binding.version)
        return """
        (() => {
          const channel = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.lurosPlugin;
          if (!channel) return;
          let busy = false;
          const api = Object.freeze({
            plugin: Object.freeze({id: \(id), name: \(name), version: \(version)}),
            invoke: function(method, payload) {
              if (typeof method !== 'string' || method.length === 0 || method.length > 64)
                return Promise.reject(new Error('方法名无效'));
              if (busy) return Promise.reject(new Error('已有面板调用正在处理'));
              busy = true;
              try {
                return Promise.resolve(channel.postMessage({action:'invoke', method:method, payload:payload === undefined ? null : payload}))
                  .finally(function(){busy = false;});
              } catch (error) { busy = false; return Promise.reject(error); }
            }
          });
          Object.defineProperty(window, 'luros', {value:api, writable:false, configurable:false});
        })();
        """
    }

    private func refreshInteractionState() {
        guard !retired else { return }
        let canInteract = PluginUISlotManager.shared.canInteract &&
            PluginUISlotManager.shared.current(panel.binding) != nil
        if !canInteract {
            webView?.stopLoading()
            showStatus("插件实例已停止或面板已暂停；不会自动启动宿主。")
        } else if !wasInteractable {
            if webView != nil { webView?.reload() }
            else if let networkBlocker { buildWebView(with: networkBlocker) }
        }
        wasInteractable = canInteract
    }

    private func showStatus(_ message: String) {
        status.text = message
        status.accessibilityValue = message
        status.isHidden = false
    }

    private func boundedPayloadJSON(_ value: Any) throws -> String {
        var nodes = 0
        var stringBytes = 0
        func validate(_ value: Any, depth: Int) throws {
            guard depth <= 16 else { throw AgentPluginWire.invalid }
            nodes += 1
            guard nodes <= 4096 else { throw AgentPluginWire.invalid }
            if value is NSNull { return }
            if let text = value as? String {
                guard text.utf8.count <= 64 * 1024 - stringBytes else { throw AgentPluginWire.invalid }
                stringBytes += text.utf8.count
                return
            }
            if let number = value as? NSNumber {
                guard CFGetTypeID(number) == CFBooleanGetTypeID() || number.doubleValue.isFinite else {
                    throw AgentPluginWire.invalid
                }
                return
            }
            if let array = value as? [Any] {
                for item in array { try validate(item, depth: depth + 1) }
                return
            }
            if let object = value as? [String: Any] {
                for (key, item) in object {
                    nodes += 1
                    guard nodes <= 4096, key.utf8.count <= 64 * 1024 - stringBytes else { throw AgentPluginWire.invalid }
                    stringBytes += key.utf8.count
                    try validate(item, depth: depth + 1)
                }
                return
            }
            throw AgentPluginWire.invalid
        }
        try validate(value, depth: 0)
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        guard data.count <= 64 * 1024, let text = String(data: data, encoding: .utf8) else { throw AgentPluginWire.invalid }
        _ = try AgentPluginWire.parse(text)
        return text
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) async -> (Any?, String?) {
        await receivePanelMessage(message)
    }

    func receivePanelMessage(_ message: WKScriptMessage) async -> (Any?, String?) {
        guard !retired, message.name == pluginPanelHandlerName, message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol.lowercased() == pluginPanelScheme,
              message.frameInfo.securityOrigin.host.lowercased() == panel.binding.instanceID.uuidString.lowercased(),
              PluginUISlotManager.shared.canInteract,
              PluginUISlotManager.shared.current(panel.binding) != nil,
              let body = message.body as? [String: Any], body.count == 3,
              Set(body.keys) == ["action", "method", "payload"], body["action"] as? String == "invoke",
              let method = body["method"] as? String else {
            return (nil, "面板请求无效、来源不符或实例已过期。")
        }
        guard !panelMessageBusy else { return (nil, "已有面板调用正在处理。") }
        panelMessageBusy = true
        defer { panelMessageBusy = false }
        do {
            let payloadJSON = try boundedPayloadJSON(body["payload"] ?? NSNull())
            let resultJSON = try await PluginSupervisor.shared.invokeUIPanelMessage(panel.binding, method: method, payloadJSON: payloadJSON)
            guard !retired, PluginUISlotManager.shared.canInteract,
                  PluginUISlotManager.shared.current(panel.binding) != nil else {
                return (nil, "面板实例已更换，结果已丢弃。")
            }
            let result = try JSONSerialization.jsonObject(with: Data(resultJSON.utf8), options: [.fragmentsAllowed])
            return (result, nil)
        } catch {
            return (nil, "面板方法未完成；实例可能已撤销，请重新打开面板。")
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard navigationAction.targetFrame != nil,
              let url = navigationAction.request.url,
              url.scheme?.lowercased() == pluginPanelScheme,
              url.host?.lowercased() == panel.binding.instanceID.uuidString.lowercased(),
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        status.isHidden = true
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showStatus("固定面板资源无法读取；不会访问来源目录或自动重启宿主。")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showStatus("固定面板加载失败；请关闭后重新打开。")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        showStatus("面板内容进程已退出；不会自动重启插件宿主。")
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
}
