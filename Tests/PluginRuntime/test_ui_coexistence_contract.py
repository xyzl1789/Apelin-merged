#!/usr/bin/env python3
"""新版 JS 插件链路的源码门禁；不替代 Swift 编译或真机验收。"""
import hashlib
import json
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
UI = ROOT / "Apelin/Interface/Plugins"
SETTINGS = ROOT / "Apelin/Interface/Settings/Plugins"


def read(path):
    return (ROOT / path).read_text(encoding="utf-8")


class PluginUIRemovalContract(unittest.TestCase):
    def test_pinned_mapping_targets_only_prefixed_new_ui(self):
        manifest = json.loads(read("Documents/Research/Plugin-Pinned-Source-Map.json"))
        self.assertEqual(manifest["commit"], "93341227eb0d54e5e2cbc53bfe93135f73f8d5f5")
        self.assertEqual(len(manifest["files"]), 20)
        for entry in manifest["files"]:
            actual = (ROOT / entry["destination"]).read_bytes()
            self.assertEqual(hashlib.sha256(actual).hexdigest(), entry["adaptedSHA256"], entry["destination"])
            self.assertTrue(entry["matchesAdaptedUpstream"])
        self.assertTrue((UI / "LurosPluginUISlotManager.swift").exists())
        self.assertTrue((UI / "LurosPluginGlobalUIEngine.swift").exists())
        self.assertTrue((UI / "LurosPluginWebPanelController.swift").exists())

    def test_removed_ui_types_have_no_source_files_or_definitions(self):
        for path in (
            UI / "PluginUISlotManager.swift",
            UI / "PluginGlobalUIEngine.swift",
            UI / "PluginWebPanelController.swift",
            SETTINGS / "PluginDetailController.swift",
            SETTINGS / "PluginLogsController.swift",
            SETTINGS / "PluginSourcesController.swift",
        ):
            self.assertFalse(path.exists(), path.as_posix())
        source = "\n".join(path.read_text(encoding="utf-8") for path in UI.glob("*.swift"))
        source += "\n" + "\n".join(path.read_text(encoding="utf-8") for path in SETTINGS.glob("*.swift"))
        for name in ("PluginUISlotManager", "PluginGlobalUIEngine", "PluginWebPanelController",
                     "PluginDetailController", "PluginLogsController", "PluginSourcesController"):
            self.assertNotIn("class " + name, source)
            self.assertNotIn("final class " + name, source)

    def test_new_manager_uses_host_rpc_and_no_legacy_supervisor(self):
        manager = read("Apelin/Interface/Plugins/LurosPluginUISlotManager.swift")
        app = read("Apelin/Application/AppDelegate.swift")
        self.assertIn("PluginHostClient.shared.invokeUISlot", manager)
        self.assertIn("LurosPluginUISlotManager.shared.start()", app)
        self.assertNotIn("PluginSupervisor", manager + app)
        self.assertNotIn("APPluginRuntime", manager + app)

    def test_new_pages_and_forwarding_use_prefixed_types(self):
        settings = read("Apelin/Interface/Settings/Plugins/PluginsController.swift")
        sidebar = read("Apelin/Interface/Root/SidebarController.swift")
        chat = read("Apelin/Interface/Chats/ChatController.swift")
        for name in ("LurosPluginDetailController", "LurosPluginLogsController", "LurosPluginSourcesController",
                     "LurosPluginWebPanelController"):
            self.assertIn(name, settings + sidebar)
        self.assertIn("LurosPluginUISlotManager.shared", chat)
        for forbidden in ("PluginSupervisor", "APPluginStore", "authorization.json"):
            self.assertNotIn(forbidden, settings + sidebar + chat)

    def test_retired_ui_types_are_not_referenced_by_application(self):
        retired = (
            "PluginUIStripView", "PluginUIControlRow", "PluginUIProgressRing", "PluginUIStyle",
            "PluginUISlotManager", "PluginGlobalUIEngine", "PluginOverlayHostView",
            "PluginOverlayControl", "PluginInjectedBarItem", "PluginNavbarAction",
            "PluginUIInstance", "PluginUIItem", "PluginCommandItem", "PluginHTMLPanelSnapshot",
            "PluginNativePanelController", "PluginWebPanelController", "PluginSupervisor",
            "PluginDetailController", "PluginLogsController", "PluginSourcesController",
            "PluginManagerController", "PluginConfigurationController", "PluginConfigurationEditor",
        )
        pattern = re.compile(r"\b(?:" + "|".join(map(re.escape, retired)) + r")\b")
        for path in sorted((ROOT / "Apelin").rglob("*.swift")):
            with self.subTest(path=path.relative_to(ROOT).as_posix()):
                # 上游页面名字符串须保持兼容；这里只检查源码中的实际类型引用。
                code = re.sub(r'"(?:\\.|[^"\\])*"', '""', path.read_text(encoding="utf-8"))
                code = re.sub(r"//[^\n]*|/\*[\s\S]*?\*/", "", code)
                self.assertIsNone(pattern.search(code), "应用仍引用已删除的旧UI类型")

    def test_sidebar_keeps_new_plugin_actions_without_legacy_strip(self):
        source = read("Apelin/Interface/Root/SidebarController.swift")
        self.assertNotIn("pluginSidebar", source)
        self.assertIn("x.bottom.equalTo(pluginsRow.snp.top).offset(-10)", source)
        menu = source.split("private func openSidebarPlugins()", 1)[1].split("private func refreshProjects()", 1)[0]
        for marker in ("PluginStore.shared.installedPlugins()", "LurosPluginUISlotManager.shared.snapshot.sidebarItems",
                       "LurosPluginWebPanelController.present(record: record, from: self)", "PluginsController()",
                       "LurosPluginUISlotManager.shared.performSlotAction", 'surface: "sidebar"',
                       "pluginID: item.pluginID", "targetID: item.itemID"):
            self.assertIn(marker, menu)

    def test_settings_summary_uses_new_registry_and_refresh_notification(self):
        source = read("Apelin/Interface/Settings/SettingsViewController.swift")
        summary = source.split("private var pluginSummary: String? {", 1)[1].split("\n    }", 1)[0]
        self.assertIn("PluginStore.shared.installedPlugins().filter(\\.enabled).count", summary)
        self.assertIn("enabledCount > 0 ? enabledCount.formatted() : nil", summary)
        self.assertIn("case .lurosPlugins: pluginSummary", source)
        self.assertIn("case .lurosPlugins: page = PluginsController()", source)
        self.assertIn("selector: #selector(updateRows), name: .apelinPluginsDidChange", source)
        for forbidden in ("PluginHostClient", "PluginRuntimeEngine", "PluginSupervisor", "APPluginStore"):
            self.assertNotIn(forbidden, summary)

    def test_regression_entrypoints_only_reference_existing_files(self):
        for script in ("Scripts/test-chat-transcript.sh", "Scripts/test-plugin-table-footer.sh"):
            with self.subTest(script=script):
                for relative in re.findall(
                    r'(?<![A-Za-z0-9_])((?:Tests|Scripts|Apelin|Shared|Widgets|Shares)/[A-Za-z0-9_./+-]+)',
                    read(script),
                ):
                    self.assertTrue((ROOT / relative).exists(), f"{script} 引用了不存在的文件：{relative}")
        for name in ("TableFooterBridgeCheck.swift", "run_probe.py"):
            self.assertIn(name, read("Scripts/test-plugin-table-footer.sh"))
        self.assertIn("APPluginTableFooter.setLuros", read("Tests/PluginRuntime/TableFooterBridgeCheck.swift"))
        checks = read("Makefile").split("\ncheck:\n", 1)[1].split("\nharness:\n", 1)[0]
        self.assertIn("Tests/PluginRuntime/test_ui_coexistence_contract.py", checks)

    def test_table_footer_is_the_only_legacy_named_bridge_retained(self):
        header = read("Apelin/Application/Apelin-Bridging-Header.h")
        self.assertIn("APPluginTableFooter.h", header)
        self.assertNotIn("APPluginHost.h", header)
        self.assertNotIn("APPluginManagement.h", header)
        footer = read("Apelin/Interface/Plugins/APPluginTableFooter.m")
        self.assertNotIn("PluginSupervisor", footer)
        self.assertNotIn("authorization.json", footer)


if __name__ == "__main__":
    unittest.main()
