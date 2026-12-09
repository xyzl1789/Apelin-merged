#!/usr/bin/env python3
"""新旧插件UI并存源码契约；不替代Swift完整编译、WebKit或真机交互验收。"""
import hashlib
import json
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
UI = "Apelin/Interface/Plugins/"
SETTINGS = "Apelin/Interface/Settings/Plugins/"


def read(path):
    return (ROOT / path).read_text(encoding="utf-8")


class PluginUICoexistenceContract(unittest.TestCase):
    def test_pinned_mapping_cannot_overwrite_legacy_ui(self):
        manifest = json.loads(read("Documents/Research/Plugin-Pinned-Source-Map.json"))
        self.assertEqual(manifest["commit"], "93341227eb0d54e5e2cbc53bfe93135f73f8d5f5")
        self.assertEqual(len(manifest["files"]), 20)
        mapping = {entry["source"]: entry for entry in manifest["files"]}
        for name in ("PluginUISlotManager", "PluginGlobalUIEngine", "PluginWebPanelController"):
            entry = mapping["Luros/Interface/Plugins/" + name + ".swift"]
            self.assertEqual(entry["destination"], UI + "Luros" + name + ".swift")
        for entry in manifest["files"]:
            actual = (ROOT / entry["destination"]).read_bytes()
            self.assertEqual(hashlib.sha256(actual).hexdigest(), entry["adaptedSHA256"], entry["destination"])
            self.assertTrue(entry["matchesAdaptedUpstream"])

    def test_conflicting_page_types_have_separate_single_definitions(self):
        files = [path for folder in (ROOT / UI, ROOT / SETTINGS) for path in folder.glob("*.swift")]
        definitions = {}
        for path in files:
            for name in re.findall(r"^(?:(?:private|final)\s+)*class\s+(\w+)", path.read_text(encoding="utf-8"), re.M):
                definitions.setdefault(name, []).append(path.name)
        for name in ("PluginUISlotManager", "PluginGlobalUIEngine", "PluginWebPanelController",
                     "PluginDetailController", "PluginLogsController", "PluginSourcesController", "PluginOverlayHostView"):
            self.assertEqual(len(definitions.get(name, [])), 1, name)
            self.assertEqual(len(definitions.get("Luros" + name, [])), 1, "Luros" + name)

    def test_legacy_manager_keeps_memory_tickets_not_new_disk_authority(self):
        legacy = read(UI + "PluginUISlotManager.swift")
        for token in ("private(set) var instances: [PluginUIInstance]", "current(_ binding: AgentPluginBinding)",
                      "incoming > generation", "PluginSupervisor.shared.htmlPanel(binding)", "current(binding) != nil"):
            self.assertIn(token, legacy)
        for forbidden in ("PluginStore.shared", "LurosPlugin", "ui-slots.json", "PluginHostClient.shared"):
            self.assertNotIn(forbidden, legacy)
        new = read(UI + "LurosPluginUISlotManager.swift")
        self.assertIn("PluginStore.shared.pluginsDirectory", new)
        self.assertIn("PluginHostClient.shared.invokeUISlot", new)
        for forbidden in ("PluginSupervisor", "AgentPluginBinding", "APPluginStore", "authorization.json"):
            self.assertNotIn(forbidden, new)

    def test_chat_forwarding_never_transfers_legacy_authority(self):
        bridge = read(UI + "PluginChatUIForwarding.swift")
        for name in ("snapshot", "applyMenuMutations", "messageSheetActions", "performSlotAction"):
            self.assertIn("LurosPluginUISlotManager.shared." + name, bridge)
        for forbidden in ("AgentPluginBinding", "PluginUIInstance", "APPluginStore", "PluginSupervisor",
                          "authorization.json", "setGranted", "replace(", "current(", "performCommand(", "invokeUI("):
            self.assertNotIn(forbidden, bridge)
        self.assertEqual(bridge.count("LurosPluginUISlotManager.shared."), 4)

    def test_settings_dispatches_to_two_distinct_management_flows(self):
        settings = read("Apelin/Interface/Settings/SettingsViewController.swift")
        for token in ("case .jsPlugins: page = PluginManagerController()", "case .lurosPlugins: page = PluginsController()",
                      'case .jsPlugins: nil', 'case .lurosPlugins: "plugins"', 'content.text = "旧版插件"',
                      "if row == .jsPlugins || row == .lurosPlugins { return true }"):
            self.assertIn(token, settings)
        new_pages = read(SETTINGS + "PluginsController.swift")
        for name in ("PluginDetailController", "PluginLogsController", "PluginSourcesController"):
            self.assertIn("final class Luros" + name, new_pages)
            self.assertNotIn("final class " + name, new_pages)

    def test_panel_sources_and_presenters_are_never_interchangeable(self):
        legacy = read(UI + "PluginWebPanelController.swift")
        new = read(UI + "LurosPluginWebPanelController.swift")
        self.assertIn("init(panel: PluginHTMLPanelSnapshot)", legacy)
        self.assertIn("panel.files[", legacy)
        self.assertNotIn("InstalledPluginRecord", legacy)
        self.assertIn("record: InstalledPluginRecord", new)
        self.assertNotIn("PluginHTMLPanelSnapshot", new)
        for file in (UI + "LurosPluginUISlotManager.swift", SETTINGS + "PluginsController.swift",
                     "Apelin/Interface/Root/SidebarController.swift"):
            self.assertIn("LurosPluginWebPanelController(record: record)", read(file))
            self.assertNotIn("= PluginWebPanelController(record:", read(file))

    def test_canonical_page_api_names_survive_internal_rename(self):
        engine = read(UI + "LurosPluginGlobalUIEngine.swift")
        self.assertIn("return canonicalScreenName(full)", engine)
        self.assertIn("canonicalScreenName(String(full[full.index(after: dot)...]))", engine)
        for name in ("PluginWebPanelController", "PluginDetailController", "PluginLogsController", "PluginSourcesController"):
            self.assertIn('case "Luros' + name + '": return "' + name + '"', engine)

    def test_both_managers_start_without_starting_legacy_plugins(self):
        app = read("Apelin/Application/AppDelegate.swift")
        self.assertIn("        PluginUISlotManager.shared.start()", app)
        self.assertIn("        LurosPluginUISlotManager.shared.start()", app)
        self.assertNotIn("PluginSupervisor.shared.start(", app)
        self.assertIn("ensureHostStarted(forceStart: false)", app)

    def test_legacy_settings_footer_updates_only_its_own_slot(self):
        settings = read("Apelin/Interface/Settings/SettingsViewController.swift")
        self.assertIn("APPluginTableFooter.manage(tableView)", settings)
        self.assertIn("APPluginTableFooter.layout(in: tableView)", settings)
        footer = settings.split("private dynamic func reloadPluginFooter()", 1)[1].split("    /// The channel", 1)[0]
        for marker in ('PluginUISlotManager.shared.items("settings")',
                       "PluginUIControlRow(instance: instance, item: item)",
                       "APPluginTableFooter.setLegacy(nil, in: tableView)",
                       "APPluginTableFooter.setLegacy(footer, in: tableView)",
                       'title.text = "插件自述设置（不替代应用设置）"'):
            self.assertIn(marker, footer)
        for forbidden in ("tableFooterView =", "PluginHostClient", "PluginStore.shared", "setLuros", "clearLuros"):
            self.assertNotIn(forbidden, footer)

    def test_new_footer_restoration_cannot_replace_legacy_slot(self):
        engine = read(UI + "LurosPluginGlobalUIEngine.swift")
        self.assertIn("if !APPluginTableFooter.setLuros(panel, in: tableView)", engine)
        self.assertIn("if APPluginTableFooter.clearLuros(in: table) { continue }", engine)
        for forbidden in ("setLegacy", 'PluginUISlotManager.shared.items("settings")'):
            self.assertNotIn(forbidden, engine)
        production = read(UI + "APPluginTableFooter.m")
        for marker in ("NSThread.isMainThread", "objc_getAssociatedObject", "weak) UITableView *table",
                       "previousFooter != self.container", "height <= 0", "self.layingOut"):
            self.assertIn(marker, production)
        for forbidden in ("UIApplication", "UIWindow", "UserDefaults", "PluginStore", "authorization", "posix_spawn", "performSelector"):
            self.assertNotIn(forbidden, production)
        runner = read("Scripts/test-plugin-table-footer.sh")
        for marker in ("APPluginTableFooter.m", "table_footer.m", "-Wall -Wextra -Werror",
                       "for arch in arm64 arm64e", "ldid -STests/PetHUDLifecycle/Tool.entitlements",
                       "TableFooterBridgeCheck.swift", "run_probe.py"):
            self.assertIn(marker, runner)
        self.assertIn("Scripts/test-plugin-table-footer.sh", read("Scripts/test-chat-transcript.sh"))

    def test_original_native_root_is_the_only_legacy_root_registration(self):
        registrations = []
        pattern = re.compile(r"PluginNativeCoordinator\.shared\.registerRoot\(")
        for path in (ROOT / "Apelin").rglob("*.swift"):
            registrations.extend([path.relative_to(ROOT).as_posix()] * len(pattern.findall(path.read_text(encoding="utf-8"))))
        self.assertEqual(registrations, ["Apelin/Interface/Root/RootInterfaceController.swift"])
        self.assertIn("PluginNativeCoordinator.shared.registerRoot(view)", read(registrations[0]))


if __name__ == "__main__":
    unittest.main()
