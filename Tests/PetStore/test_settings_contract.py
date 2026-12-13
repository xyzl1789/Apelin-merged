#!/usr/bin/env python3
"""只检查桌宠页面与下载的源码边界，不冒充 UIKit 或网络运行测试。"""
from pathlib import Path
import json
import re
import runpy
import unittest

ROOT = Path(__file__).resolve().parents[2]
def read(name):
    return (ROOT / name).read_text()

class PetStoreSettingsContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fixed = runpy.run_path(str(ROOT / 'Tests/PetHUDLifecycle/test_upstream_settings_ui.py'))
        cls.original = cls.fixed['ORIGINAL']
        if cls.fixed['PIN'] != 'e62b0ca0fa0f0218a76eb42eef7b42d19dfba958':
            raise AssertionError('原件基线必须固定为1.1.2的e62b0ca0，不接受分支最新值。')

    def test_preview_uses_real_frames_without_launching_or_writing(self):
        text = read('Apelin/Interface/Settings/PetHUDPreviewView.swift')
        for token in ('LPNewPreviewLayer()', 'LPAnimateLayerWithAvatar(', 'UIAccessibility.isReduceMotionEnabled',
                      'petLayer.contentsScale', 'petLayer.frame =', 'onGeometryChanged?()'):
            self.assertIn(token, self.original)
            self.assertIn(token, text)
        for token in ('petContainer.petLayer.removeAllAnimations()', 'UIApplication.didEnterBackgroundNotification',
                      'UIApplication.willEnterForegroundNotification', 'guard !suspended, let avatarID',
                      'let mood: LPMood = currentActive ? .happy : .idle'):
            self.assertIn(token, text)
        for token in ('LPSave', 'PetHUDSupervisor', 'posix_spawn', 'URLSession', 'ForegroundBackground'):
            self.assertNotIn(token, text)

    def test_sliders_use_existing_ranges_steps_and_commit_selected_mask(self):
        text = read('Apelin/Interface/Settings/PetHUDSettingsController.swift')
        for token in ('sliderMin: 32', 'sliderMax: 144', 'sliderMin: 4', 'sliderMax: 16',
                      'case .idleOpacitySlider: 5', 'case .sizeSlider: 2'):
            self.assertIn(token, self.original)
        for token in ('min: opacity ? 30 : size ? 32 : 4', 'max: opacity ? 100 : size ? 144 : 16',
                      'step: opacity ? 5 : size ? 2 : 1', 'guard !sliderTracking else { return }'):
            self.assertIn(token, text)
        save = text.split('func saveSlider(', 1)[1].split('private func changeSwitch(', 1)[0]
        for token in ('guard value.isFinite else { return }', 'var updated = LPLoadSettings()',
                      'case .size: updated.size = Double(value); mask = .size',
                      'case .fps: updated.fps = Double(value); mask = .rate',
                      'case .idleOpacity: updated.idleOpacity = Double(value) / 100.0; mask = .idleOpacity',
                      'LPSaveFields(updated, mask)', 'readPreferences()', 'didWrite(saved)'):
            self.assertIn(token, save)
        self.assertLess(save.index('LPSaveFields(updated, mask)'), save.index('readPreferences()'))
        self.assertNotIn('LPSaveSettings(', save)
        slider = read('Apelin/Interface/Settings/PetHUDSliderCell.swift')
        # 原件在 valueChanged 连续提交步进值，不等 touchUpInside，也没有第二个 onCommit。
        for token in ('min: Float', 'max: Float', 'let stepped = (rawValue / step).rounded() * step',
                      'onChange?(stepped)'):
            self.assertIn(token, self.original)
        for token in ('min: Float', 'max: Float', 'slider.isContinuous = true', 'for: .valueChanged',
                      'let stepped = (slider.value / step).rounded() * step',
                      'slider.setValue(stepped, animated: false)', 'onChange?(stepped)'):
            self.assertIn(token, slider)
        for token in ('slider.accessibilityValue = text', '!slider.isTracking', 'valueLabel.text = text'):
            self.assertIn(token, slider)
        self.assertNotIn('.touchUpInside', slider)
        self.assertNotIn('onCommit', slider)

    def test_reset_is_position_and_edge_only(self):
        text = read('Apelin/Interface/Settings/PetHUDSettingsController.swift')
        reset = text.split('case .resetPosition:', 1)[1].split('case .lifecycle, .bubble:', 1)[0]
        self.assertIn('PetHUDController.shared.resetPosition()', self.original)
        upstream = self.fixed['upstream']('Luros/PetHUD/PetHUDController.swift')
        original_reset = upstream.split('func resetPosition()', 1)[1].split('func updateSettings(', 1)[0]
        for token in ('next.x = def.x', 'next.y = def.y', 'next.edge = 0',
                      'LPFieldMask.position.rawValue | LPFieldMask.edge.rawValue'):
            self.assertIn(token, original_reset)
        for token in ('LPDefaultSettings()', 'updated.x = defaults.x', 'updated.y = defaults.y',
                      'updated.edge = defaults.edge', 'LPSaveFields(updated, [.position, .edge])'):
            self.assertIn(token, reset)
        defaults = read('Apelin/PetHUD/LPSettings.m').split('LPSettings LPDefaultSettings(void)', 1)[1].split('static double ClampValue', 1)[0]
        self.assertIn('.edge = 0', defaults)
        for token in ('updated.size =', 'updated.fps =', 'LPSaveEnabled', 'LPSaveAvatarID', 'LPSaveSettings'):
            self.assertNotIn(token, reset)

    def test_catalog_key_references_are_preserved(self):
        page = read('Apelin/Interface/Settings/PetHUDSettingsController.swift')
        keys = self.fixed['localized_keys'](page)
        self.assertEqual(keys, self.fixed['EXPECTED_KEYS'])
        self.assertEqual(len(keys), 65)
        self.assertNotIn('table: "PetHUD"', page)
        current = json.loads(read('Apelin/Resources/Localizable.xcstrings'))['strings']
        for key in keys:
            with self.subTest(key=key):
                self.assertEqual(current[key], self.fixed['CATALOG'][key])
        # 总设置入口尚用旧目录；只检查真实引用，不把已移除的自加字段强塞回原版页面。
        entry = read('Apelin/Interface/Settings/SettingsViewController.swift')
        legacy_keys = set(re.findall(r'String\(localized: "([^"]+)", table: "PetHUD"\)', entry))
        legacy = json.loads(read('Apelin/Resources/PetHUD.xcstrings'))['strings']
        self.assertTrue(legacy_keys)
        self.assertLessEqual(legacy_keys, set(legacy))

    def test_failure_notices_exist_in_main_catalog_with_every_language(self):
        source = read('Apelin/Interface/Settings/PetHUDSettingsController.swift')
        catalog = json.loads(read('Apelin/Resources/Localizable.xcstrings'))['strings']
        # 原件用统一错误框和真实 localizedDescription；不能恢复旧版自加诊断文案。
        for token in ('title: String(localized: "Desktop Pet Error")', 'message: error.localizedDescription',
                      'UIAlertAction(title: String(localized: "Close"), style: .default)'):
            self.assertIn(token, self.original)
            self.assertIn(token, source)
        for key in ('Desktop Pet Error', 'Close'):
            with self.subTest(key=key):
                self.assertEqual(catalog[key], self.fixed['CATALOG'][key])
        for first, last, operation in (
            ('private func selectAvatar(', 'private func saveAvatar(', 'PetPackService.validate(record)'),
            ('private func removeRecord(', 'private func restoreRecord(', 'PetPackService.remove(record)'),
            ('private func restoreRecord(', 'private func presentError(', 'PetStoreService.restore(record)'),
        ):
            block = source.split(first, 1)[1].split(last, 1)[0]
            self.assertIn(operation, block)
            self.assertIn('catch { self?.presentError(error) }', block)
        save = source.split('private func saveAvatar(', 1)[1].split('trailingSwipeActionsConfigurationForRowAt', 1)[0]
        self.assertIn('let saved = LPSaveAvatarID(identifier)', save)
        self.assertIn('didWrite(saved)', save)
        self.assertIn('if saved && LPLoadAvatarID() != identifier', save)
        self.assertIn('presentError(CocoaError(.fileWriteUnknown))', save)
        write = source.split('func didWrite(', 1)[1].split('override func tableView(', 1)[0]
        self.assertIn('readPreferences()', write)
        self.assertIn('if !saved { presentError(CocoaError(.fileWriteUnknown)) }', write)
        self.assertNotIn('presentNotice(', source)

    def test_removal_failure_translations_keep_error_argument_and_newline(self):
        key = '%@\n结果须重新读取，不能按旧快照重试。'
        entry = json.loads(read('Apelin/Resources/Localizable.xcstrings'))['strings'][key]
        for language, localization in entry['localizations'].items():
            with self.subTest(language=language):
                value = localization['stringUnit']['value']
                self.assertTrue(value.startswith('%@\n'))
                self.assertEqual(value.count('%@'), 1)
                self.assertEqual(value.count('%'), 1)

    def test_store_requires_download_then_frozen_install_confirmation(self):
        text = read('Apelin/Interface/Settings/PetStoreController.swift')
        self.assertIn('title: "下载并审核角色？"', text)
        self.assertIn('self.download(entry)', text)
        self.assertIn('confirm(review, name: entry.name)', text)
        self.assertIn('review.digest', text)
        self.assertIn('self.install(review)', text)
        self.assertIn('PetStoreDownloadFlow(entry: entry, presenter: presenter, didFinish: didFinish).begin()', text)
        self.assertIn('try await PetStoreService.install(review)', text)
        for token in ('LPSaveEnabled', 'LPSaveAvatarID', 'ForegroundBackground', 'ChatWidget', 'ActivityKit'):
            self.assertNotIn(token, text)

    def test_atomic_storage_routes_remain_separate(self):
        text = read('Apelin/Service/PetStoreService.swift')
        for token in ('case ordinary(LPPetPackStore)', 'case official(LPOfficialPetPackStore)',
                      'review.token.consume()', 'replacing: review.replacing?.native',
                      'record.native.officialOverride', 'try store.remove(record.native)'):
            self.assertIn(token, text)
        for token in ('removeItem', 'LPSave', 'FileManager.default.createDirectory'):
            self.assertNotIn(token, text)

    def test_old_external_management_still_uses_original_review_and_transactions(self):
        text = read('Apelin/Interface/Settings/PetPackController.swift')
        for token in ('SecurityScopedFileReader.coordinateRead', 'PreparedPetPack.read(local)',
                      'PetPackService.prepareImport(prepared)', 'PetPackService.install(pending)',
                      'PetPackService.remove(record)', 'PetPackService.export(record)',
                      'PetBuiltinController(identifier:', 'PetStoreController(didUpdate:'):
            self.assertIn(token, text)

    def test_native_transport_is_fixed_ephemeral_and_bounded(self):
        text = read('Apelin/Service/PetStoreClient.m')
        for token in ('https://raw.githubusercontent.com/1103945342/LurosPets/main/',
                      'ephemeralSessionConfiguration', 'configuration.URLCredentialStorage = nil',
                      'configuration.HTTPCookieStorage = nil', 'data.length > self.maximum - self.buffer.length',
                      'completionHandler(nil)', 'LPPrepareOfficialPetPackZIPData', 'LPPreparePetPackZIPData',
                      'StoreJSON(manifestBytes', '[manifest[@"version"] isEqualToString:entry.version]'):
            self.assertIn(token, text)
        for token in ('writeToFile', 'writeToURL', 'removeItem', 'LPSave', 'Authorization', 'Cookie:'):
            self.assertNotIn(token, text)

if __name__ == '__main__':
    unittest.main()
