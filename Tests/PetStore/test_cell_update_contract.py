#!/usr/bin/env python3
"""宠物列表的源级回归；不代替 Swift 编译或 UIKit 真机验收。

运行：python3 -I -B Tests/PetStore/test_cell_update_contract.py
这些页面的 provider 会创建新 cell，因此只允许 reloadItems 的更新路径，
不允许要求返回同一 cell 实例的 reconfigureItems 路径。
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
SETTINGS = ROOT / 'Apelin/Interface/Settings/PetHUDSettingsController.swift'
STORE = ROOT / 'Apelin/Interface/Settings/PetStoreController.swift'


def controller_source(path, name):
    text = path.read_text()
    start = text.index(f'final class {name}:')
    following = re.search(r'\n(?:private )?(?:final )?(?:class|enum) ', text[start + 1:])
    return text[start:start + 1 + following.start()] if following else text[start:]


def uses_reload_policy(source):
    # 明确选择重载，避免未来数据源默认值改变时悄悄恢复重配置。
    return (source.count('dataSource.update(') == 1
            and re.findall(r'\breconfigure\s*:\s*(true|false)', source) == ['false'])


class PetCellUpdateContract(unittest.TestCase):
    def test_settings_reloads_cells_created_by_provider(self):
        source = controller_source(SETTINGS, 'PetHUDSettingsController')
        self.assertTrue(uses_reload_policy(source), '宠物设置必须重载变化行')
        self.assertIn('tableView.dequeueReusableCell(withIdentifier: "pet-row")', source)
        self.assertIn('UITableViewCell(style: .value1, reuseIdentifier: "pet-row")', source)
        self.assertIn('cell.accessoryView = nil', source)
        self.assertIn('cell.accessoryType = .none', source)
        self.assertLess(source.index('toggle.removeAction(identifiedBy: actionID'),
                        source.index('toggle.addAction(UIAction(identifier: actionID'))

    def test_choices_reload_cells_when_checkmark_changes(self):
        source = controller_source(SETTINGS, 'PetHUDChoiceController')
        self.assertTrue(uses_reload_policy(source), '选项勾选变化不能重配置新建 cell')
        self.assertIn('tableView.dequeueReusableCell(withIdentifier: "setting-choice")', source)
        self.assertIn('UITableViewCell(style: .default, reuseIdentifier: "setting-choice")', source)
        self.assertIn('cell.accessoryType = row.selected ? .checkmark : .none', source)

    def test_store_reloads_cells_when_status_or_actions_change(self):
        source = controller_source(STORE, 'PetStoreController')
        self.assertTrue(uses_reload_policy(source), '商店状态变化不能重配置新建 cell')
        self.assertIn('UITableViewCell(style: .subtitle, reuseIdentifier: nil)', source)
        self.assertIn('actionable: !busy && !stale', source)

    def test_guard_rejects_reconfigure_regression_in_each_controller(self):
        for path, name in ((SETTINGS, 'PetHUDSettingsController'),
                           (SETTINGS, 'PetHUDChoiceController'),
                           (STORE, 'PetStoreController')):
            with self.subTest(controller=name):
                source = controller_source(path, name)
                regressed = source.replace('reconfigure: false', 'reconfigure: true')
                self.assertFalse(uses_reload_policy(regressed))

    def test_shared_data_source_reloads_only_changed_items(self):
        # 只读共享实现：局部修复不是全表 reloadData，也不改变全局默认行为。
        source = (ROOT / 'Apelin/Interface/Components/Lists/TableDataSource.swift').read_text()
        self.assertRegex(source, r'reconfigure: Bool = false')
        self.assertIn('content.values[id] != values[id] || changedItems.contains(id)', source)
        self.assertIn('guard structureChanged || !changed.isEmpty || !changedSections.isEmpty else', source)
        self.assertRegex(source, r'if reconfigure \{\s*next.reconfigureItems\(changed\)\s*\} else \{\s*next.reloadItems\(changed\)')

    def test_slider_tracking_still_blocks_snapshot_updates(self):
        source = controller_source(SETTINGS, 'PetHUDSettingsController')
        update = source[source.index('func updateRows()'):source.index('private func cell(for row:')]
        self.assertLess(update.index('guard !sliderTracking else { return }'),
                        update.index('dataSource.update('))
        save = source.split('private func saveSlider(', 1)[1].split('private func changeSwitch(', 1)[0]
        self.assertEqual(re.findall(r'case \.(\w+): .*?mask = \.(\w+)', save),
                         [('size', 'size'), ('fps', 'rate'), ('idleOpacity', 'idleOpacity')])
        self.assertIn('LPSaveFields(updated, mask)', save)
        self.assertNotIn('LPSaveSettings(', save)


if __name__ == '__main__':
    unittest.main()
