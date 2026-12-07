#!/usr/bin/env python3
"""原生授权共享呈现的生产源码边界回归。

只核对实际 Swift 文件的接口、调用顺序与失败分支；不是 Swift 类型检查、
UIKit 呈现、真实权限写入或 Supervisor 并发验收。事务实现不在 Python 重写。
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
PAGE = ROOT / "Apelin/Interface/Settings/Plugins/PluginNativePermissionController.swift"


def member(source, name):
    start = re.search(r"(?m)^    [^\n]*\bfunc " + re.escape(name) + r"\(", source)
    if not start:
        raise AssertionError(f"生产文件缺少成员：{name}")
    tail = source[start.end():]
    end = re.search(r"(?m)^(?:    (?:@objc|private |override |required |init\(|deinit\b)|\})", tail)
    return source[start.start():start.end() + end.start()] if end else source[start.start():]


def ordered(case, text, *tokens):
    previous = -1
    for token in tokens:
        found = text.find(token, previous + 1)
        case.assertGreater(found, previous, f"缺失或顺序错误：{token}")
        previous = found


class NativePermissionPresentationContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = PAGE.read_text()

    def test_shared_ui_signatures_are_main_actor_and_accept_any_presenter(self):
        self.assertIn("@MainActor\nfinal class PluginNativePermissionController", self.source)
        self.assertIn("static func presentMasterChange(_ enabled: Bool, from presenter: UIViewController, didFinish: @escaping (String) -> Void)", self.source)
        self.assertIn("static func presentGrantChange(_ granted: Bool, record: InstalledPlugin, from presenter: UIViewController, didFinish: @escaping (String) -> Void)", self.source)
        present = member(self.source, "presentChange")
        for forbidden in ("as? PluginNativePermissionController", "as! PluginNativePermissionController", "presenter === self"):
            self.assertNotIn(forbidden, present)

    def test_standalone_page_uses_shared_ui_instead_of_copying_writes(self):
        master = member(self.source, "changeMaster")
        grant = member(self.source, "changeGrant")
        ordered(self, master, "guard !busy", "setBusy(true)", "Self.presentMasterChange(enabled, from: self)", "finishPresentation(message)")
        ordered(self, grant, "guard !busy, current", "setBusy(true)", "Self.presentGrantChange(granted, record: record, from: self)", "finishPresentation(message)")
        for body in (master, grant):
            for forbidden in ("setMasterEnabled", "setGranted", "removeGrant", "revoke(", "revokeAll(", "withStoppedPlugin"):
                self.assertNotIn(forbidden, body)
        finish = member(self.source, "finishPresentation")
        ordered(self, finish, "current = false", "setBusy(false)", "reloadPermissions(result: message)")
        self.assertIn("hint = result ??", member(self.source, "reloadPermissions"))

    def test_ui_entrypoints_only_build_confirmation_and_defer_private_transaction(self):
        for entry, target in (("presentMasterChange", "performMasterChange(enabled)"),
                              ("presentGrantChange", "performGrantChange(granted, record: record)")):
            with self.subTest(entry=entry):
                body = member(self.source, entry)
                ordered(self, body, "presentChange(", "from: presenter, didFinish: didFinish", ") { await " + target + " }")
                for forbidden in ("setMasterEnabled", "setGranted", "removeGrant", "revokeAll", "withStoppedPlugin"):
                    self.assertNotIn(forbidden, body)
        self.assertIn("private static func performMasterChange", self.source)
        self.assertIn("private static func performGrantChange", self.source)
        self.assertEqual(self.source.count("permissions.setMasterEnabled("), 1)
        self.assertEqual(self.source.count("permissions.setGranted("), 1)
        # 一处定义、一处确认后闭包调用，不留独立页可绕确认的旧保存方法。
        self.assertEqual(self.source.count("performMasterChange("), 2)
        self.assertEqual(self.source.count("performGrantChange("), 2)
        self.assertNotIn("func saveMaster", self.source)

    def test_both_grant_and_revocation_show_full_digest_and_revision(self):
        grant = member(self.source, "presentGrantChange")
        for token in ('granted ? "单独授权此摘要？" : "撤销此插件原生授权？"',
                      "record.name", "record.identifier", "record.version", "record.reviewDigest",
                      "record.native.authorizationRevision", "完整审核摘要", "启用修订", "destructive: !granted"):
            self.assertIn(token, grant)
        for forbidden in (".prefix(", ".suffix(", "hashValue"):
            self.assertNotIn(forbidden, grant)
        master = member(self.source, "presentMasterChange")
        self.assertIn('enabled ? "开启原生能力总开关？" : "关闭原生能力总开关？"', master)
        self.assertIn("destructive: !enabled", master)
        self.assertNotIn("if enabled", master)

    def test_entire_permission_page_and_every_shared_alert_are_protected(self):
        load = member(self.source, "viewDidLoad")
        ordered(self, load, "super.viewDidLoad()", "APPluginNativeSetProtectedRoot(view, true)")
        present = member(self.source, "presentChange")
        ordered(self, present, "APPluginNativeSetProtectedRoot(presenter.view, true)", "let alert = UIAlertController(",
                "alert.loadViewIfNeeded()", "APPluginNativeSetProtectedRoot(alert.view, true)", "presenter.present(alert,")
        self.assertEqual(self.source.count("let alert = UIAlertController("), 1)
        self.assertEqual(self.source.count("presenter.present(alert,"), 1)

    def test_present_failure_and_cancel_never_enter_transaction(self):
        present = member(self.source, "presentChange")
        preflight = present[:present.index("let alert = UIAlertController(")]
        for token in ("presenter.isViewLoaded", "presenter.viewIfLoaded?.window != nil",
                      "!presenter.isBeingDismissed", "!presenter.isMovingFromParent", "presenter.presentedViewController == nil"):
            self.assertIn(token, preflight)
        ordered(self, preflight, "guard presenter.isViewLoaded", "pending.cancel(", "return")
        self.assertNotIn("pending.begin", preflight)
        cancel = present[present.index('UIAlertAction(title: "取消"'):present.index("UIAlertAction(title: actionTitle")]
        self.assertIn("pending.cancel(", cancel)
        self.assertNotIn("pending.begin", cancel)
        self.assertEqual(present.count("pending.begin(perform)"), 1)
        ordered(self, present, "UIAlertAction(title: actionTitle", "pending.begin(perform)")
        for forbidden in ("setGranted", "setMasterEnabled", "perform()", "removeGrant"):
            self.assertNotIn(forbidden, present)

    def test_dismissal_monitor_only_cancels_before_confirmation(self):
        present = member(self.source, "presentChange")
        monitor = present[present.index("Task { @MainActor [weak presenter, weak alert]"):]
        ordered(self, monitor, "while pending.awaitingConfirmation", "Task.sleep(", "guard pending.awaitingConfirmation else { return }", "guard let presenter, let alert", "pending.cancel(")
        self.assertIn("presenter.presentedViewController === alert", monitor)
        self.assertIn("alert.presentingViewController != nil", monitor)
        self.assertIn("alert.isBeingPresented", monitor)
        self.assertIn("if pending.awaitingConfirmation { pending.cancel(", monitor)
        for forbidden in ("pending.begin", "perform()", "setGranted", ".cancel()"):
            self.assertNotIn(forbidden, monitor)

    def test_completion_is_consumed_before_reentrant_callback(self):
        gate = self.source[self.source.index("private final class PluginNativePermissionPresentation:"):]
        self.assertIn("@MainActor\nprivate final class PluginNativePermissionPresentation", self.source)
        finish = member(gate, "finish")
        ordered(self, finish, "guard let callback = didFinish else { return }", "didFinish = nil", "phase = .finished", "callback(message)")
        self.assertEqual(self.source.count("callback(message)"), 1)
        self.assertNotIn("didFinish(message)", self.source)
        begin = member(gate, "begin")
        ordered(self, begin, "guard phase == .waiting, didFinish != nil", "phase = .running", "Task { @MainActor", "let message = await perform()", "finish(message)")
        self.assertNotIn("phase = .waiting", begin + finish)
        self.assertNotIn("weak self", begin)
        # 确认后事务被任务保留直到回读，不会因调用页消失丢失完成回调。
        self.assertNotIn("operation =", begin)
        cancel = member(gate, "cancel")
        ordered(self, cancel, "guard phase == .waiting else { return }", "finish(message)")
        self.assertNotIn("perform()", cancel)
        self.assertNotIn("didFinish =", cancel)
        # 已确认的运行期不能被迟到的取消或消失监测抢先报告为“未修改”。
        self.assertNotIn("pending.finish(", member(self.source, "presentChange"))

    def test_master_migrates_existing_revoke_write_and_stop_sequence_once(self):
        body = member(self.source, "performMasterChange")
        ordered(self, body, "PluginNativeCoordinator.shared.revokeAll()", "permissions.setMasterEnabled(enabled)",
                "PluginSupervisor.shared.status()", "PluginManagementService.listing()", '$0.capabilities.contains("native")',
                "for status in statuses where identifiers.contains(status.identifier)", "PluginSupervisor.shared.stop(status.identifier)")
        self.assertIn("failures.append(", body)
        self.assertIn("catch { return", body)
        self.assertIn("旧原生实例不会恢复", body)
        self.assertEqual(self.source.count("PluginNativeCoordinator.shared.revokeAll()"), 1)

    def test_grant_preserves_maintenance_lease_and_both_native_identity_checks(self):
        body = member(self.source, "performGrantChange")
        ordered(self, body, "PluginNativeCoordinator.shared.revoke(identifier: record.identifier)",
                "PluginSupervisor.shared.withStoppedPlugin(record.identifier)",
                "let actual = try await PluginManagementService.snapshot(record.identifier)",
                "actual.enabled, actual.reviewDigest == record.reviewDigest",
                "actual.native.authorizationRevision == record.native.authorizationRevision",
                'actual.capabilities.contains("native")', "Task.checkCancellation()",
                "MainActor.run { try PluginNativeCoordinator.shared.permissions.setGranted(true, for: actual.native) }",
                "let verified = try await PluginManagementService.snapshot(record.identifier)",
                "verified.enabled, verified.reviewDigest == actual.reviewDigest",
                "verified.native.authorizationRevision == actual.native.authorizationRevision")
        self.assertEqual(body.count("PluginManagementService.snapshot(record.identifier)"), 2)
        self.assertEqual(body.count("setGranted(true, for:"), 1)

    def test_failed_second_read_also_revokes_just_written_grant(self):
        body = member(self.source, "performGrantChange")
        postwrite = body[body.index("permissions.setGranted(true, for: actual.native)"):]
        ordered(self, postwrite, "do {", "let verified = try await PluginManagementService.snapshot(record.identifier)",
                "throw PluginManagementDataFailure.missingRecord", "} catch {", "permissions.removeGrant(for: record.identifier)", "throw error")
        self.assertNotIn("setGranted(true", postwrite[postwrite.index("} catch {"):])

    def test_revoke_does_not_depend_on_successful_stop_and_never_restarts(self):
        body = member(self.source, "performGrantChange")
        ordered(self, body, "revoke(identifier: record.identifier)", "if !granted { try PluginNativeCoordinator.shared.permissions.removeGrant(for: record.identifier) }", "withStoppedPlugin(record.identifier)")
        self.assertIn("操作未确认，原实例保持撤销且不会自动恢复", body)
        for forbidden in ("PluginSupervisor.shared.start(", "setGranted(false", "restore()", "revokeAll()", "agentApprove", "URLSession", "Task.detached"):
            self.assertNotIn(forbidden, body)
        self.assertNotIn("PluginSupervisor.shared.start(", self.source)
        self.assertNotIn(".reconfigure", self.source)


if __name__ == "__main__":
    unittest.main()
