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


class PluginSettingsAvailabilityContract(unittest.TestCase):
    """慢网与失效实例的源码接线检查，不声称执行了 UIKit 或真实网络。"""
    @classmethod
    def setUpClass(cls):
        cls.manager = read("Apelin/Interface/Settings/Plugins/PluginManagerController.swift")
        cls.detail = read("Apelin/Interface/Settings/Plugins/PluginDetailController.swift")
        cls.slots = read("Apelin/Interface/Plugins/PluginUISlotManager.swift")

    def test_store_fetch_does_not_hold_the_local_operation_lock(self):
        local = self.manager.split("func reloadPlugins(", 1)[1].split("private func readHostStatus", 1)[0]
        self.assertIn("reloadCatalog()", local)
        self.assertNotIn("await self?.fetchCatalog()", local)
        catalog = self.manager.split("func reloadCatalog()", 1)[1].split("private func fetchCatalog", 1)[0]
        for token in ("guard !catalogLoading", "catalogOperation = Task", "await self?.fetchCatalog()"):
            self.assertIn(token, catalog)
        for forbidden in ("setBusy(", "operation = Task", "current = false", "statusesCurrent = false"):
            self.assertNotIn(forbidden, catalog)

    def test_store_failure_keeps_local_snapshots_and_switches_independent(self):
        catalog = self.manager.split("private func fetchCatalog", 1)[1].split("private var visibleRecords", 1)[0]
        for forbidden in ("setBusy(", "current = false", "statusesCurrent = false", "records = []"):
            self.assertNotIn(forbidden, catalog)
        self.assertIn("try Task.checkCancellation()", catalog)
        self.assertIn("guard catalogWarnings.isEmpty", catalog)
        master = self.manager.split("private func nativeMasterCell", 1)[1].split("private func installedCell", 1)[0]
        installed = self.manager.split("private func installedCell", 1)[1].split("override func tableView", 1)[0]
        self.assertIn("toggle.isEnabled = !busy", master)
        self.assertIn("toggle.isEnabled = !busy && current && statusesCurrent", installed)
        self.assertNotIn("catalogLoading", master + installed)
        self.assertNotIn("catalogFresh", master + installed)

    def test_independent_catalog_task_is_cancelled_when_page_is_removed(self):
        self.assertIn("catalogOperation?.cancel()", self.manager.split("deinit", 1)[1].split("override func viewDidLoad", 1)[0])
        lifecycle = self.manager.split("override func viewDidDisappear", 1)[1].split("func buildBarMenu", 1)[0]
        self.assertIn("isMovingFromParent", lifecycle)
        self.assertIn("catalogOperation?.cancel()", lifecycle)

    def test_panel_row_is_actionable_without_an_existing_host(self):
        row = self.detail.split("case .htmlPanel: title", 1)[1].split("case .reload:", 1)[0]
        self.assertIn("enabled = current", row)
        self.assertNotIn("instances", row)
        self.assertNotIn("canInteract", row)
        self.assertIn("case .htmlPanel: openPluginPanel()", self.detail)

    def test_panel_click_preserves_authorization_and_confirms_missing_host(self):
        click = self.detail.split("func openPluginPanel()", 1)[1].split("private func confirmUninstall", 1)[0]
        for token in ("prepareReview(.authorize)", "PluginSupervisor.shared.runningInstances()",
                      "$0.binding.pluginID == snapshot.identifier", "$0.binding.version == snapshot.version",
                      "$0.binding.reviewDigest == snapshot.reviewDigest", "confirmStart(openPanelAfterStart: true)",
                      "try await PluginUISlotManager.shared.presentHTMLPanel", "Task.checkCancellation()",
                      "presentNotice(title: \"Plugin Error\""):
            self.assertIn(token, click)
        self.assertNotIn("PluginSupervisor.shared.start(", click)
        self.assertNotIn("try?", click)

    def test_confirmed_start_opens_only_the_same_authenticated_snapshot(self):
        confirm = self.detail.split("func confirmStart(", 1)[1].split("private func startHost", 1)[0]
        self.assertIn("startHost(snapshot, openPanelAfterStart: openPanelAfterStart)", confirm)
        start = self.detail.split("private func startHost", 1)[1].split("private func stopHost", 1)[0]
        self.assertLess(start.index("PluginSupervisor.shared.start(snapshot)"), start.index("if openPanelAfterStart"))
        for token in ("$0.binding.pluginID == snapshot.identifier", "$0.binding.version == snapshot.version",
                      "$0.binding.reviewDigest == snapshot.reviewDigest", "throw PluginUIInstance.invalid",
                      "try await PluginUISlotManager.shared.presentHTMLPanel", "presentNotice(title: \"Plugin Error\""):
            self.assertIn(token, start)

    def test_panel_presentation_rechecks_ticket_and_reports_failure(self):
        presentation = self.slots.split("func presentHTMLPanel(", 1)[1].split("private func showResponse", 1)[0]
        self.assertIn("async throws", presentation)
        self.assertGreaterEqual(presentation.count("current(binding) != nil"), 2)
        self.assertGreaterEqual(presentation.count("throw PluginUIInstance.invalid"), 2)
        for token in ("await PluginSupervisor.shared.htmlPanel(binding)", "Task.checkCancellation()",
                      "safePresenter(candidate)", "PluginWebPanelController(panel: panel)"):
            self.assertIn(token, presentation)
        self.assertNotIn("else { return }", presentation)
        self.assertNotIn(".start(", presentation)
        wrapper = self.slots.split("func openHTMLPanel(", 1)[1].split("func presentHTMLPanel(", 1)[0]
        self.assertIn("try await self.presentHTMLPanel", wrapper)
        self.assertIn("catch", wrapper)
        self.assertIn("error.localizedDescription", wrapper)


class PluginForegroundReconnectContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.engine = read("Apelin/Interface/Plugins/PluginGlobalUIEngine.swift")
        cls.slots = read("Apelin/Interface/Plugins/PluginUISlotManager.swift")
        cls.supervisor = read("Apelin/Service/PluginSupervisor.swift")
        cls.chat = read("Apelin/Interface/Chats/ChatController.swift")

    def test_chat_uses_global_luros_lifecycle_and_refreshes_banners_before_appearance(self):
        # ChatController now uses the pinned global lifecycle hook; explicit
        # legacy attach/overlay ownership was removed from this concurrently
        # edited file and must not be reintroduced as a second UI owner.
        self.assertNotIn("override func viewWillAppear(_ animated: Bool)", self.chat)
        appeared = self.chat.split("override func viewDidAppear(_ animated: Bool)", 1)[1].split("override func viewWillDisappear", 1)[0]
        self.assertIn("refreshPluginBanners()", appeared)
        self.assertNotIn("PluginGlobalUIEngine.shared.attach", appeared)
        view_loaded = self.chat.split("override func viewDidLoad()", 1)[1].split("    private static func latestButtonConfiguration", 1)[0]
        for marker in ("pluginBannerView", ".apelinPluginUISlotsDidChange", "refreshPluginBanners()"):
            self.assertIn(marker, view_loaded)
        global_engine = read("Apelin/Interface/Plugins/LurosPluginGlobalUIEngine.swift")
        for marker in ("installPluginGlobalLifecycleHooks()", "handleViewDidAppear", "applySlots(snapshot, to: controller)"):
            self.assertIn(marker, global_engine)
        self.assertNotIn("PluginUISlotManager.shared.attach", global_engine)

    def test_chat_approval_keeps_composer_owner_without_legacy_overlay_mutation(self):
        show = self.chat.split("private func showApproval", 1)[1].split("    /// A new user message", 1)[0]
        self.assertIn("shownApproval = request", show)
        self.assertIn("composer.showApproval(request)", show)
        self.assertNotIn("PluginUISlotManager.shared.setInteractionBlocked", show)
        self.assertNotIn("layoutPluginOverlays", show)

    def test_resume_refreshes_before_reenabling_plugin_interactions(self):
        resume = self.slots.split("private dynamic func resumeUI()", 1)[1].split("@objc dynamic func setInteractionBlocked", 1)[0]
        self.assertIn("visible = false; changed()", resume)
        self.assertLess(resume.index("await PluginSupervisor.shared.refreshUI()"), resume.index("visible = true; changed()"))
        refresh = self.supervisor.split("func refreshUI() async {", 1)[1].split("    }", 1)[0]
        self.assertLess(refresh.index("await PluginNativeCoordinator.shared.refreshGrants()"), refresh.index("await sweep()"))

    def test_overlay_controls_survive_temporary_suspension_and_rebind_snapshot(self):
        overlay = self.engine.split("final class PluginOverlayHostView", 1)[1].split("private final class PluginOverlayControl", 1)[0]
        self.assertIn("guard PluginUISlotManager.shared.canInteract else { updateVisibility(); return }", overlay)
        self.assertNotIn("childrenByKey.removeAll()", overlay)
        self.assertIn("if existing.item == item", overlay)
        self.assertIn("existing.instance = instance", overlay)
        self.assertIn("centers = centers.filter { keys.contains($0.key) }", overlay)

    def test_navbar_action_cache_tracks_revision_and_busy_state(self):
        apply = self.engine.split("@objc(apelin_applyPluginPage:)", 1)[1].split("    }\n}", 1)[0]
        self.assertIn("PluginNavbarAction(instance: instance, item: item, busy:", apply)
        self.assertIn("injected[0].actions == matching", apply)
        self.assertIn("item.actions = matching", apply)


if __name__ == "__main__":
    unittest.main()
