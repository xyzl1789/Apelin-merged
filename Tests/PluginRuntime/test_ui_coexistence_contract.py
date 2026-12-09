#!/usr/bin/env python3
"""新版 JS 插件链路的源码门禁；不替代 Swift 编译或真机验收。"""
import hashlib
import json
from pathlib import Path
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
