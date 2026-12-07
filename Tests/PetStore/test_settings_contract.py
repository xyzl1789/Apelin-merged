#!/usr/bin/env python3
"""只检查桌宠页面与下载的源码边界，不冒充 UIKit 或网络运行测试。"""
from pathlib import Path
import json
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
def read(name):
    return (ROOT / name).read_text()

class PetStoreSettingsContract(unittest.TestCase):
    def test_preview_uses_real_frames_without_launching_or_writing(self):
        text = read('Apelin/Interface/Settings/PetHUDPreviewView.swift')
        for token in ('LPNewPreviewLayer()', 'LPAnimateLayerWithAvatar(', 'UIAccessibility.isReduceMotionEnabled',
                      'sprite.contentsScale', 'sprite.frame =', 'sprite.removeAllAnimations()', 'UIApplication.didEnterBackgroundNotification'):
            self.assertIn(token, text)
        for token in ('LPSave', 'PetHUDSupervisor', 'posix_spawn', 'URLSession', 'ForegroundBackground'):
            self.assertNotIn(token, text)

    def test_sliders_use_existing_ranges_steps_and_commit_selected_mask(self):
        text = read('Apelin/Interface/Settings/PetHUDSettingsController.swift')
        for token in ('lower: size ? 32 : 4', 'upper: size ? 144 : 16', 'step: size ? 2 : 1',
                      'guard !sliderTracking else { return }', 'var updated = LPLoadSettings()',
                      'let mask: LPFieldMask = size ? .size : .rate', 'LPSaveFields(updated, mask)'):
            self.assertIn(token, text)
        slider = read('Apelin/Interface/Settings/PetHUDSliderCell.swift')
        for token in ('slider.isContinuous = true', '.touchUpInside', 'onChange?(slider.value)',
                      'onCommit?(slider.value)', 'slider.accessibilityValue = text', 'if !slider.isTracking'):
            self.assertIn(token, slider)

    def test_reset_is_position_and_edge_only(self):
        text = read('Apelin/Interface/Settings/PetHUDSettingsController.swift')
        reset = text[text.index('case .resetPosition:'):text.index('case .lifecycle, .bubble, .edge:')]
        for token in ('LPDefaultSettings()', 'updated.x = defaults.x', 'updated.y = defaults.y',
                      'updated.edge = defaults.edge', 'LPSaveFields(updated, [.position, .edge])'):
            self.assertIn(token, reset)
        for token in ('updated.size =', 'updated.fps =', 'LPSaveEnabled', 'LPSaveAvatarID', 'LPSaveSettings'):
            self.assertNotIn(token, reset)

    def test_catalog_key_references_are_preserved(self):
        text = read('Apelin/Interface/Settings/PetHUDSettingsController.swift') + read('Apelin/Interface/Settings/SettingsViewController.swift')
        keys = set(re.findall(r'String\(localized: "([^"]+)", table: "PetHUD"\)', text))
        self.assertEqual(keys, set(json.loads(read('Apelin/Resources/PetHUD.xcstrings'))['strings']))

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
