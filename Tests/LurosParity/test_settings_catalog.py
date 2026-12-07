#!/usr/bin/env python3
"""固定原件宠物／插件设置的完整目录条目检查；不代表编译或真机验收。"""
import json
from pathlib import Path
import runpy
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
PIN = "93341227eb0d54e5e2cbc53bfe93135f73f8d5f5"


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
        plugin = runpy.run_path(str(ROOT / "Tests/LurosParity/test_plugin_settings_ui.py"))
        cls.pet_keys = pet["USED_KEYS"]
        cls.plugin_keys = plugin["original_ui_keys"](plugin["original"](
            "Luros/Interface/Settings/Plugins/PluginsController.swift"))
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
        self.assertEqual(len(self.pet_keys), 53)
        self.assert_original_entries(self.pet_keys)

    def test_plugin_all_languages_and_metadata_match_fixed_original(self):
        self.assertEqual(len(self.plugin_keys), 75)
        self.assert_original_entries(self.plugin_keys)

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
