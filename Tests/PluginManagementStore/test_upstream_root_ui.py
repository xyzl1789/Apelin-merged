#!/usr/bin/env python3
"""首页源级结构与调用边界回归；不代表 Swift 编译、UIKit 或生产宿主验收。

对齐源为 Luros 93341227eb0d54e5e2cbc53bfe93135f73f8d5f5 的 PluginsController.swift。
测试直接读取生产页面，约束入口、服务调用顺序和失败分支，避免测试副本冒充生产。
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
PAGE = ROOT / "Apelin/Interface/Settings/Plugins/PluginManagerController.swift"


def member(source, name):
    """按 Swift 成员缩进截取；内部闭包不能被误当作下一个类成员。"""
    start = re.search(r"(?m)^    [^\n]*\bfunc " + re.escape(name) + r"\(", source)
    if start is None:
        raise AssertionError(f"生产页面缺少成员：{name}")
    tail = source[start.end():]
    end = re.search(r"(?m)^    (?:@objc|private |override |required |init\(|deinit\b)", tail)
    return source[start.start():start.end() + end.start()] if end else source[start.start():]


def ordered(case, text, *tokens):
    previous = -1
    for token in tokens:
        location = text.find(token, previous + 1)
        case.assertGreater(location, previous, f"缺失或顺序错误：{token}")
        previous = location


class UpstreamPluginRootUI(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = PAGE.read_text()

    def test_three_primary_sections_live_on_root_not_seven_entry_rows(self):
        self.assertIn("case runtime, installed, store, warnings", self.source)
        self.assertIn("[.runtime, .installed, .store]", self.source)
        counts = member(self.source, "tableView")
        self.assertIn("case .runtime: return 3", self.source)
        self.assertIn("case .installed: return max(1, visibleRecords.count)", self.source)
        self.assertIn("case .store: return max(1, visibleItems.count)", self.source)
        self.assertNotIn("case 0: return 8", self.source)
        self.assertNotIn("let titles =", self.source)
        self.assertIn("sections[section]", counts)

    def test_busy_refresh_selector_does_not_collide_with_property_setter(self):
        # busy继续可hook；刷新方法必须另取selector，不能删掉dynamic规避冲突。
        self.assertIn('@objc private dynamic var busy = false', self.source)
        refresh = member(self.source, 'setBusy')
        declaration = refresh.split('{', 1)[0]
        self.assertIn('@objc(apelin_updatePluginManagerBusy:)', declaration)
        self.assertIn('private dynamic func setBusy(_ value: Bool)', declaration)
        self.assertNotIn('@objc(setBusy:)', declaration)
        ordered(self, refresh, 'busy = value',
                'navigationItem.rightBarButtonItem?.isEnabled = !value', 'tableView.reloadData()')

    def test_navigation_menu_retains_all_existing_subpages(self):
        menu = member(self.source, "buildBarMenu")
        for target in ("PluginCreatorController()", "pickDirectory()", "PluginSourcesController()",
                       "PluginLogsController(pluginID: nil)", "reloadPlugins(fetchStore: true)",
                       "prepareReloadRunning()", "PluginNativePermissionController()", "PluginStoreController()"):
            self.assertIn(target, menu)
        load = member(self.source, "viewDidLoad")
        self.assertIn('UIImage(systemName: "ellipsis.circle")', load)
        self.assertIn('accessibilityLabel = "插件操作"', load)

    def test_search_filters_installed_and_store_without_hiding_sections(self):
        self.assertIn("UISearchResultsUpdating", self.source)
        self.assertIn("navigationItem.searchController = search", self.source)
        self.assertIn('query.isEmpty || "\\($0.name) \\($0.identifier) \\($0.summary)".localizedCaseInsensitiveContains(query)', self.source)
        self.assertIn('query.isEmpty || "\\($0.entry.displayName) \\($0.entry.id) \\($0.entry.summary) \\($0.source.name)".localizedCaseInsensitiveContains(query)', self.source)
        self.assertIn("tableView.reloadData()", member(self.source, "updateSearchResults"))

    def test_real_supervisor_state_has_unknown_and_no_instance_branches(self):
        poll = member(self.source, "readHostStatus")
        ordered(self, poll, "await PluginSupervisor.shared.status()", "guard !Task.isCancelled", "statuses = values", "statusesCurrent = true")
        label = member(self.source, "statusText")
        self.assertIn("guard statusesCurrent", label)
        self.assertIn("statuses.first", label)
        self.assertIn("运行状态尚未确认", label)
        self.assertIn("最近监测无运行实例", label)
        self.assertNotIn("record.enabled", label)
        cell = member(self.source, "installedCell")
        self.assertIn('toggle.isOn = statusesCurrent && phase == "运行中"', cell)
        self.assertNotRegex(cell, r"toggle\.isOn\s*=\s*record\.enabled")
        self.assertIn("statusesCurrent && (phase == nil", cell)

    def test_monitor_is_read_only_scoped_to_visible_page(self):
        appear = member(self.source, "viewDidAppear")
        self.assertIn("while !Task.isCancelled", appear)
        self.assertIn("readHostStatus()", appear)
        self.assertNotIn(".start(", appear)
        self.assertNotIn("listing()", appear)
        self.assertIn("observer?.cancel(); observer = nil", member(self.source, "viewDidDisappear"))
        reload = member(self.source, "reloadPlugins")
        ordered(self, reload, "current = false", "statusesCurrent = false", "PluginManagementService.listing()", "current = true")
        self.assertNotIn(".start(", reload)
        self.assertNotIn(".start(", member(self.source, "readHostStatus"))

    def test_switch_is_not_a_persistence_or_approval_bypass(self):
        toggle = member(self.source, "togglePlugin")
        ordered(self, toggle, "guard !busy, current, statusesCurrent", "if !enabled", ".disable", "else if !record.enabled", ".authorize", "confirmExecution([record], reload: false)")
        review = member(self.source, "prepareReview")
        ordered(self, review, "PluginManagementService.review(record, action: action)", "Task.checkCancellation()", "topViewController === self", "PluginReviewController(review: review)")
        for body in (toggle, review):
            self.assertNotIn(".commit(", body)
            self.assertNotIn(".start(", body)
        cell = member(self.source, "installedCell")
        ordered(self, cell, "let requested = toggle.isOn", "toggle.setOn(", "self.togglePlugin(record, enabled: requested)")
        self.assertIn("cell.isAccessibilityElement = false", cell)
        self.assertIn('toggle.accessibilityLabel = "运行 \\(record.name)"', cell)

    def test_store_download_is_frozen_then_reviewed_without_automatic_install(self):
        prepare = member(self.source, "prepareCatalogItem")
        ordered(self, prepare, "guard !busy, catalogFresh", "PluginCatalogService.prepare(item)", "PluginManagementService.reviewImport(prepared)", "Task.checkCancellation()", "topViewController === self", "PluginReviewController(review: review)")
        for forbidden in (".commit(", ".start(", "setEnabled", "installFromCatalog", "URLSession"):
            self.assertNotIn(forbidden, prepare)
        selection = self.source[self.source.index("didSelectRowAt"):self.source.index("private func togglePlugin")]
        ordered(self, selection, "case .store:", "guard catalogFresh", "prepareCatalogItem(visibleItems[indexPath.row])")
        self.assertNotIn("PluginStoreItemController(", selection)

    def test_failed_or_partial_catalog_keeps_previous_items_and_disables_download(self):
        fetch = member(self.source, "fetchCatalog")
        ordered(self, fetch, "catalogFresh = false", "PluginStoreService.sources()", "PluginCatalogService.fetch(sources.sources)", "Task.checkCancellation()", "guard catalogWarnings.isEmpty else", "return", "items = listing.items", "catalogFresh = true")
        catches = fetch[fetch.index("catch is CancellationError"):]
        self.assertNotIn("items =", catches)
        self.assertNotIn("catalogFresh = true", catches)
        self.assertIn("catalogWarnings = sources.warnings + listing.warnings", fetch)
        self.assertIn("enabled: catalogFresh && !busy", self.source)
        self.assertNotIn("items = []", fetch)
        # 不同源同 ID 的身份由服务保留；首页不能按插件 ID 去重。
        self.assertNotIn("seenIDs", fetch)
        self.assertNotIn("Dictionary(uniqueKeysWithValues: listing.items", fetch)

    def test_start_and_batch_reload_remain_explicit_and_running_only(self):
        prepare = member(self.source, "prepareReloadRunning")
        ordered(self, prepare, "PluginSupervisor.shared.status()", "PluginManagementService.listing()", '$0.phase == "运行中"', "$0.enabled && runningIDs.contains($0.identifier)", "confirmExecution(running, reload: true)")
        self.assertNotIn(".start(", prepare)
        confirm = member(self.source, "confirmExecution")
        self.assertIn('UIAlertAction(title: "取消", style: .cancel)', confirm)
        self.assertIn("self?.runConfirmed(snapshots, reload: reload)", confirm)
        run = member(self.source, "runConfirmed")
        ordered(self, run, "guard record.enabled", "PluginSupervisor.shared.status()", "if reload", 'phase == "运行中"', "PluginSupervisor.shared.stop(record.identifier)", "try Task.checkCancellation()", "PluginSupervisor.shared.start(record)")
        self.assertIn("else if latest.contains", run)
        self.assertNotIn("listing()", run)
        self.assertEqual(self.source.count("PluginSupervisor.shared.start("), 1)

    def test_protected_root_confirmation_and_full_reload_are_preserved(self):
        load = member(self.source, "viewDidLoad")
        ordered(self, load, "super.viewDidLoad()", "APPluginNativeSetProtectedRoot(view, true)")
        confirm = member(self.source, "confirmExecution")
        ordered(self, confirm, "alert.loadViewIfNeeded()", "APPluginNativeSetProtectedRoot(alert.view, true)", "present(alert,")
        self.assertEqual(self.source.count("let alert = UIAlertController("), 1)
        self.assertNotIn("reconfigure", self.source)
        for forbidden in ("PluginManagementService.commit(", "APPluginStore(", "agentApprove", "ChatWidgetPublisher", "LPSaveEnabled"):
            self.assertNotIn(forbidden, self.source)

    def test_import_stays_coordinated_and_review_only(self):
        prepare = member(self.source, "prepareDirectory")
        ordered(self, prepare, "SecurityScopedFileReader.coordinateRead(at: url)", "PreparedPluginImport.read(local)", "PluginManagementService.reviewImport(prepared)", "PluginReviewController(review: review)")
        self.assertNotIn(".commit(", prepare)
        self.assertNotIn(".start(", prepare)
        self.assertIn("forOpeningContentTypes: [.folder, .zip], asCopy: false", self.source)
        self.assertIn("urls.count == 1", self.source)


if __name__ == "__main__":
    unittest.main()
