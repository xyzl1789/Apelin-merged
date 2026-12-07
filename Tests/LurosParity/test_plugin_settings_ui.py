#!/usr/bin/env python3
"""固定 Luros 插件设置呈现契约；仅源级比较，不代表 UIKit 或真机验收。"""
import json
from pathlib import Path
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
PIN = "93341227eb0d54e5e2cbc53bfe93135f73f8d5f5"
UI = ROOT / "Apelin/Interface/Settings/Plugins"


def original(path):
    return subprocess.check_output(["git", "show", f"{PIN}:{path}"], cwd=ROOT, text=True)


def localized_keys(source):
    return re.findall(r'String\(localized: "([^"\n]*)"\)', source)


def catalog_key(text):
    # 平衡括号处理 localizedName() 等嵌套插值，不能用非贪婪表达式截掉右括号。
    result = ""
    index = 0
    while index < len(text):
        if text[index:index + 2] == "\\(":
            depth = 1
            index += 2
            while index < len(text) and depth:
                if text[index] == "(":
                    depth += 1
                elif text[index] == ")":
                    depth -= 1
                index += 1
            result += "%@"
        else:
            result += text[index]
            index += 1
    return result


def original_ui_keys(source):
    raw = localized_keys(source)
    raw += re.findall(r'(?:title|message|confirmTitle):\s*"([^"\n]*)"', source)
    return {catalog_key(key) for key in raw}


class PluginSettingsUIParity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.upstream = original("Luros/Interface/Settings/Plugins/PluginsController.swift")
        cls.manager = (UI / "PluginManagerController.swift").read_text()
        cls.detail = (UI / "PluginDetailController.swift").read_text()
        cls.logs = (UI / "PluginLogsController.swift").read_text()
        cls.sources = (UI / "PluginSourcesController.swift").read_text()
        cls.editor = (UI / "PluginConfigurationEditor.swift").read_text()

    def test_home_menu_has_original_five_actions_in_order(self):
        upstream_menu = self.upstream.split("private func buildBarMenu()", 1)[1].split("@objc private func pullToRefresh", 1)[0]
        actual_menu = self.manager.split("func buildBarMenu()", 1)[1].split("func openPage", 1)[0]
        expected = re.findall(r'title: String\(localized: "([^"]+)"\)', upstream_menu)
        actual = re.findall(r'title: String\(localized: "([^"]+)"\)', actual_menu)
        self.assertEqual(actual, expected)
        self.assertEqual(len(actual), 5)

    def test_no_extra_home_search_or_diagnostic_group(self):
        self.assertNotIn("UISearchController", self.manager)
        self.assertNotIn("case .warnings", self.manager)
        self.assertIn("[.runtime, .installed, .store]", self.manager)

    def test_original_home_headers_and_footers(self):
        for key in ["Plugins", "Plugin Host", "Installed Plugins", "Plugin Store", "Plugins run in an isolated mobile JavaScriptCore host with full tool, hook, UI panel, and desktop pet integration.", "Community plugins are synced from your configured plugin catalog sources."]:
            self.assertIn(f'String(localized: "{key}")', self.upstream)
            self.assertIn(f'String(localized: "{key}")', self.manager)
        self.assertIn("case .installed: return nil", self.manager)

    def test_host_and_master_use_value_cell(self):
        master = self.manager.split("private func nativeMasterCell()", 1)[1].split("private func installedCell", 1)[0]
        self.assertIn("UIListContentConfiguration.valueCell()", master)
        self.assertNotIn("subtitleCell()", master)
        for key in ["Host Status", "Reload All Plugins", "Native Capability", "Allow granted plugins to inspect and modify the interface"]:
            self.assertIn(f'String(localized: "{key}")', self.manager)

    def test_store_badges_are_accessory_views(self):
        store = self.manager.split("let item = items[indexPath.row]", 1)[1].split("private func nativeMasterCell", 1)[0]
        for key in ["Installed", "Update", "Install"]:
            self.assertIn(f'String(localized: "{key}")', store)
        self.assertIn("cell.accessoryView = badge", store)
        self.assertIn("cell.accessoryView = spinner", store)
        self.assertIn("content.secondaryTextProperties.numberOfLines = 2", store)
        self.assertNotIn("来源：", store)

    def test_original_installed_description_spacing(self):
        self.assertIn('"v\\(record.version) · \\(statusText(record)) — \\(record.summary)"', self.manager)
        for key in ["No Plugins Installed", "Install from the Plugin Store below, import a ZIP, or ask the Agent to build one.", "Running", "Disabled", "Error", "Stopped"]:
            self.assertIn(f'String(localized: "{key}")', self.manager)

    def test_detail_has_original_groups_and_actions(self):
        for key in ["Information", "Configuration", "Native Access", "Actions", "Identifier", "Version", "Tools", "Hooks", "Last Error", "Open Plugin Panel", "Hot Reload Plugin", "View Plugin Logs", "Export Plugin ZIP", "Uninstall Plugin"]:
            self.assertIn(f'String(localized: "{key}")', self.detail)
        actions = self.detail.split("private var actions:", 1)[1].split("override func numberOfSections", 1)[0]
        self.assertNotIn("values.append(.panel)", actions)
        self.assertIn('record.native.manifest["ui"]', actions)
        self.assertIn("values += [.reload, .logs, .export, .remove]", actions)
        self.assertIn("navigationItem.rightBarButtonItem = nil", self.detail)
        self.assertIn("titleForFooterInSection _: Int) -> String? { nil }", self.detail)

    def test_native_row_original_text_and_real_approval(self):
        for key in ["Grant Native Access", "Inspect, modify, animate and hook. Revoking restores everything."]:
            self.assertIn(f'String(localized: "{key}")', self.detail)
        self.assertIn("presentGrantChange(granted, record: snapshot", self.detail)
        self.assertIn("presentMasterChange(requested", self.manager)

    def test_config_original_controls_without_diagnostic_placeholder(self):
        self.assertIn("UIListContentConfiguration.cell()", self.editor)
        self.assertIn("UIListContentConfiguration.valueCell()", self.editor)
        self.assertIn("message: nil, preferredStyle: .actionSheet", self.editor)
        self.assertIn(".decimalPad", self.editor)
        for key in ["Cancel", "Save", "On", "Off"]:
            self.assertIn(f'String(localized: "{key}")', self.editor)
        self.assertIn("PluginManagementService.saveConfiguration(snapshot", self.editor)
        self.assertIn("value.isFinite", self.editor)
        self.assertNotIn("max(1, snapshot", self.editor)

    def test_logs_original_text_font_format_and_manual_refresh(self):
        for key in ["All Plugins", "Refresh Logs", "No logs recorded yet."]:
            self.assertIn(f'String(localized: "{key}")', self.logs)
        self.assertIn(".monospacedSystemFont(ofSize: 12, weight: .regular)", self.logs)
        self.assertIn("limit: 200", self.logs)
        self.assertIn('return "[\\(time)] [\\(entry.level.uppercased())] [\\(entry.pluginID)] \\(entry.message)"', self.logs)
        self.assertNotIn("Task.sleep", self.logs)
        self.assertNotIn("不可信纯文本", self.logs)

    def test_sources_original_placeholders_and_direct_swipe(self):
        for key in ["Plugin Sources", "Add Source", "Add Plugin Source", "Enter a plugin catalog index.json URL.", "Source Name", "Cancel", "Add", "Delete"]:
            self.assertIn(f'String(localized: "{key}")', self.sources)
        self.assertIn("https://raw.githubusercontent.com/user/repo/main/index.json", self.sources)
        self.assertNotIn("titleForFooterInSection", self.sources)
        self.assertNotIn("移除此插件源？", self.sources)
        self.assertIn("guard !source.isDefault else { return nil }", self.sources)
        self.assertIn("PluginStoreService.removeSource(source)", self.sources)

    def test_creator_uses_exact_upstream_prompt_in_real_draft_bridge(self):
        expected = next(key for key in localized_keys(self.upstream) if key.startswith("Please help me create a new Luros JS plugin"))
        self.assertIn(f'String(localized: "{expected}")', self.manager)
        self.assertIn("PluginCreatorPresentation.openDraft?(self, prompt)", self.manager)
        self.assertNotIn("PluginCreatorController()", self.manager)

    def test_approvals_and_stale_guards_are_not_removed(self):
        self.assertIn("PluginManagementService.reviewImport(prepared)", self.manager)
        self.assertIn("PluginManagementService.review(record, action: action)", self.manager)
        self.assertIn("guard catalogFresh", self.manager)
        self.assertIn("PluginManagementService.review(snapshot, action: action)", self.detail)
        self.assertIn("APPluginNativeSetProtectedRoot", self.detail)
        self.assertIn("PluginSupervisor.shared.start(snapshot)", self.detail)
        self.assertNotIn("setNativeGranted(", self.detail)

    def test_permission_failures_are_structured_and_confirmation_stays_single_use(self):
        permission = (UI / "PluginNativePermissionController.swift").read_text()
        self.assertIn("async -> (message: String, error: String?)", permission)
        self.assertIn("if let error = result.error { reportError?(error) }", permission)
        self.assertIn("guard phase == .waiting, didFinish != nil else { return }", permission)
        self.assertIn("phase = .running", permission)
        self.assertIn("APPluginNativeSetProtectedRoot(alert.view, true)", permission)
        self.assertIn("actual.reviewDigest == record.reviewDigest", permission)
        self.assertIn("actual.native.authorizationRevision == record.native.authorizationRevision", permission)
        self.assertIn("verified.native.authorizationRevision == actual.native.authorizationRevision", permission)

    def test_used_original_static_keys_have_exact_zh_hans(self):
        source_catalog = json.loads(original("Luros/Resources/Localizable.xcstrings"))["strings"]
        target_catalog = json.loads((ROOT / "Apelin/Resources/Localizable.xcstrings").read_text())["strings"]
        keys = original_ui_keys(self.upstream)
        self.assertEqual(len(keys), 75)
        self.assertFalse(keys - source_catalog.keys())
        failures = []
        for key in sorted(keys):
            expected = source_catalog[key].get("localizations", {}).get("zh-Hans")
            actual = target_catalog.get(key, {}).get("localizations", {}).get("zh-Hans")
            if expected is not None and actual != expected:
                failures.append(key)
        self.assertFalse(failures, "原版中文翻译尚未同步：" + ", ".join(failures))


if __name__ == "__main__":
    unittest.main(verbosity=2)
