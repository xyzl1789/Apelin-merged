#!/usr/bin/env python3
"""固定 93341227 的详情、配置、日志及源页面源级接线回归。

直接读取生产文件；只验证结构与调用边界，不代替 Swift 类型检查或 UIKit 行为验收。
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
PAGES = ROOT / 'Apelin/Interface/Settings/Plugins'


def read(name):
    return (PAGES / (name + '.swift')).read_text()


def member(source, name):
    match = re.search(r'(?m)^    [^\n]*\bfunc ' + re.escape(name) + r'\(', source)
    if match is None:
        raise AssertionError('缺少生产成员：' + name)
    tail = source[match.end():]
    end = re.search(r'(?m)^    (?:@objc|private |override |required |init\(|deinit\b)', tail)
    return source[match.start():match.end() + end.start()] if end else source[match.start():]


def ordered(case, source, *tokens):
    index = -1
    for token in tokens:
        index = source.find(token, index + 1)
        case.assertGreaterEqual(index, 0, '缺失或顺序错误：' + token)


class UpstreamPluginDetailUI(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.detail = read('PluginDetailController')
        cls.editor = read('PluginConfigurationEditor')
        cls.configuration = read('PluginConfigurationController')
        cls.sources = read('PluginSourcesController')
        cls.logs = read('PluginLogsController')
        cls.manager = read('PluginManagerController')

    def test_dynamic_four_group_order_and_native_condition(self):
        source = self.detail
        self.assertIn('case overview, settings, native, actions', source)
        section = source[source.index('private var sections:'):source.index('private var actions:')]
        ordered(self, section, '[.overview]', 'if editor.hasSettings', 'append(.settings)', 'record.capabilities.contains("native")', 'append(.native)', 'append(.actions)')
        for title in ('信息', '配置', '原生能力', '操作'):
            self.assertIn('return "' + title + '"', source)
        self.assertIn('case .overview: return lastError == nil ? 4 : 5', source)
        self.assertNotIn('default: return 10', source)
        self.assertIn('title = record.name', member(source, 'viewDidLoad'))

    def test_overview_reads_real_instance_with_digest_and_version_binding(self):
        poll = member(self.detail, 'readHostStatus')
        for token in ('PluginSupervisor.shared.status()', 'PluginSupervisor.shared.runningInstances()',
                      '$0.binding.pluginID == record.identifier', '$0.binding.reviewDigest == record.reviewDigest',
                      '$0.binding.version == record.version', 'try instance.tools()', 'instance.hooks', '最近监测无运行实例'):
            self.assertIn(token, poll)
        self.assertNotIn('.start(', poll)
        for title in ('标识符', '版本', '工具', '钩子', '最近错误'):
            self.assertIn('content.text = "' + title + '"', self.detail)
        self.assertIn('UIListContentConfiguration.valueCell()', self.detail)

    def test_complete_audit_not_removed_when_overview_is_compact(self):
        for token in ('record.reviewDigest', 'record.native.authorizationRevision', 'record.capabilities.map',
                      'PluginManagementPresentation.capability', '旧快照仅供查看，不能用作授权', 'hostStatus', 'hint'):
            self.assertIn(token, self.detail)
        menu = member(self.detail, 'updateMenu')
        for token in ('prepareReview(.authorize)', 'confirmStart()', 'stopHost()', 'prepareReview(.disable)',
                      'PluginConfigurationController(record: record)', 'openUpdates()', 'accessibilityLabel'):
            self.assertIn(token, menu)

    def test_configuration_is_inline_and_reuses_one_save_implementation(self):
        for source in (self.detail, self.configuration):
            self.assertIn('PluginConfigurationEditor(record: record)', source)
            self.assertIn('editor.cell(at: indexPath.row', source)
            self.assertIn('editor.select(at: indexPath.row', source)
            self.assertNotIn('PluginManagementService.saveConfiguration(', source)
        self.assertEqual(self.editor.count('PluginManagementService.saveConfiguration('), 1)
        self.assertIn('PluginManagementService.configuration(record)', self.editor)
        self.assertIn('snapshot.record.reviewDigest == record.reviewDigest', self.editor)
        self.assertIn('isEmpty == false', self.editor)
        self.assertIn('editor.reload(value)', member(self.detail, 'reloadRecord'))

    def test_configuration_types_protected_prompts_and_failed_write_invalidate(self):
        for token in ('descriptor.type == .boolean', 'descriptor.type == .select', 'descriptor.type == .number',
                      'Double(text), value.isFinite', 'APPluginNativeSetProtectedRoot(sheet.view, true)',
                      'APPluginNativeSetProtectedRoot(alert.view, true)', 'self?.snapshot = nil', 'toggle.accessibilityLabel'):
            self.assertIn(token, self.editor)
        for forbidden in ('setGranted', 'setMasterEnabled', 'PluginSupervisor.shared.start(', 'URLSession', 'FileManager'):
            self.assertNotIn(forbidden, self.editor)

    def test_inline_native_grant_resets_then_uses_shared_protected_confirmation(self):
        body = member(self.detail, 'nativePermissionCell')
        ordered(self, body, 'let granted = toggle.isOn', 'toggle.setOn(permissions.hasGrant', 'let snapshot = record',
                'setBusy(true)', 'PluginNativePermissionController.presentGrantChange(granted, record: snapshot, from: self)')
        self.assertIn('current && record.enabled && !busy && !editor.busy', body)
        self.assertIn('cell.isAccessibilityElement = false', body)
        self.assertIn('reloadRecord(result: message)', body)
        for forbidden in ('setGranted(', 'removeGrant(', 'setMasterEnabled(', 'PluginSupervisor.shared.start('):
            self.assertNotIn(forbidden, body)

    def test_root_master_switch_reuses_shared_flow_and_preserves_standalone_entry(self):
        body = member(self.manager, 'nativeMasterCell')
        ordered(self, body, 'let requested = toggle.isOn', 'toggle.setOn(permissions.isMasterEnabled',
                'setBusy(true)', 'PluginNativePermissionController.presentMasterChange(requested, from: self)')
        self.assertIn('reloadPlugins(fetchStore: false, result: message)', body)
        self.assertIn('PluginNativePermissionController()', member(self.manager, 'buildBarMenu'))
        for forbidden in ('setGranted(', 'setMasterEnabled(', '.start('):
            self.assertNotIn(forbidden, body)

    def test_actions_order_is_snapshot_stable_not_runtime_dependent(self):
        body = self.detail[self.detail.index('private var actions:'):self.detail.index('override func numberOfSections')]
        ordered(self, body, 'record.capabilities.contains("ui.register")', 'append(.panel)',
                'record.native.manifest["ui"]', 'append(.htmlPanel)', '[.reload, .logs, .export, .remove]')
        self.assertNotIn('instances', body)
        self.assertNotIn('IndexPath(row: 7, section: 4)', self.detail)
        for symbol in ('rectangle.on.rectangle', 'arrow.clockwise', 'doc.text.magnifyingglass', 'square.and.arrow.up', 'trash'):
            self.assertIn('UIImage(systemName: symbol)' if symbol == 'trash' else '"' + symbol + '"', self.detail)

    def test_export_review_reload_keep_real_service_and_stop_before_start(self):
        export = member(self.detail, 'exportPlugin')
        ordered(self, export, 'PluginManagementService.export(snapshot)', 'UIActivityViewController', 'completionWithItemsHandler')
        self.assertIn('artifact.finish()', export)
        review = member(self.detail, 'prepareReview')
        ordered(self, review, 'PluginManagementService.review(snapshot, action: action)', 'Task.checkCancellation()', 'PluginReviewController(review: review)')
        self.assertNotIn('.commit(', review)
        reload = member(self.detail, 'confirmReload')
        ordered(self, reload, 'UIAlertAction(title: "取消"', 'PluginSupervisor.shared.stop(snapshot.identifier)',
                'Task.checkCancellation()', 'PluginSupervisor.shared.start(snapshot)')
        self.assertNotIn('FileManager', export)

    def test_source_list_matches_single_group_name_and_url_plus_button(self):
        source = self.sources
        self.assertIn('numberOfSections(in _: UITableView) -> Int { 1 }', source)
        self.assertIn('return sources.count', source.replace('-> Int { sources.count }', '-> Int { return sources.count }'))
        self.assertIn('UIImage(systemName: "plus")', source)
        self.assertIn('accessibilityLabel = "添加插件源"', source)
        for token in ('UIListContentConfiguration.subtitleCell()', 'content.text = source.name',
                      'content.secondaryText = source.url', 'content.secondaryTextProperties.numberOfLines = 2',
                      'UIRefreshControl()', 'cell.selectionStyle = .none'):
            self.assertIn(token, source)

    def test_source_delete_stays_confirmed_nondefault_snapshot_and_failure_preserving(self):
        swipe = member(self.sources, 'tableView')  # 独立检查下方唯一删除接线。
        body = self.sources[self.sources.index('trailingSwipeActionsConfigurationForRowAt'):]
        ordered(self, body, 'let source = sources[indexPath.row]', 'guard !source.isDefault',
                'UIAlertController(title: "移除此插件源？"', 'UIAlertAction(title: "取消"',
                'UIAlertAction(title: "移除源"', 'PluginStoreService.removeSource(source)')
        self.assertIn('performsFirstActionWithFullSwipe = false', body)
        self.assertIn('APPluginNativeSetProtectedRoot(alert.view, true)', body)
        load = member(self.sources, 'load')
        ordered(self, load, 'current = false', 'try await action()', 'Task.checkCancellation()', 'sources = result.sources')
        self.assertNotIn('sources = []', load)
        self.assertNotIn('try?', load)
        self.assertNotIn('setGranted', self.sources)

    def test_logs_are_plain_text_scoped_and_have_original_metrics(self):
        for token in ('title = pluginTitle', 'ofSize: 12', 'top: 12, left: 12, bottom: 12, right: 12',
                      'textView.isEditable = false', 'textView.dataDetectorTypes = []', 'pluginID: pluginID',
                      'formatter.dateFormat = "HH:mm:ss"', '$0.level.uppercased()', 'polling?.cancel(); polling = nil'):
            self.assertIn(token, self.logs)
        for forbidden in ('WKWebView', 'NSAttributedString', 'openURL', 'shell', '.start('):
            self.assertNotIn(forbidden, self.logs)

    def test_negative_mutation_detects_wrong_section_order_and_native_direct_setter(self):
        correct = self.detail[self.detail.index('private var sections:'):self.detail.index('private var actions:')]
        wrong = correct.replace('append(.settings)', 'append(.native)', 1).replace('append(.native)', 'append(.settings)', 1)
        # 用实际顺序交换负例，不以测试副本模拟生产行为。
        wrong = correct.replace('if editor.hasSettings { values.append(.settings) }', 'if editor.hasSettings { values.append(.native) }')
        with self.assertRaises(AssertionError):
            ordered(self, wrong, 'append(.settings)', 'append(.native)')
        delegated = member(self.detail, 'nativePermissionCell')
        wrong = delegated.replace('PluginNativePermissionController.presentGrantChange', 'permissions.setGranted')
        self.assertNotIn('PluginNativePermissionController.presentGrantChange', wrong)
        self.assertIn('permissions.setGranted', wrong)


if __name__ == '__main__':
    unittest.main()
