#!/usr/bin/env python3
"""Luros 1.1.2 根页与融合存储的源码回归，不联网、不操作偏好或屏幕。"""
from pathlib import Path
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
PIN = 'e62b0ca0fa0f0218a76eb42eef7b42d19dfba958'
SOURCE = ROOT / 'Apelin/Interface/Settings/PetHUDSettingsController.swift'


def body(text, marker):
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
    rows = body(text, 'func updateRows()')
    return (ordered(rows, 'guard !sliderTracking else { return }', 'let controls =', 'dataSource.update([',
                    '(.control, controls)', '(.behavior, behavior)', '(.appearance, [',
                    '(.installedPets, installed)', '(.remoteCatalog, remote)', '], reconfigure: false)')
            and text.count('dataSource.update([') == 2)


def validated_selection(text):
    select = body(text, 'private func selectAvatar(')
    return (ordered(select, 'guard localCurrent, let record = records.first',
                    'try await PetPackService.validate(record)', 'try Task.checkCancellation()',
                    'self?.saveAvatar(record.identifier)') and select.count('saveAvatar(record.identifier)') == 1)


class UpstreamPetRootUI(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = SOURCE.read_text()
        cls.original = subprocess.check_output(['git', 'show', PIN + ':Luros/Interface/Settings/DesktopPetController.swift'],
                                               cwd=ROOT, text=True)

    def test_five_sections_header_and_direct_entry(self):
        expected = re.findall(r'case (\w+)', body(self.original, 'enum Section:'))
        self.assertEqual(expected, ['control', 'behavior', 'appearance', 'installedPets', 'remoteCatalog'])
        self.assertIn('case ' + ', '.join(expected), body(self.text, 'enum Section:'))
        self.assertTrue(section_contract(self.text))
        load = body(self.text, 'override func viewDidLoad()')
        self.assertTrue(ordered(load, 'height: 124', 'tableView.tableHeaderView = preview',
                                'reloadPreferences()', 'refreshCatalog(silent: true)'))
        selected = body(self.text, 'didSelectRowAt indexPath: IndexPath)')
        self.assertIn('case .installedAvatar(let identifier): selectAvatar(identifier)', selected)
        for token in ('PetPackController', 'pushViewController', 'PetStoreItemController'):
            self.assertNotIn(token, selected)

    def test_status_is_current_and_manual_activation_requires_a_saved_explicit_change(self):
        status = body(self.text, 'private func refreshStatus()')
        self.assertTrue(ordered(status, 'let intent = enabledIntent', 'await PetHUDSupervisor.shared.refresh()',
                                'await PetHUDSupervisor.shared.settingsStatus()', 'enabledIntent == intent',
                                'statusText = status.summary', 'try await ApelinService.app.petHUDStatus()',
                                'enabledIntent == intent', 'previewActive = window.windowReady',
                                'guard !sliderTracking else { return }', 'readPreferences()', 'updateRows()'))
        controls = body(self.text, 'func updateRows()').split('let behavior =', 1)[0]
        self.assertEqual(re.findall(r'Content\(id: \.(\w+)', controls), ['enabled', 'showInApp', 'interaction', 'lifecycle'])
        change = body(self.text, 'func changeEnabled(')
        self.assertTrue(ordered(change, 'enabledIntent += 1', 'let saved = LPSaveEnabled(requested)',
                                'preferencesChanged(resetManualActivation: true)', 'if saved, self?.enabledIntent == intent',
                                'LPLoadEnabled() == requested', 'PetHUDLifecycleMode.manualOnly.rawValue',
                                'await PetHUDSupervisor.shared.setManualActivation(requested)'))
        self.assertEqual(self.text.count('setManualActivation(requested)'), 1)
        for token in ('case .interaction: return LPLoadInteractive() ? 0 : 1', 'case .interaction: return LPSaveInteractive(index == 0)'):
            self.assertIn(token, self.text)

    def test_behavior_and_appearance_keep_reset_separate_from_opacity(self):
        rows = body(self.text, 'func updateRows()')
        behavior = rows.split('let behavior =', 1)[1].split('var installed =', 1)[0]
        appearance = rows.split('(.appearance, [', 1)[1].split('(.installedPets, installed)', 1)[0]
        self.assertEqual(re.findall(r'Content\(id: \.(\w+)', behavior), ['tapAction', 'edgeDocking', 'lockPosition', 'resetPosition'])
        self.assertEqual(re.findall(r'Content\(id: \.(\w+)', appearance), ['bubble', 'size', 'fps', 'idleOpacity'])
        reset = self.text.split('case .resetPosition:', 1)[1].split('case .lifecycle, .bubble:', 1)[0]
        self.assertIn('LPSaveFields(updated, [.position, .edge])', reset)
        for token in ('LPSaveAvatarID', 'LPSaveEnabled', 'updated.size =', 'updated.fps =', 'updated.idleOpacity ='):
            self.assertNotIn(token, reset)

    def test_installed_rows_merge_builtins_overrides_and_external_with_checkmarks(self):
        rows = body(self.text, 'func updateRows()')
        self.assertTrue(ordered(rows, 'PetStoreService.builtinIDs.enumerated().map', 'official.first',
                                'override?.name ?? builtinNames[index]', 'installed += records.map'))
        self.assertEqual(rows.count('selected: avatarID =='), 2)
        cells = body(self.text, 'private func cell(for row:')
        self.assertTrue(ordered(cells, 'UIListContentConfiguration.valueCell()', 'content.text = row.title',
                                'content.secondaryText = row.value', 'cell.isUserInteractionEnabled = row.available',
                                'case .installedAvatar, .remoteAvatar:', 'cell.accessoryType = row.selected ? .checkmark : .none',
                                'row.selected ? [.button, .selected] : .button'))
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

    def test_delete_requires_current_snapshot_and_cannot_full_swipe_or_race_a_download(self):
        self.assertTrue(ordered(self.original, 'guard editingStyle == .delete', 'case let .installedAvatar(id)',
                                'try PetPackStore.shared.removePack(id: id)'))
        swipe = body(self.text, 'trailingSwipeActionsConfigurationForRowAt')
        self.assertTrue(ordered(swipe, 'guard !busy, !loadingLocal, localCurrent', 'case let .installedAvatar(identifier)',
                                '!downloadingIDs.contains(identifier)', 'official.first', 'self?.restoreRecord(record)',
                                'records.first', 'self?.removeRecord(record)'))
        self.assertEqual(swipe.count('style: .destructive, title: String(localized: "Delete")'), 2)
        self.assertIn('configuration.performsFirstActionWithFullSwipe = false', swipe)
        for signature, call in (('private func removeRecord(', 'PetPackService.remove(record)'),
                                ('private func restoreRecord(', 'PetStoreService.restore(record)')):
            operation = body(self.text, signature)
            self.assertTrue(ordered(operation, 'guard !busy, localCurrent', '!downloadingIDs.contains(record.identifier)',
                                    'localCurrent = false', call, 'self?.finishMutation()'))
            self.assertNotIn('LPSaveAvatarID', operation)
            self.assertNotIn('LPSaveEnabled', operation)
        finish = body(self.text, 'private func finishMutation()')
        self.assertTrue(ordered(finish, 'LPClearExternalAvatarCache()', 'LPNotifyPetAppearanceChanged()', 'busy = false', 'appearanceChanged()'))
        self.assertIn('reloadInstalled()', body(self.text, 'func appearanceChanged()'))

    def test_catalog_loading_errors_empty_and_version_labels_are_same_page(self):
        rows = body(self.text, 'func updateRows()')
        self.assertTrue(ordered(rows, 'id: .refreshCatalog', 'loadingCatalog ?', 'catalog.isEmpty && !loadingCatalog',
                                'id: .catalogEmpty', 'remote += catalog.map', 'downloadingIDs.contains(entry.identifier)',
                                'isInstalled && localVersion != entry.version', 'catalogCurrent && localCurrent',
                                'selected: localVersion == entry.version'))
        for token in ('Checking…', 'No Pets Loaded', 'Downloading…', 'Update · v'):
            self.assertIn(token, self.original)
            self.assertIn(token, rows)
        load = body(self.text, 'private func refreshCatalog(')
        self.assertTrue(ordered(load, 'loadingCatalog = true; catalogCurrent = false', 'reloadInstalled()', 'PetStoreService.catalog()',
                                'try Task.checkCancellation()', 'catalog = entries; catalogCurrent = true'))
        failure = load.split('} catch {', 1)[1]
        self.assertIn('silent ? nil : error.localizedDescription', failure)
        self.assertNotIn('catalog = []', failure)
        self.assertNotIn('catalogCurrent = true', failure)

    def test_remote_click_and_latest_version_follow_original_actions_with_frozen_install(self):
        self.assertTrue(ordered(self.original, 'case let .remoteAvatar(id):', 'existing.version == entry.version',
                                'presentUpToDateAlert(for: entry)', 'installRemotePack(entry)'))
        selected = body(self.text, 'didSelectRowAt indexPath: IndexPath)')
        remote = selected.split('case .remoteAvatar(let identifier):', 1)[1].split('case .refreshCatalog:', 1)[0]
        self.assertTrue(ordered(remote, 'catalogCurrent, localCurrent', '!downloadingIDs.contains(identifier)',
                                'catalog.first', 'localVersion == entry.version', 'presentUpToDateAlert(entry)', 'installRemotePet(entry)'))
        alert = body(self.text, 'private func presentUpToDateAlert(')
        self.assertTrue(ordered(alert, 'if avatarID != entry.identifier', 'Use This Pet', 'selectAvatar(entry.identifier)',
                                'Redownload', 'installRemotePet(entry)', 'Cancel'))
        install = body(self.text, 'private func installRemotePet(')
        self.assertTrue(ordered(install, 'catalogCurrent, localCurrent', 'downloadingIDs.insert(entry.identifier)',
                                'updateRows()', 'let prepared = try await PetStoreService.prepare(entry)',
                                'try Task.checkCancellation()', 'try await PetStoreService.install(prepared)',
                                'saveAvatar(entry.identifier)', 'appearanceChanged()'))
        self.assertNotIn('saveAvatar(', install.split('} catch {')[1])
        self.assertNotIn('LPSaveEnabled', remote + install + alert)

    def test_no_extra_menu_background_or_live_activity_path(self):
        for token in ('updateMenu()', 'rightBarButtonItem', 'editPosition(', 'PetPackController(', 'case .manual',
                      'ForegroundBackground', 'BackgroundTask', 'ActivityKit', 'ChatWidget', 'ensureRunningIfEnabled',
                      'posix_spawn', 'URLSession', 'removeItem', 'FileManager'):
            self.assertNotIn(token, self.text)
        self.assertIn('dataSource.footerTitle = { _ in nil }', self.text)

    def test_delayed_download_cannot_replace_latest_choice_or_publish_stale_listing(self):
        install = body(self.text, 'private func installRemotePet(')
        self.assertTrue(ordered(install, '$0.native === entry.native', 'selectionIntent = intent', 'PetStoreService.prepare(entry)',
                                'guard catalogCurrent', '$0.native === entry.native', 'PetStoreService.install(prepared)',
                                'if selectionIntent == intent { saveAvatar(entry.identifier) }'))
        self.assertEqual(body(self.text, 'private func selectAvatar(').count('selectionIntent = UUID()'), 2)
        listing = body(self.text, 'private func reloadInstalled()')
        self.assertTrue(ordered(listing, 'reloadAfterListing = true', 'localCurrent = false', 'reloadAfterListing = false',
                                'try Task.checkCancellation()', 'if reloadAfterListing', 'reloadInstalled()', 'return', 'localCurrent = true'))

    def test_guards_detect_layout_order_reconfigure_and_validate_after_save_regressions(self):
        swapped = self.text.replace('(.control, controls)', '(.temporary, controls)').replace(
            '(.remoteCatalog, remote)', '(.control, controls)').replace('(.temporary, controls)', '(.remoteCatalog, remote)')
        self.assertFalse(section_contract(swapped))
        self.assertFalse(section_contract(self.text.replace('reconfigure: false', 'reconfigure: true')))
        self.assertFalse(section_contract(self.text.replace('guard !sliderTracking else { return }', '')))
        bad_selection = self.text.replace('try await PetPackService.validate(record)', 'self?.saveAvatar(record.identifier)', 1)
        self.assertFalse(validated_selection(bad_selection))


if __name__ == '__main__':
    unittest.main()
