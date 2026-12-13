#!/usr/bin/env python3
"""直接对照固定 Luros 原件的宠物设置源码；不是编译或真机验收。

python3 Tests/PetHUDLifecycle/test_upstream_settings_ui.py
加 --translations 输出实际使用的原版 key 和原目录条目，供主集成迁移。
加 --check-catalog 另核对本仓库全部原版译文（目录由主集成负责）。
"""
import json
from pathlib import Path
import re
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
PIN = "e62b0ca0fa0f0218a76eb42eef7b42d19dfba958"


def upstream(path):
    return subprocess.check_output(["git", "show", f"{PIN}:{path}"], cwd=ROOT, text=True)


def read(path):
    return (ROOT / path).read_text()


def compact(text):
    return re.sub(r"\s+", "", text)


def localized_keys(text):
    # 本任务涉及的插值只有版本字符串和宠物数量，不重写其标点与空白。
    values = re.findall(r'String\(localized: "((?:[^"\\]|\\.)*)"\)', text)
    return {re.sub(r'\\\([^)]*\)', lambda m: "%lld" if m.group(0) in (r"\(items.count)", r"\(entries.count)") else "%@", v)
            for v in values}


ORIGINAL = upstream("Luros/Interface/Settings/DesktopPetController.swift")
MODES = upstream("Luros/PetHUD/PetHUDController.swift").split("enum PetHUDState:")[0]
STORE = upstream("Luros/PetHUD/PetPackStore.swift")
BUILTINS = STORE.split("var builtinChoices:")[1].split("func installedExternalChoices")[0]
PAGE = read("Apelin/Interface/Settings/PetHUDSettingsController.swift")
PREVIEW = read("Apelin/Interface/Settings/PetHUDPreviewView.swift")
SLIDER = read("Apelin/Interface/Settings/PetHUDSliderCell.swift")
EXPECTED_KEYS = localized_keys(ORIGINAL + MODES + BUILTINS) | {"Off", "Delete", "Cancel"}
USED_KEYS = localized_keys(PAGE)
CATALOG = json.loads(upstream("Luros/Resources/Localizable.xcstrings"))["strings"]
CHECK_CATALOG = "--check-catalog" in sys.argv


class OriginalPetSettingsUI(unittest.TestCase):
    def test_01_original_english_keys_are_exact(self):
        self.assertEqual(USED_KEYS, EXPECTED_KEYS)
        self.assertNotIn('table: "PetHUD"', PAGE)

    def test_02_all_keys_have_original_simplified_chinese(self):
        for key in USED_KEYS:
            with self.subTest(key=key):
                self.assertIn("zh-Hans", CATALOG[key]["localizations"])

    def test_03_five_sections_and_original_row_order(self):
        self.assertIn("case control, behavior, appearance, installedPets, remoteCatalog", PAGE)
        block = PAGE.split("let controls =")[1].split("let behavior =")[0]
        self.assertEqual(re.findall(r"Content\(id: \.(\w+)", block), ["enabled", "showInApp", "interaction", "lifecycle"])
        block = PAGE.split("let behavior =")[1].split("var installed =")[0]
        self.assertEqual(re.findall(r"Content\(id: \.(\w+)", block), ["tapAction", "edgeDocking", "lockPosition", "resetPosition"])
        block = PAGE.split("dataSource.update([", 1)[1].split("], reconfigure:", 1)[0]
        self.assertEqual(re.findall(r"\(\.(control|behavior|appearance|installedPets|remoteCatalog),", block),
                         ["control", "behavior", "appearance", "installedPets", "remoteCatalog"])
        self.assertEqual(re.findall(r"Content\(id: \.(\w+)", block), ["bubble", "size", "fps", "idleOpacity"])

    def test_04_original_footers_and_no_extra_menus(self):
        self.assertIn("dataSource.footerTitle = { _ in nil }", ORIGINAL)
        self.assertIn("dataSource.footerTitle = { _ in nil }", PAGE)
        for marker in ("rightBarButtonItem", "updateMenu", "editPosition", "PetPackController(",
                       "PetBuiltinController(", "case .manual", "localStatus", "confirmRemoval", "confirmRestore"):
            self.assertNotIn(marker, PAGE)

    def test_05_original_value_cell_and_switch(self):
        self.assertIn("UIListContentConfiguration.valueCell()", ORIGINAL)
        self.assertIn("UIListContentConfiguration.valueCell()", PAGE)
        self.assertNotIn("UIListContentConfiguration.subtitleCell()", PAGE)
        self.assertIn('UITableViewCell(style: .default, reuseIdentifier: "pet-switch")', PAGE)
        self.assertIn("toggle.accessibilityLabel = row.title", PAGE)
        self.assertIn("[.button, .selected]", PAGE)

    def test_06_header_height_is_original(self):
        self.assertIn("width: 320, height: 124", ORIGINAL)
        self.assertIn("width: 320, height: 124", PAGE)
        self.assertIn("width: width, height: 124", PAGE)
        self.assertNotIn("systemLayoutSizeFitting", PAGE)

    def test_07_header_constraints_are_copied_not_approximated(self):
        original = ORIGINAL.split("private final class DesktopPetPreviewHeader:")[1].split("private final class DesktopPetSliderCell:")[0]
        constraints = lambda s: [compact(x) for x in re.findall(r"\w+\.\w+Anchor\.constraint\([^\n]+", s)]
        self.assertEqual(constraints(PREVIEW), constraints(original))
        self.assertIn("let mood: LPMood = currentActive ? .happy : .idle", PREVIEW)
        self.assertIn("accessibilityLabel = avatarName", PREVIEW)
        self.assertIn("accessibilityValue = statusText", PREVIEW)
        self.assertNotIn("numberOfLines = 0", PREVIEW)

    def test_08_slider_layout_is_original(self):
        original = ORIGINAL.split("private final class DesktopPetSliderCell:")[1]
        constraints = lambda s: [compact(x) for x in re.findall(r"stack\.\w+Anchor\.constraint\([^\n]+", s)]
        self.assertEqual(constraints(SLIDER), constraints(original))
        for line in ("topRow.axis = .horizontal", "topRow.spacing = 8", "stack.axis = .vertical",
                     "stack.spacing = 6", "valueLabel.textAlignment = .right"):
            self.assertIn(line, original)
            self.assertIn(line, SLIDER)
        self.assertIn("nativeSlider.isContinuous = true", original)
        self.assertIn("slider.isContinuous = true", SLIDER)
        self.assertNotIn("firstBaseline", SLIDER)
        self.assertNotIn("touchUpInside", SLIDER)
        self.assertIn('"\\(Int(settings.size)) pt"', PAGE)
        self.assertIn('"\\(Int(settings.fps)) fps"', PAGE)
        for marker in ("min: opacity ? 30 : size ? 32 : 4", "max: opacity ? 100 : size ? 144 : 16",
                       "step: opacity ? 5 : size ? 2 : 1", '"\\(idlePercent)%"'):
            self.assertIn(marker, PAGE)
        self.assertIn("onChange?(stepped)", SLIDER)

    def test_09_copies_original_choice_cell_with_safe_reload(self):
        original = upstream("Luros/Interface/Settings/SettingsViewController.swift").split("final class SettingChoiceController:")[1]
        current = PAGE.split("private final class PetHUDChoiceController:")[1]
        marker = "private func cell(in tableView: UITableView, row: Row) -> UITableViewCell {"
        cell = lambda s: compact(s.split(marker)[1].split("override func tableView")[0])
        self.assertEqual(cell(current), cell(original))
        self.assertIn("navigationItem.backButtonDisplayMode = .minimal", current)
        self.assertIn("], reconfigure: false)", current)
        self.assertIn("choose(saved && choice.selected == row.index)", current)
        self.assertIn("PetHUDChoiceController(choice: choice)", PAGE)
        self.assertIn('"\\(pair.0) — \\(pair.1)"', PAGE)
        self.assertIn("titles[selected]", PAGE)

    def test_10_original_catalog_and_error_copy(self):
        for value in ('refreshCatalog(silent: true)', 'catalogStatus = silent ? nil : error.localizedDescription',
                      'String(localized: "\\(entries.count) pets available")',
                      'String(localized: "Desktop Pet Error")', 'String(localized: "Close")',
                      'String(localized: "Update · v\\(entry.version)")', '"v\\(record.version)"',
                      'String(localized: "Already installed at the latest version (v\\(entry.version)).")',
                      'String(localized: "Use This Pet")', 'String(localized: "Redownload")'):
            self.assertIn(value, PAGE)
        self.assertNotIn("entry.author", PAGE)
        self.assertNotIn("旧目录仅供查看", PAGE)
        self.assertIn("else if isInstalled && localVersion != entry.version", PAGE)

    def test_11_supervisor_and_frozen_transactions_are_retained(self):
        for value in ("PetHUDSupervisor.shared.preferencesChanged", "PetHUDSupervisor.shared.setManualActivation(requested)",
                      "self?.enabledIntent == intent", "PetStoreService.prepare(entry)", "PetStoreService.install(prepared)",
                      "PetPackService.validate(record)", "PetPackService.remove(record)", "PetStoreService.restore(record)",
                      "guard !busy, !loadingLocal, localCurrent", "LPSaveFields(updated, mask)"):
            self.assertIn(value, PAGE)
        for value in ("LPSendStop", "posix_spawn", "installOrUpdate", "ownerVerified", "LPSaveEnabled(true)"):
            self.assertNotIn(value, PAGE)
        service = read("Apelin/Service/PetStoreService.swift")
        for value in ("review.token.consume()", "replacing: review.replacing?.native", "try review.store.validate(installed)"):
            self.assertIn(value, service)
        # 原版的新目录入口直接安装；旧独立导入页继续使用既有审核流程，不扩大旧授权。
        flow = read("Apelin/Interface/Settings/PetStoreController.swift")
        for value in ("PetStoreService.prepare(entry)", "confirm(review, name: entry.name)", "review.digest", "PetStoreService.install(review)"):
            self.assertIn(value, flow)

    def test_12_failed_lists_do_not_become_empty(self):
        block = PAGE.split("private func reloadInstalled()")[1].split("private func refreshCatalog")[0]
        failed = block.split("} catch {")[1]
        self.assertNotIn("records = []", failed)
        self.assertNotIn("official = []", failed)
        self.assertIn("localCurrent = false", block)
        self.assertIn("self?.presentError(error)", failed)
        self.assertIn("warnings.joined", block)
        self.assertIn("guard !sliderTracking else { return }", PAGE)

    def test_13_active_preview_uses_authenticated_ready_not_enabled(self):
        self.assertIn("import ApelinProtocol", PAGE)
        self.assertIn("let window = try await ApelinService.app.petHUDStatus()", PAGE)
        self.assertIn("previewActive = window.windowReady", PAGE)
        self.assertIn("active: previewActive)", PAGE)
        self.assertNotIn("active: enabled", PAGE)
        self.assertNotIn("active: false)", PAGE)

    @unittest.skipUnless(CHECK_CATALOG, "翻译目录由主集成迁移，使用 --check-catalog 单独检查")
    def test_14_catalog_matches_original_translations(self):
        current = json.loads(read("Apelin/Resources/Localizable.xcstrings"))["strings"]
        for key in USED_KEYS:
            with self.subTest(key=key):
                self.assertEqual(current[key]["localizations"], CATALOG[key]["localizations"])


if __name__ == "__main__":
    if "--translations" in sys.argv:
        print(json.dumps({"pin": PIN, "source": "Luros/Resources/Localizable.xcstrings",
                          "target": "Apelin/Resources/Localizable.xcstrings",
                          "strings": {key: CATALOG[key] for key in sorted(USED_KEYS)}}, ensure_ascii=False, indent=2))
    else:
        unittest.main(argv=[sys.argv[0]])
