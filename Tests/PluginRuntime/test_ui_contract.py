#!/usr/bin/env python3
"""WKWebView 面板的源码安全契约；不替代 WebKit 真机渲染与隔离验收。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text(encoding="utf-8")


class PluginHTMLPanelContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.web = read("Apelin/Interface/Plugins/PluginWebPanelController.swift")
        cls.supervisor = read("Apelin/Service/PluginSupervisor.swift")
        cls.runtime = read("Apelin/Plugins/Runtime/APPluginRuntime.m")
        cls.host_client = read("Apelin/Plugins/Host/APPluginHostClient.m")

    def test_uses_wkwebview_and_nonpersistent_data(self):
        self.assertIn("import WebKit", self.web)
        self.assertIn("WKWebView(frame: .zero, configuration: configuration)", self.web)
        self.assertIn("configuration.websiteDataStore = .nonPersistent()", self.web)
        self.assertIn('status.accessibilityLabel = "插件面板状态"', self.web)
        self.assertIn("status.accessibilityValue = message", self.web)
        self.assertNotIn("UIWebView", self.web)

    def test_webview_is_created_only_after_network_blocker_compiles(self):
        self.assertIn('"^https?://"', self.web)
        self.assertIn('"type":"block"', self.web)
        self.assertIn("guard let self, !retired, let ruleList else", self.web)
        self.assertIn("buildWebView(with: ruleList)", self.web)
        self.assertIn("WKContentRuleList", self.web)

    def test_html_policy_blocks_network_and_active_external_content(self):
        for directive in (
            "default-src 'self'",
            "script-src 'self' 'unsafe-inline'",
            "connect-src 'none'",
            "form-action 'none'",
            "object-src 'none'",
            "frame-src 'self'",
            "base-uri 'none'",
        ):
            self.assertIn(directive, self.web)

    def test_resources_are_frozen_bytes_not_filesystem_paths(self):
        handler = self.web.split("private final class PluginPanelSchemeHandler", 1)[1].split("@MainActor", 1)[0]
        for check in (
            "url.scheme?.lowercased() == pluginPanelScheme",
            "url.host?.lowercased() == host",
            "components.percentEncodedPath.hasPrefix(\"/ui/\")",
            "panel.files[String(components.percentEncodedPath.dropFirst())]",
        ):
            self.assertIn(check, handler)
        for forbidden in ("Data(contentsOf:", "FileManager", "fileURL", "URL(fileURLWithPath:"):
            self.assertNotIn(forbidden, handler)
        self.assertIn("let files: [String: Data]", self.supervisor)
        self.assertIn("PluginHTMLPanelSnapshot(binding: binding, title: panel.title, entry: panel.entry, files: panel.files)", self.supervisor)

    def test_panel_resources_use_the_throwing_nonoptional_swift_import(self):
        panel = self.supervisor.split("if let panelEntry {", 1)[1].split("} else {", 1)[0]
        self.assertIn("let files = try host.store.panelFiles(for: record.native)", panel)
        self.assertIn("guard files[panelEntry] != nil else", panel)
        self.assertIn("throw PluginUIInstance.invalid", panel)
        self.assertNotIn("guard let files", panel)
        self.assertNotIn("try?", panel)

    def test_page_apply_selector_names_its_argument(self):
        engine = read("Apelin/Interface/Plugins/PluginGlobalUIEngine.swift")
        self.assertIn("@objc(apelin_applyPluginPage:) private dynamic func apply(to page: UIViewController)", engine)

    def test_sidebar_height_callback_keeps_explicit_self_capture(self):
        sidebar = read("Apelin/Interface/Root/SidebarController.swift")
        callback = sidebar.split("pluginSidebar.onHeightChanged =", 1)[1].split("tabs.snp.makeConstraints", 1)[0]
        self.assertIn("[weak self]", callback)
        self.assertIn("guard let self else { return }", callback)
        self.assertIn("self.pluginSidebar.snp.updateConstraints", callback)
        self.assertIn("x.height.equalTo(self.pluginSidebar.preferredHeight)", callback)

    def test_navigation_and_windows_cannot_escape_panel_origin(self):
        navigation = self.web.split("func webView(_ webView: WKWebView, decidePolicyFor", 1)[1].split("func webView(_ webView: WKWebView, didFinish", 1)[0]
        for check in (
            "navigationAction.targetFrame != nil",
            "url.scheme?.lowercased() == pluginPanelScheme",
            "url.host?.lowercased() == panel.binding.instanceID.uuidString.lowercased()",
            "decisionHandler(.cancel)",
        ):
            self.assertIn(check, navigation)
        self.assertIn("-> WKWebView? { nil }", self.web)

    def test_message_bridge_is_main_frame_instance_bound_and_bounded(self):
        for check in (
            "contentWorld: .page",
            "forMainFrameOnly: true",
            "message.frameInfo.isMainFrame",
            "message.frameInfo.securityOrigin.protocol.lowercased() == pluginPanelScheme",
            "message.frameInfo.securityOrigin.host.lowercased() == panel.binding.instanceID.uuidString.lowercased()",
            "PluginUISlotManager.shared.canInteract",
            "PluginUISlotManager.shared.current(panel.binding) != nil",
            "depth <= 16",
            "nodes <= 4096",
            "64 * 1024",
            "panelMessageBusy",
        ):
            self.assertIn(check, self.web)

    def test_native_handler_requires_ui_capability_and_returns_bound_result(self):
        method = self.runtime.split("- (NSDictionary *)runUIPanelMessage:", 1)[1].split("- (void)revoke", 1)[0]
        self.assertIn('containsObject:@"ui.register"', method)
        self.assertIn("_uiMessageHandler", method)
        self.assertIn('@"uiMessage" name:method payload:payload', self.host_client)
        self.assertIn('@"pluginID": _prepared.identifier', method)
        self.assertIn('@"reviewDigest": _prepared.reviewDigest', method)
        self.assertIn("encoded.length > APPluginJSONLimit", method)


if __name__ == "__main__":
    unittest.main()
