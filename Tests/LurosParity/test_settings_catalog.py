#!/usr/bin/env python3
"""固定原件宠物／插件设置的完整目录条目检查；不代表编译或真机验收。"""
import json
from pathlib import Path
import runpy
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
PIN = "e62b0ca0fa0f0218a76eb42eef7b42d19dfba958"
# 插件设置尚未升级；明确保持既有 1.0.8 原件，不借桌宠升级宣称插件对齐 1.1.2。
PLUGIN_PIN = "93341227eb0d54e5e2cbc53bfe93135f73f8d5f5"
PLUGIN_PAGE = "Luros/Interface/Settings/Plugins/PluginsController.swift"


def plugin_catalog_key(text):
    """只处理本页实际使用的字符串插值；括号必须平衡，包括 localizedName()。"""
    result = []
    index = 0
    while index < len(text):
        if text[index:index + 2] == "\\(":
            index += 2
            depth = 1
            while index < len(text) and depth:
                if text[index] == "(":
                    depth += 1
                elif text[index] == ")":
                    depth -= 1
                index += 1
            if depth:
                raise ValueError(f"插件本地化插值括号不平衡：{text}")
            result.append("%@")
        else:
            result.append(text[index])
            index += 1
    return "".join(result)


def plugin_ui_keys(source):
    # presentNotice／presentConfirmation 的 LocalizationValue 参数也会提取为目录键。
    explicit = re.findall(r'String\(localized: "((?:[^"\\]|\\.)*)"\)', source)
    implicit = re.findall(r'(?:title|message|confirmTitle):\s*"((?:[^"\\]|\\.)*)"', source)
    return {plugin_catalog_key(value) for value in explicit + implicit}


class ObjectPairs(list):
    pass


def read_catalog_pairs(text):
    """保留顶层 strings 重复条目，避免只核对 JSON 最后一项而漏检。"""
    pairs = json.loads(text, object_pairs_hook=ObjectPairs)
    strings = [value for key, value in pairs if key == "strings"]
    if len(strings) != 1:
        raise AssertionError("目录必须只有一个 strings 对象")
    return strings[0]


def object_from_pairs(value):
    if isinstance(value, ObjectPairs):
        return {key: object_from_pairs(item) for key, item in value}
    if isinstance(value, list):
        return [object_from_pairs(item) for item in value]
    return value


class CompleteSettingsCatalogParity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        pet = runpy.run_path(str(ROOT / "Tests/PetHUDLifecycle/test_upstream_settings_ui.py"))
        cls.pet_keys = pet["USED_KEYS"]
        cls.plugin_keys = plugin_ui_keys(subprocess.check_output([
            "git", "show", f"{PLUGIN_PIN}:{PLUGIN_PAGE}",
        ], cwd=ROOT, text=True))
        cls.current_plugin_keys = plugin_ui_keys(
            (ROOT / "Apelin/Interface/Settings/Plugins/PluginsController.swift").read_text())
        status = (ROOT / "Apelin/Service/PetHUDSupervisor.swift").read_text()
        cls.status_keys = set(re.findall(r'String\(localized: "([^"\n]+)"\)', status))
        source = subprocess.check_output(["git", "show", f"{PIN}:Luros/Resources/Localizable.xcstrings"],
                                         cwd=ROOT, text=True)
        cls.original = json.loads(source)["strings"]
        cls.target_pairs = read_catalog_pairs((ROOT / "Apelin/Resources/Localizable.xcstrings").read_text())
        cls.target = {}
        for key, value in cls.target_pairs:
            cls.target.setdefault(key, []).append(object_from_pairs(value))

    def assert_original_entries(self, keys):
        for key in sorted(keys):
            with self.subTest(key=key):
                self.assertIn(key, self.original)
                self.assertTrue(key in self.target, f"缺少原版目录词条：{key}")
                # 每个同名条目都必须一致，不借字典覆盖隐藏重复旧译文。
                for entry in self.target[key]:
                    self.assertEqual(entry, self.original[key])

    def test_pet_all_languages_and_metadata_match_fixed_original(self):
        self.assertEqual(len(self.pet_keys), 65)
        self.assert_original_entries(self.pet_keys)

    def test_plugin_all_languages_and_metadata_match_fixed_original(self):
        self.assertEqual(len(self.plugin_keys), 75)
        self.assertEqual(self.current_plugin_keys, self.plugin_keys)
        self.assert_original_entries(self.plugin_keys)

    def test_plugin_nested_interpolation_and_implicit_alert_keys_are_checked(self):
        self.assertEqual(plugin_catalog_key(r"\(manifest.localizedName()) v\(manifest.version) is ready."),
                         "%@ v%@ is ready.")
        self.assertEqual(plugin_catalog_key(r"Enable \(summary.manifest.localizedName())"), "Enable %@")
        self.assertIn("Plugin Installed", self.plugin_keys)
        self.assertIn("Remove %@ and stop its background services?", self.plugin_keys)
        self.assertNotIn("%@) v%@ is ready.", self.plugin_keys)
        with self.assertRaises(ValueError):
            plugin_catalog_key(r"Enable \(summary.localizedName()")

    def test_status_all_languages_and_metadata_match_fixed_original(self):
        self.assertEqual(len(self.status_keys), 5)
        self.assert_original_entries(self.status_keys)

    def test_entries_keep_every_original_language_and_no_stale_state(self):
        for key in sorted(self.pet_keys | self.plugin_keys | self.status_keys):
            with self.subTest(key=key):
                self.assertTrue(key in self.target, f"缺少原版目录词条：{key}")
                for entry in self.target[key]:
                    self.assertNotEqual(entry.get("extractionState"), "stale")
                    self.assertEqual(set(entry.get("localizations", {})),
                                     set(self.original[key].get("localizations", {})))


if __name__ == "__main__":
    unittest.main(verbosity=2)
