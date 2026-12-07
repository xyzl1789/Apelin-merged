#!/usr/bin/env python3
"""固定原版四组根页及调用顺序的源码回归，不代表 Swift/UIKit 或网络运行通过。

运行：python3 -I -B Tests/PetStore/test_upstream_root_ui.py
基线：Luros 93341227eb0d54e5e2cbc53bfe93135f73f8d5f5 DesktopPetController.swift。
测试不联网、不启动桌宠、不改变偏好或角色文件。
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / 'Apelin/Interface/Settings/PetHUDSettingsController.swift'


def body(text, marker):
    """提取有界花括号体；这些目标体没有含独立花括号的字符串。"""
    start = text.index('{', text.index(marker))
    depth = 1
    for end in range(start + 1, len(text)):
        depth += (text[end] == '{') - (text[end] == '}')
        if depth == 0:
            return text[start + 1:end]
    raise AssertionError(f'未闭合代码体：{marker}')


def ordered(text, *tokens):
    offset = 0
    for token in tokens:
        found = text.find(token, offset)
        if found < 0:
            return False
        offset = found + len(token)
    return True


def section_contract(text):
    update = body(text, 'func updateRows()')
    return (ordered(update, 'guard !sliderTracking else { return }',
                    'dataSource.update([', '(.control, controls)', '(.appearance, [',
                    '(.installedPets, installed)', '(.remoteCatalog, remote)',
                    '], reconfigure: false)')
            and text.count('dataSource.update([') == 2)  # 根页一次，选项页一次。


def validated_selection(text):
    select = body(text, 'private func selectAvatar(')
    return ordered(select, 'guard localCurrent, let record = records.first',
                   'try await PetPackService.validate(record)',
                   'try Task.checkCancellation()', 'self?.saveAvatar(record.identifier)')


class UpstreamPetRootUI(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = SOURCE.read_text()

    def test_four_sections_and_header_not_two_navigation_placeholders(self):
        self.assertRegex(self.text, r'enum Section: Hashable \{ case control, appearance, installedPets, remoteCatalog \}')
        self.assertTrue(section_contract(self.text))
        load = body(self.text, 'override func viewDidLoad()')
        self.assertTrue(ordered(load, 'height: 124', 'tableView.tableHeaderView = preview', 'reloadPreferences()', 'refreshCatalog()'))
        selected = body(self.text, 'didSelectRowAt indexPath: IndexPath)')
        self.assertIn('case .installedAvatar(let identifier): selectAvatar(identifier)', selected)
        self.assertNotIn('PetPackController', selected)
        self.assertNotIn('pushViewController', selected.split('case .remoteAvatar', 1)[1].split('case .refreshCatalog', 1)[0])
        self.assertNotIn('PetStoreItemController', self.text)

    def test_control_status_is_supervisor_result_and_manual_lifecycle_remains(self):
        status = body(self.text, 'private func refreshStatus()')
        self.assertTrue(ordered(status, 'await PetHUDSupervisor.shared.refresh()',
                                'await PetHUDSupervisor.shared.settingsStatus()',
                                'statusText = status.summary', 'manualActivation = status.manualActivation',
                                'guard !sliderTracking else { return }', 'updateRows()'))
        rows = body(self.text, 'func updateRows()')
        controls = rows[:rows.index('var installed =')]
        self.assertTrue(ordered(controls, 'id: .enabled', 'value: statusText, switchOn: enabled',
                                'id: .interaction', 'id: .lifecycle',
                                'if lifecycle == PetHUDLifecycleMode.manualOnly.rawValue', 'id: .manual'))
        manual = body(self.text, 'func changeManual(')
        self.assertIn('await PetHUDSupervisor.shared.setManualActivation(requested)', manual)
        choices = self.text[self.text.index('private enum PetHUDChoice'):]
        self.assertIn('case .interaction: return LPLoadInteractive() ? 0 : 1', choices)
        self.assertIn('case .interaction: return LPSaveInteractive(index == 0)', choices)

    def test_appearance_contains_only_bubble_size_fps_and_position_reset(self):
        rows = body(self.text, 'func updateRows()')
        appearance = rows.split('(.appearance, [', 1)[1].split('(.installedPets, installed)', 1)[0]
        self.assertEqual(re.findall(r'Content\(id: \.(\w+)', appearance), ['bubble', 'size', 'fps', 'resetPosition'])
        for token in ('lower: size ? 32 : 4', 'upper: size ? 144 : 16', 'step: size ? 2 : 1'):
            self.assertIn(token, self.text)
        reset = self.text.split('case .resetPosition:', 1)[1].split('case .lifecycle, .bubble, .edge:', 1)[0]
        self.assertIn('LPSaveFields(updated, [.position, .edge])', reset)
        for token in ('LPSaveAvatarID', 'LPSaveEnabled', 'updated.size =', 'updated.fps ='):
            self.assertNotIn(token, reset)

    def test_installed_rows_merge_builtins_overrides_and_external_with_checkmarks(self):
        rows = body(self.text, 'func updateRows()')
        self.assertTrue(ordered(rows, 'PetStoreService.builtinIDs.enumerated().map', 'official.first',
                                'override?.name ?? builtinNames[index]', 'installed += records.map'))
        self.assertEqual(rows.count('selected: avatarID =='), 2)
        self.assertIn('case .installedAvatar, .remoteAvatar:', self.text)
        cells = body(self.text, 'private func cell(for row:')
        for token in ('cell.accessoryType = row.selected ? .checkmark : .none',
                      'cell.isAccessibilityElement = true', 'cell.accessibilityValue = row.value',
                      'row.selected ? [.button, .selected] : .button'):
            self.assertIn(token, cells)
        listing = body(self.text, 'private func reloadInstalled()')
        self.assertTrue(ordered(listing, 'localCurrent = false', 'PetPackService.listing()',
                                'PetStoreService.officialListing()', 'try Task.checkCancellation()',
                                'records = listing.records', 'official = overrides.records', 'localCurrent = true'))
        failure = listing.split('} catch {', 1)[1]
        self.assertNotRegex(failure, r'(?:records|official|warnings)\s*=\s*\[\]')
        self.assertNotIn('localCurrent = true', failure)

    def test_external_selection_validates_snapshot_before_saving_without_enabling(self):
        self.assertTrue(validated_selection(self.text))
        select = body(self.text, 'private func selectAvatar(')
        save = body(self.text, 'private func saveAvatar(')
        self.assertTrue(ordered(save, 'let saved = LPSaveAvatarID(identifier)', 'didWrite(saved)', 'LPLoadAvatarID() != identifier'))
        for token in ('LPSaveEnabled', 'LPSaveInteractive', 'LPSaveLifecycle'):
            self.assertNotIn(token, select + save)

    def test_swipes_require_current_snapshots_and_explicit_confirmation(self):
        swipe = body(self.text, 'trailingSwipeActionsConfigurationForRowAt')
        self.assertTrue(ordered(swipe, 'guard !busy, !loadingLocal, localCurrent', 'case let .installedAvatar(identifier)',
                                'official.first', 'self?.confirmRestore(record)', 'records.first', 'self?.confirmRemoval(record)'))
        self.assertIn('configuration.performsFirstActionWithFullSwipe = false', swipe)
        for confirm, execute, signature, call in (
                ('private func confirmRemoval(', 'self?.removeRecord(record)', 'private func removeRecord(', 'PetPackService.remove(record)'),
                ('private func confirmRestore(', 'self?.restoreRecord(record)', 'private func restoreRecord(', 'PetStoreService.restore(record)')):
            with self.subTest(confirm=confirm):
                prompt = body(self.text, confirm)
                self.assertTrue(ordered(prompt, 'UIAlertController(', 'title: "取消"', 'style: .destructive', execute, 'present(alert'))
                operation = body(self.text, signature)
                self.assertTrue(ordered(operation, 'guard !busy, localCurrent', 'localCurrent = false', call, 'self?.finishMutation()'))
                self.assertNotIn('LPSaveAvatarID', prompt + operation)
                self.assertNotIn('LPSaveEnabled', prompt + operation)
        finish = body(self.text, 'private func finishMutation()')
        self.assertTrue(ordered(finish, 'LPClearExternalAvatarCache()', 'LPNotifyPetAppearanceChanged()', 'busy = false', 'appearanceChanged()'))
        self.assertIn('reloadInstalled()', body(self.text, 'func appearanceChanged()'))

    def test_catalog_loading_errors_empty_and_version_labels_are_same_page(self):
        rows = body(self.text, 'func updateRows()')
        self.assertTrue(ordered(rows, 'id: .refreshCatalog', 'loadingCatalog ?', 'catalog.isEmpty && !loadingCatalog',
                                'id: .catalogEmpty', 'remote += catalog.map'))
        for token in ('已安装 ·', '不同版本：', '可安装', 'catalogCurrent && localCurrent', 'downloadingIDs.contains(entry.identifier)'):
            self.assertIn(token, rows)
        load = body(self.text, 'private func refreshCatalog()')
        self.assertTrue(ordered(load, 'loadingCatalog = true; catalogCurrent = false', 'reloadInstalled()', 'PetStoreService.catalog()',
                                'try Task.checkCancellation()', 'catalog = entries; catalogCurrent = true'))
        failure = load.split('} catch {', 1)[1]
        self.assertIn('旧目录仅供查看', failure)
        self.assertNotIn('catalog = []', failure)
        self.assertNotIn('catalogCurrent = true', failure)

    def test_remote_click_enters_single_shared_review_without_install_or_selection(self):
        selected = body(self.text, 'didSelectRowAt indexPath: IndexPath)')
        remote = selected.split('case .remoteAvatar(let identifier):', 1)[1].split('case .refreshCatalog:', 1)[0]
        self.assertTrue(ordered(remote, 'catalogCurrent, localCurrent', '!downloadingIDs.contains(identifier)',
                                'downloadingIDs.insert(identifier)', 'updateRows()',
                                'PetStoreController.presentDownload(entry: entry, from: self)',
                                'self?.downloadingIDs.remove(identifier)', 'self?.appearanceChanged()'))
        for token in ('PetStoreService.prepare(', 'PetStoreService.install(', 'LPSaveAvatarID', 'LPSaveEnabled', 'pushViewController'):
            self.assertNotIn(token, remote)

    def test_extras_are_in_menu_and_no_new_background_or_live_activity_path(self):
        menu = body(self.text, 'private func updateMenu()')
        for token in ('PetPackController', '位置设置', 'self?.openChoice(.edge)', 'self?.editPosition(horizontal: true)',
                      'self?.editPosition(horizontal: false)', 'title: "更多", menu: UIMenu'):
            self.assertIn(token, menu)
        for token in ('ForegroundBackground', 'BackgroundTask', 'ActivityKit', 'ChatWidget', 'ensureRunningIfEnabled',
                      'posix_spawn', 'URLSession', 'removeItem', 'FileManager'):
            self.assertNotIn(token, self.text)

    def test_status_prompt_uses_explicit_string_parts(self):
        # 源级防退化，不冒充Swift类型检查；原多重+表达式曾使CI类型检查超时。
        prompt = body(body(self.text, 'private func updateMenu()'), 'let status = UIAction')
        self.assertTrue(ordered(prompt, 'guard let self else { return }',
                                'let title = String.LocalizationValue(String(localized: "实际运行状态", table: "PetHUD"))',
                                'let parts: [String] = [self.statusText, self.localStatus, self.catalogStatus]',
                                'let message = parts.joined(separator: "\\n")',
                                'self.presentNotice(title: title, message: message)'))
        self.assertNotRegex(prompt, r'\b(?:self\.)?(?:statusText|localStatus|catalogStatus)\s*\+')

    def test_guards_detect_layout_order_reconfigure_and_validate_after_save_regressions(self):
        # 对审查器做负例，防止测试退化为只证明若干 token 恰好存在。
        swapped = self.text.replace('(.control, controls)', '(.temporary, controls)').replace(
            '(.remoteCatalog, remote)', '(.control, controls)').replace('(.temporary, controls)', '(.remoteCatalog, remote)')
        self.assertFalse(section_contract(swapped))
        self.assertFalse(section_contract(self.text.replace('reconfigure: false', 'reconfigure: true')))
        late_guard = self.text.replace('guard !sliderTracking else { return }\n        var controls', 'var controls')
        self.assertFalse(section_contract(late_guard))
        bad_selection = self.text.replace('try await PetPackService.validate(record)', 'self?.saveAvatar(record.identifier)', 1).replace(
            'self?.saveAvatar(record.identifier)\n            } catch', 'try await PetPackService.validate(record)\n            } catch', 1)
        self.assertFalse(validated_selection(bad_selection))


if __name__ == '__main__':
    unittest.main()
