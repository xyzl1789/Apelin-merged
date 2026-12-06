#!/usr/bin/env python3
"""桌宠角色和生命周期的源码边界检查；不冒充 Swift 模型执行或真机验收。"""
import importlib.util
import json
from pathlib import Path
import plistlib
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text(encoding="utf-8")


class PetBoundary(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.role = read("Shared/Protocol/AppProcessRole.swift")
        cls.lifecycle = read("Shared/Protocol/PetHUDLifecycle.swift")
        cls.tests = read("Tests/PetHUDLifecycle/main.swift")

    def test_only_application_role_can_enter_ui(self):
        self.assertIn("allowsUIApplicationMain: Bool { self == .application }", self.role)
        self.assertIn("values.count == 3", self.role)
        self.assertIn('values[1] == "--pet-instance"', self.role)
        self.assertIn("else { return .invalid }", self.role)
        self.assertNotIn('arguments.contains("--pet-hud")', self.role)
        self.assertNotIn("UIApplicationMain(", self.role)

    def test_identity_includes_start_time_and_valid_role(self):
        for marker in ("startedAtSeconds", "startedAtMicroseconds", "pid > 1", "role != .invalid"):
            self.assertIn(marker, self.role)

    def test_master_switch_precedes_every_lifecycle(self):
        self.assertIn("var enabled = false", self.lifecycle)
        self.assertLess(self.lifecycle.index("guard enabled else { return nil }"), self.lifecycle.index("switch lifecycle"))
        self.assertIn("guard activeWorkCount > 0", self.lifecycle)
        self.assertIn("guard manualActivation", self.lifecycle)
        self.assertIn("mainApp.role == .application", self.lifecycle)

    def test_effects_are_serial_and_do_not_overwrite_new_intent(self):
        self.assertIn("guard pending == nil else { return nil }", self.lifecycle)
        self.assertIn("desired = target", self.lifecycle)
        self.assertIn("process.role == .petHUD(interactive: target.interactive, instance: ticket)", self.lifecycle)
        self.assertIn("held == process, running == process", self.lifecycle)
        self.assertIn("expected == ticket", self.lifecycle)
        self.assertIn("return Completion(accepted: true, next: nextEffect())", self.lifecycle)

    def test_no_background_authorization_or_live_activity_side_effects(self):
        for forbidden in ("BKSProcessAssertion", "PreventSuspend", "ForegroundBackground.",
                          "ChatWidgetPublisher", "ChatWidgetSnapshot", "ownerVerified: true",
                          "kill(", "posix_spawn(", "UserDefaults", "notify_post"):
            self.assertNotIn(forbidden, self.lifecycle + self.role)

    def test_real_model_regressions_are_hooked_into_unified_harness(self):
        harness = read("Scripts/test-chat-transcript.sh")
        for path in ("Shared/Protocol/AppProcessRole.swift", "Shared/Protocol/PetHUDLifecycle.swift", "Tests/PetHUDLifecycle/main.swift"):
            self.assertIn(path, harness)
        for marker in ("checkRoleIsolation()", "checkMasterSwitchAndOwner()", "checkDisableWhileStarting()",
                       "checkWrongIdentityAndRapidSwitches()", "checkFailuresAndCrashBudgetBoundary()"):
            self.assertIn(marker, self.tests)

    def test_background_bridge_and_live_activity_do_not_become_pet_dependencies(self):
        bridge = read("Background/ApelinForeground.m")
        self.assertIn("int actualPID = APFProcessID();", bridge)
        self.assertIn("actualPID > 0 && (uint32_t)(atomic_load(&APFRequest) >> 32) == (uint32_t)actualPID", bridge)
        app = read("Apelin/Application/ForegroundBackground.swift")
        self.assertIn("status >> 32 == UInt64(UInt32(ProcessInfo.processInfo.processIdentifier))", app)
        for path in ("Apelin/Widgets/ChatWidgetPublisher.swift", "Apelin/Widgets/ChatWidgetState.swift",
                     "Widgets/Extension/ChatsActivityWidget.swift", "Widgets/Shared/ChatWidgetSnapshot.swift",
                     "Widgets/Shared/ChatActivityAttributes.swift"):
            with self.subTest(path=path):
                self.assertNotIn("PetHUD", read(path))

    def test_native_reader_uses_kernel_evidence_and_fails_closed(self):
        native = read("Shared/ProcessIdentity/ProcessIdentity.c")
        for marker in ("KERN_PROCARGS2", "ReadBSD(pid, &before)", "ReadBSD(pid, &after)",
                       "SameBSD(&before, &after)", "realpath(path, output)", "executable.st_ino != finalExecutable.st_ino",
                       "argumentZero[0] != '/'", "strcmp(argumentPath, parsed->executable) != 0",
                       "LOCAL_PEERTOKEN", "LOCAL_PEERPID", '"proc_pidpath_audittoken"',
                       "pathForToken(&token, finalPath", "if (!pathForToken) return Reject(ENOTSUP)"):
            self.assertIn(marker, native)
        self.assertNotIn("recv(", native)
        for forbidden in ("kill(", "posix_spawn(", "proc_listpids(", "getpeereid(", "fopen("):
            self.assertNotIn(forbidden, native)
        peer = native[native.index("bool APProcessPeerRead("):]
        self.assertLess(peer.index("LOCAL_PEERTOKEN"), peer.index("APProcessSnapshotRead(pid"))
        self.assertLess(peer.index("pathForToken(&token, path"), peer.index("APProcessSnapshotRead(pid"))
        self.assertIn("static void Wipe(void *bytes, size_t length)", native)
        self.assertIn("Wipe(arguments, AP_PROCESS_ARGUMENT_BYTES)", native)

    def test_swift_binding_requires_exact_roles_trusted_path_and_identity(self):
        kernel = read("Shared/Protocol/AppProcessKernelSnapshot.swift")
        for marker in ("private init?(_ value: Storage)", "String(validatingUTF8:",
                       "AppProcessRole.resolve(arguments: arguments)", "case .petHUD = hud.identity.role",
                       "application.identity.role == .application", "hud.isMobile, application.isMobile",
                       "hud.isTrustedApplicationExecutable(expectedExecutable)",
                       "application.isTrustedApplicationExecutable(expectedExecutable)",
                       "hud.identity.pid != application.identity.pid", "peer.isSameProcess(as: hud)",
                       "peer.isSameProcess(as: application)", "APProcessPeerMatches(socketFD"):
            self.assertIn(marker, kernel)
        for forbidden in ("ownerVerified: true", "agentApprove(", "UIApplicationMain(", "kill(", "UserDefaults"):
            self.assertNotIn(forbidden, kernel)
        self.assertIn('expected.utf8.contains(0)', kernel)
        self.assertIn("realpath(expected, nil)", kernel)

    def test_native_probes_call_production_and_reject_audit_generation_forgery(self):
        probe = read("Tests/PetHUDLifecycle/process_identity.c")
        for marker in ("TestArguments()", "TestSelf(&self, argc, argv)", "TestInvalidPeers()", "APProcessPeerRead(fd, &peer)",
                       "APProcessPeerMatches(fd, &expected)", "token.val[7] ^= 0x40000000u",
                       "pathForToken(&token, path, sizeof(path)) <= 0", "waitpid(child", "PRIVATE_ENV"):
            self.assertIn(marker, probe)
        self.assertNotIn("kill(", probe)
        runner = read("Scripts/test-pet-process-identity.sh")
        self.assertIn("architectures=(arm64 arm64e)", runner)
        self.assertIn("Shared/ProcessIdentity/ProcessIdentity.c", runner)
        self.assertIn("ldid -STests/PetHUDLifecycle/Tool.entitlements", runner)
        self.assertIn('rm -rf -- "${work:?}"', runner)
        harness = read("Scripts/test-chat-transcript.sh")
        for path in ("Scripts/test-pet-process-identity.sh", "Shared/Protocol/AppProcessKernelSnapshot.swift",
                     "Tests/PetHUDLifecycle/KernelSnapshotCheck.swift"):
            self.assertIn(path, harness)

    def test_identity_snapshot_storage_does_not_expand_worker_stack(self):
        native = read("Shared/ProcessIdentity/ProcessIdentity.c")
        self.assertNotRegex(native, r"\bAPProcess(?:Snapshot|Arguments)\s+\w+\s*(?:=|;)")
        kernel = read("Shared/Protocol/AppProcessKernelSnapshot.swift")
        for marker in ("private final class Storage: @unchecked Sendable", "private let native: Storage",
                       "calloc(", "deinit", "free(pointer)", "withExtendedLifetime(native)"):
            self.assertIn(marker, kernel)
        for forbidden in ("APProcessSnapshot()", ".pointee", "withUnsafePointer(to: native", "var value = value"):
            self.assertNotIn(forbidden, kernel)
        self.assertIn("Wipe(parsed, sizeof(*parsed))", native)
        self.assertIn("Wipe(peer, sizeof(*peer))", native)
        self.assertIn("Wipe(arguments, AP_PROCESS_ARGUMENT_BYTES)", native)
        self.assertNotIn("APProcessSnapshot peer =", native)

    def test_identity_regressions_cover_small_stacks_and_real_peers(self):
        probe = read("Tests/PetHUDLifecycle/process_identity.c")
        for marker in ("pthread_attr_setstacksize", "64 * 1024", "TestSmallStack(&expected, fd)",
                       "APProcessSnapshotReadForAuditToken(&token", "pthread_join"):
            self.assertIn(marker, probe)
        swift = read("Tests/PetHUDLifecycle/KernelSnapshotCheck.swift")
        for marker in ("MemoryLayout<AppProcessKernelSnapshot>.size", "pthread_attr_setstacksize",
                       "checkSmallStack(own)", "withNativeSnapshot", "stillOwnsPeer"):
            self.assertIn(marker, swift)
        self.assertIn("-Wframe-larger-than=16384", read("Scripts/test-pet-process-identity.sh"))

    def test_module_is_shared_without_packaging_headers_as_resources(self):
        project = read("Apelin.xcodeproj/project.pbxproj")
        self.assertEqual(project.count("ProcessIdentity/module.modulemap,"), 2)
        self.assertEqual(project.count("ProcessIdentity/ProcessIdentity.h,"), 2)
        self.assertIn("$(SRCROOT)/Shared/ProcessIdentity", read("Configuration/Base.xcconfig"))
        self.assertIn('header "ProcessIdentity.h"', read("Shared/ProcessIdentity/module.modulemap"))


    def test_cold_entry_routes_before_app_initialization(self):
        main = read("Apelin/main.swift")
        self.assertIn("switch AppProcessRole.resolve(arguments: CommandLine.arguments)", main)
        self.assertLess(main.index("case .application:"), main.index("SceneRestorationReset.removeSavedState"))
        self.assertLess(main.index("SceneRestorationReset.removeSavedState"), main.index("UIApplicationMain("))
        self.assertEqual(main.count("UIApplicationMain("), 1)
        self.assertIn("exit(PetHUDHost.run(interactive: interactive, instance: instance))", main)
        self.assertIn("case .pluginHost:", main)
        self.assertIn("exit(APPluginHostMain())", main)
        plugin = main[main.index("case .pluginHost:"):main.index("case .invalid:")]
        self.assertNotIn("UIApplicationMain", plugin)
        self.assertIn("APPluginApplyIsolation(&own)", read("Apelin/Plugins/Host/APPluginHostMain.m"))
        self.assertNotIn('arguments.contains("--pet-', main)

    def test_hud_cold_entry_enters_main_actor_synchronously(self):
        main = read("Apelin/main.swift")
        hud = main.split("case let .petHUD(interactive, instance):", 1)[1].split("case .pluginHost:", 1)[0]
        self.assertRegex(hud, r"MainActor\.assumeIsolated\s*\{\s*exit\(PetHUDHost\.run\(interactive: interactive, instance: instance\)\)\s*\}")
        for forbidden in ("Task {", "DispatchQueue.main.async", "UIApplicationMain("):
            self.assertNotIn(forbidden, hud)
        self.assertIn("@MainActor\nenum PetHUDHost", read("Apelin/PetHUD/PetHUDHost.swift"))

    def test_subroles_cannot_inherit_full_app_xpc_permissions(self):
        auth = read("Apelind/PeerAuthenticator.swift")
        self.assertIn("AppProcessKernelSnapshot.read(auditToken: token)", auth)
        self.assertIn("process.identity.role == .application", auth)
        self.assertIn("process.isTrustedApplicationExecutable(path)", auth)
        native = read("Shared/ProcessIdentity/ProcessIdentity.c")
        self.assertIn("return APProcessSnapshotReadForAuditToken(&token, sizeof(token), output)", native)
        self.assertIn("length != sizeof(audit_token_t)", native)
        self.assertIn("memcpy(&token, tokenBytes, sizeof(token))", native)
        self.assertIn("APProcessSnapshotReadForAuditToken(unaligned + 1", read("Tests/PetHUDLifecycle/process_identity.c"))

    def test_hud_default_off_and_no_old_same_user_control_or_spawn(self):
        host = read("Apelin/PetHUD/PetHUDHost.swift")
        overlay = read("Apelin/PetHUD/LPOverlay.m")
        self.assertIn("own.identity.role == .petHUD(interactive: interactive, instance: instance)", host)
        self.assertIn("own.isMobile", host)
        self.assertIn('guard LPLoadEnabled() else {', host)
        self.assertIn('startupLog.info("HUD startup blocked: desktop pet switch is off")', host)
        self.assertLess(overlay.index("if (!LPLoadEnabled())"), overlay.index("[overlay openInteractive:interactive]"))
        for path in (ROOT / "Apelin/PetHUD").glob("*"):
            if path.suffix in (".m", ".h", ".swift"):
                with self.subTest(path=path.name):
                    text = path.read_text()
                    for forbidden in ("getpeereid(", "LPListener", "LPSpawnHUDProcess", "posix_spawn(",
                                      "agentApprove(", "agentAbort(", "ownerVerified: true", "ForegroundBackground.",
                                      "ChatWidgetPublisher", "BKSProcessAssertion", "PreventSuspend"):
                        self.assertNotIn(forbidden, text)
        prefs = read("Apelin/PetHUD/LPSettings.m")
        self.assertIn("CFGetTypeID(value) == CFBooleanGetTypeID()", prefs)
        self.assertNotIn("pet-hud-desired.json", overlay)
        self.assertIn('isEqualToString:@"apelin"', prefs)
        self.assertIn('initWithUUIDString:session', prefs)

    def test_hud_startup_failures_have_filtered_diagnostics_without_private_data(self):
        host = read("Apelin/PetHUD/PetHUDHost.swift")
        overlay = read("Apelin/PetHUD/LPOverlay.m")
        window = read("Apelin/PetHUD/LPPetWindow.m")
        for marker in (
            'Logger(subsystem: "wiki.qaq.apelin", category: "PetHUD")',
            'startupLog.error("HUD startup failed: authenticated control endpoint could not start")',
            'os_log_create("wiki.qaq.apelin", "PetHUD")',
            "桌宠窗口等待状态未满足", "桌宠 UIKit 初始化失败", "桌宠窗口初始化未完成",
            "桌宠窗口已建但可执行文件观察器启动失败", "桌宠首帧布局失败",
            'gWindowDiagnostic = !placed ? @"桌宠窗口布局失败" : @"系统窗口显示上下文不可用"',
        ):
            with self.subTest(marker=marker):
                self.assertIn(marker, host + overlay + window)
        for forbidden in ("argv=%{public}", "token=%{public}", "path=%{public}"):
            self.assertNotIn(forbidden, host + overlay + window)

    def test_privacy_hidden_window_is_restored_after_display_rebind(self):
        overlay = read("Apelin/PetHUD/LPOverlay.m")
        rebind = overlay[overlay.index("- (void)rebindAllDisplayContexts {"):overlay.index("- (void)refreshState {")]
        self.assertIn("[_petWindow setPrivacyHidden:NO]", rebind)
        self.assertLess(rebind.index("[_petWindow rebindDisplayContext]"),
                        rebind.index("[_petWindow setPrivacyHidden:NO]"))

    @staticmethod
    def hud_signature_gate():
        path = ROOT / "Scripts/check-pet-hud-entitlements.py"
        spec = importlib.util.spec_from_file_location("pet_hud_entitlements", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def test_hud_app_has_display_and_input_entitlements(self):
        gate = self.hud_signature_gate()
        permissions = plistlib.loads((ROOT / "Packaging/Apelin.entitlements").read_bytes())
        self.assertEqual(gate.validate(permissions, "app"), [])

    def test_hud_permissions_do_not_leak_to_auxiliary_products(self):
        gate = self.hud_signature_gate()
        paths = [ROOT / "Packaging" / name for name in (
            "Apelind.entitlements", "ApelinWidgets.entitlements", "ApelinShare.entitlements")]
        paths += sorted((ROOT / "Packaging/Workers").glob("*.entitlements"))
        for path in paths:
            with self.subTest(path=path.name):
                role = "diagnostics" if path.name == "apelin-diagnostics.entitlements" else "helper"
                self.assertEqual(gate.validate(plistlib.loads(path.read_bytes()), role), [])

    def test_hud_signature_gate_rejects_missing_or_non_boolean_permissions(self):
        gate = self.hud_signature_gate()
        complete = dict.fromkeys(gate.PET_HUD_ENTITLEMENTS, True)
        self.assertEqual(set(complete), {
            "com.apple.QuartzCore.displayable-context",
            "com.apple.springboard.accessibility-window-hosting",
            "com.apple.private.hid.client.event-monitor",
            "com.apple.private.hid.client.event-dispatch",
        })
        self.assertEqual(gate.validate(complete, "app"), [])
        diagnostics = dict.fromkeys(gate.DIAGNOSTICS_ENTITLEMENTS, True)
        self.assertEqual(set(diagnostics), {
            "com.apple.QuartzCore.displayable-context",
            "com.apple.private.hid.client.event-dispatch",
        })
        self.assertEqual(gate.validate(diagnostics, "diagnostics"), [])
        self.assertTrue(gate.validate({}, "diagnostics"))
        self.assertTrue(gate.validate(complete, "diagnostics"))
        for key in complete:
            missing = dict(complete)
            del missing[key]
            self.assertTrue(gate.validate(missing, "app"))
            for value in (False, 0, 1, "true", None):
                with self.subTest(key=key, value=value):
                    changed = dict(complete, **{key: value})
                    self.assertTrue(gate.validate(changed, "app"))
                    self.assertTrue(gate.validate({key: value}, "helper"))
        for value in ([], None, True, "not-a-dictionary"):
            self.assertTrue(gate.validate(value, "app"))
        with self.assertRaises(ValueError):
            gate.validate(complete, "unknown")

    def test_hud_final_signatures_are_checked_after_signing(self):
        packager = read("Scripts/package-deb.sh")
        checker = 'python3 -I -B "$repository_root/Scripts/check-pet-hud-entitlements.py"'
        final_signatures = (
            ('ldid -e "$installed_app/$app_executable" >"$app_signed_entitlements"',
             f'{checker} app "$app_signed_entitlements"'),
            ('ldid -e "$installed_daemon" >"$daemon_signed_entitlements"',
             f'{checker} helper "$daemon_signed_entitlements"'),
            ('ldid -e "$extension" >"$signed_entitlements"',
             f'{checker} helper "$signed_entitlements"'),
            ('ldid -e "$installed_workers/$worker" >"$worker_signed_entitlements"',
             f'{checker} helper "$worker_signed_entitlements"'),
            ('ldid -e "$installed_workers/$worker" >"$worker_signed_entitlements"',
             f'{checker} diagnostics "$worker_signed_entitlements"'),
        )
        self.assertIn('if [[ "$worker" == apelin-diagnostics ]]; then', packager)
        for extraction, check in final_signatures:
            with self.subTest(check=check):
                self.assertTrue(check in packager, f"最终签名校验未接入：{check}")
                self.assertLess(packager.index(extraction), packager.index(check))

    def test_hud_privacy_and_accessibility_are_explicit(self):
        overlay = read("Apelin/PetHUD/LPOverlay.m")
        for marker in ("if (!_observingLock || !_observingBlank || _isLocked || _isBlanked) {",
                       "if (locked) [self hideForPrivacy]", "if (blanked) [self hideForPrivacy]",
                       "[_petWindow setPrivacyHidden:YES]", "_isLocked || _isBlanked) return;"):
            self.assertIn(marker, overlay)
        self.assertNotIn("_optimisticallyResolvedApprovalID", overlay)
        submit = overlay[overlay.index("_contextMenu.onSubmitApproval ="):overlay.index("- (void)persistDesiredEnabled:")]
        self.assertNotIn("celebrate]", submit)
        menu = read("Apelin/PetHUD/LPContextMenu.m")
        for marker in ("element.accessibilityLabel = target.name", "element.accessibilityTraits = target.traits",
                       "UIAccessibilityTraitSelected", "owner->_renderEpoch != epoch", '@"关闭菜单"'):
            self.assertIn(marker, menu)
        self.assertNotIn("UIAccessibilityPostNotification", menu)
        window = read("Apelin/PetHUD/LPPetWindow.m")
        self.assertIn('_body.isAccessibilityElement = YES', window)
        self.assertIn('@"Apelin 桌宠"', window)
        self.assertIn('initWithName:@"打开桌宠菜单"', window)
        self.assertIn("_body.accessibilityValue = text", window)
        self.assertIn("_body.accessibilityElementsHidden = hidden", window)

    def test_external_assets_are_frozen_bounded_and_builtin_cannot_be_shadowed(self):
        assets = read("Apelin/PetHUD/LPAssets.m")
        for marker in ("realpath(", "O_NOFOLLOW", "O_DIRECTORY", "openat(", "S_ISREG(before.st_mode)",
                       "before.st_size > maximumBytes", "LPSameAsset(&before, &after)", "st_ctimespec"):
            self.assertIn(marker, assets)
        character = read("Apelin/PetHUD/LPCharacter.m")
        for marker in ("64 * 1024", "CGImageSourceCopyPropertiesAtIndex", "CGImageSourceGetCount(source) == 1",
                       "4 * 1024 * 1024", "declaredFrames > 120", "fwValue > 512", "CFBooleanGetTypeID()",
                       "if (isBuiltin) return LPBuiltinCharacterFrames", "16 * 1024 * 1024"):
            self.assertIn(marker, character)
        for forbidden in ("dataWithContentsOfFile:", "imageWithContentsOfFile:"):
            self.assertNotIn(forbidden, character)
        self.assertIn("Scripts/test-pet-render-assets.sh", read("Scripts/test-chat-transcript.sh"))
        runner = read("Scripts/test-pet-render-assets.sh")
        self.assertIn("for arch in arm64 arm64e", runner)
        self.assertIn("ldid -STests/PetHUDLifecycle/Tool.entitlements", runner)
        self.assertIn('rm -rf -- "${work:?}"', runner)

    def test_hud_headers_are_not_resources_and_bridge_is_app_only(self):
        project = read("Apelin.xcodeproj/project.pbxproj")
        self.assertEqual(project.count('SWIFT_OBJC_BRIDGING_HEADER = "Apelin/PetHUD/ApelinPetHUD-Bridging-Header.h";'), 2)
        for path in (ROOT / "Apelin/PetHUD").glob("*.h"):
            self.assertIn(f"PetHUD/{path.name},", project)


    def test_control_authentication_precedes_decode_and_has_no_authority_opcodes(self):
        wire = read("Shared/PetControl/PetControl.c")
        header = read("Shared/PetControl/PetControl.h")
        frame = wire[wire.index("static bool ReadFrame("):wire.index("static bool WriteFrame(")]
        self.assertLess(frame.index("APProcessPeerMatches(fd, peer)"), frame.index("Transfer(fd, words, 16"))
        self.assertEqual(frame.count("APProcessPeerMatches(fd, peer)"), 2)
        self.assertLess(frame.rindex("APProcessPeerMatches(fd, peer)"), frame.index("ntohl(words[index])"))
        for marker in ("AP_PET_QUERY = 1", "AP_PET_STOP = 2", "AP_PET_HEARTBEAT = 4", "AP_PET_DEADLINE_MS = 800"):
            self.assertIn(marker, header)
        for forbidden in ("agentApprove", "agentAbort", "ownerVerified", "system(", "execve("):
            self.assertNotIn(forbidden, wire)
        self.assertIn("deadline - now", wire)
        self.assertIn("words[3] > 1", wire)

    def test_reply_keeps_kernel_peer_evidence_until_client_finishes_validation(self):
        wire = read("Shared/PetControl/PetControl.c")
        reply = wire[wire.index("bool APPetControlReply("):wire.index("bool APPetControlRequest(")]
        self.assertIn("WriteFrame(fd, peer, operation, ready ? 1 : 0, deadline)", reply)
        self.assertIn("WaitForPeerRelease(fd, deadline)", reply)
        release = wire[wire.index("static bool WaitForPeerRelease("):wire.index("bool APPetControlReply(")]
        for marker in ("Wait(fd, POLLIN, deadline)", "recv(fd, &extra, sizeof(extra), 0)",
                       "count == 0 ? true : Refuse(EPROTO)"):
            self.assertIn(marker, release)
        for forbidden in ("usleep(", "sleep(", "ReadFrame(", "AP_PET_QUERY"):
            self.assertNotIn(forbidden, release)
        for name, end in (("APPetControlRequest", "APPetControlReceiveMessage"),
                          ("APPetHeartbeatRequest", "APPetMirrorRequest"), ("APPetMirrorRequest", None)):
            body = wire[wire.index(f"bool {name}("):]
            if end:
                body = body[:body.index(f"bool {end}(")]
            self.assertLess(body.index("ReadFrame(fd, peer, words, deadline)"), body.index("shutdown(fd, SHUT_WR)"))
        native = read("Tests/PetHUDLifecycle/control_transport.c")
        for marker in ("应答和等待释放共用八百毫秒期限", "额外字节立即拒绝，不解释第二条报文"):
            self.assertIn(marker, native)

    def test_actual_async_control_server_renewal_and_recovery_are_exercised(self):
        runner = read("Scripts/test-pet-control-server.sh")
        for marker in ("for arch in arm64 arm64e", "production-control.o", "test-control.o",
                       "control_server_dependencies.h", "Shared/PetControl/PetControl.c",
                       "ldid -STests/PetHUDLifecycle/Tool.entitlements"):
            self.assertIn(marker, runner)
        self.assertIn("Scripts/test-pet-control-server.sh", read("Scripts/test-chat-transcript.sh"))
        dependencies = read("Tests/PetHUDLifecycle/control_server_dependencies.h")
        self.assertEqual(re.findall(r"^#define (\w+)", dependencies, re.M), ["APPetEndpointOpen"])
        fixture = read("Tests/PetHUDLifecycle/control_server.m")
        for marker in ("[server start]", "APProcessPeerMatches(fd, expected)", "i < 10", "- began > 8",
                       "过期后重新发布完整新序号可恢复连接", "授权拒绝时不能续租", "断线文档不能靠心跳恢复"):
            self.assertIn(marker, fixture)

    def test_singleton_resources_fail_closed_and_old_close_cannot_unlink(self):
        wire = read("Shared/PetControl/PetControl.c")
        for marker in ("LOCK_EX | LOCK_NB", "O_NOFOLLOW", "AT_SYMLINK_NOFOLLOW", "held.st_nlink == 1",
                       "named.st_dev == held.st_dev", "named.st_ino == held.st_ino", "realpath(directory, canonical)"):
            self.assertIn(marker, wire)
        close = wire[wire.index("void APPetEndpointClose("):wire.index("bool APPetEndpointOpen(")]
        self.assertNotIn("unlink", close)
        listen = wire[wire.index("bool APPetEndpointListen("):wire.index("int APPetEndpointConnect(")]
        self.assertLess(listen.index("flock(e->lockFD"), listen.index("unlinkat("))
        self.assertIn("!S_ISSOCK(old.st_mode)", listen)
        self.assertIn("(old.st_mode & 07777) != 0600", listen)

    def test_supervisor_is_unique_serial_and_keeps_exit_evidence(self):
        supervisor = read("Apelin/Service/PetHUDSupervisor.swift")
        for marker in ("actor PetHUDSupervisor", "private init() {}", "guard !reconciling",
                       "defer { reconciling = false }", "case .unavailable:", "if held != nil",
                       "model.desired == target", "peer.identity.pid == launch.pid",
                       "peer.identity.role == .petHUD(interactive: target.interactive, instance: ticket)",
                       "held.hasExited", "LPPetReapChild($0) == 1", "retry.take(at: now)"):
            self.assertIn(marker, supervisor)
        stop = supervisor[supervisor.index("private func requestStop("):supervisor.index("private nonisolated static func probe(")]
        self.assertNotIn("didStop", stop)
        self.assertNotIn("held = nil", stop)
        for forbidden in ("kill(", "killall(", "ForegroundBackground.", "ChatWidgetPublisher", "ownerVerified: true"):
            self.assertNotIn(forbidden, supervisor)
        self.assertIn("binding.authenticateHUD(on: fd)", supervisor)
        self.assertIn("peer.isSameProcess(as: expected)", supervisor)

    def test_actual_spawn_boundary_is_closed_role_and_default_off(self):
        executor = read("Apelin/Application/PetHUDProcessExecutor.m")
        header = read("Apelin/Application/PetHUDProcessExecutor.h")
        self.assertNotIn("arguments:", header)
        self.assertIn("if (!LPLoadEnabled())", executor)
        self.assertLess(executor.index("if (!LPLoadEnabled())"), executor.index("posix_spawn(&pid"))
        for marker in ("APProcessSnapshotIsMobile(&own)", "APProcessSnapshotHasTrustedExecutable(&own)",
                       'strncmp(argument, "--pet-", 6)', 'strncmp(argument, "--plugin-host", 13)',
                       "POSIX_SPAWN_CLOEXEC_DEFAULT", "POSIX_SPAWN_SETSID", "POSIX_SPAWN_SETPGROUP",
                       "posix_spawnattr_setpgroup(&attributes, 0)", "NSBundle.mainBundle.executablePath",
                       "waitpid(pid, &status, WNOHANG)"):
            self.assertIn(marker, executor)
        for forbidden in ("kill(", "environ", "setuid(", "setgid(", "getpeereid("):
            if forbidden == "environ":
                self.assertNotIn("environ;", executor)
            else:
                self.assertNotIn(forbidden, executor)
        self.assertIn("Task { await PetHUDSupervisor.shared.start() }", read("Apelin/Application/AppDelegate.swift"))

    def test_host_holds_lock_and_stop_state_cannot_become_ready_again(self):
        host = read("Apelin/PetHUD/PetHUDHost.swift")
        self.assertLess(host.index("control.start()"), host.index("return LPPetHUDRun(interactive)"))
        for marker in ("binding.authenticateApplication(on: fd)", "control.shouldKeepRunning()",
                       "parent.identity.role == .application", "current.isSameProcess(as: owner)",
                       "LPLoadInteractive() == interactive", "LPLoadLifecycle() == mode", "defer { control.finish() }"):
            self.assertIn(marker, host)
        control = read("Apelin/PetHUD/LPControl.m")
        self.assertLess(control.index("owner->_authorize(fd)"), control.index("APPetControlReceiveMessage(fd"))
        self.assertIn("atomic_store(&owner->_stopRequested, true)", control)
        self.assertIn("if (atomic_load(&_stopRequested)) atomic_store(&_ready, false)", control)
        self.assertIn("atomic_load(&owner->_ready) && !atomic_load(&owner->_stopRequested)", control)
        overlay = read("Apelin/PetHUD/LPOverlay.m")
        self.assertIn("if (gWindowReadyBlock) gWindowReadyBlock(YES)", overlay)
        self.assertIn("if (gWindowReadyBlock) gWindowReadyBlock(NO)", overlay)

    def test_retry_and_recovery_regressions_are_production_models(self):
        budget = read("Shared/Protocol/PetHUDRetryBudget.swift")
        for marker in ("now.isFinite", "now >= $0", "now - $0 >= 60", "attempts.count < 3", "now - $0 >= 5"):
            self.assertIn(marker, budget)
        self.assertIn("checkRecoveredInstanceAndBudget()", self.tests)
        self.assertIn("!model.recover(identity(role: .pluginHost))", self.tests)
        self.assertIn("Shared/Protocol/PetHUDRetryBudget.swift", read("Scripts/test-chat-transcript.sh"))
        native = read("Shared/ProcessIdentity/ProcessIdentity.c")
        proof = native[native.index("bool APProcessSnapshotHasExited("):native.index("bool APProcessPeerRead(")]
        self.assertIn("return errno == ESRCH", proof)
        self.assertIn("current.startSeconds != snapshot->startedAtSeconds", proof)
        self.assertNotIn("kill(", proof)

    def test_native_control_probes_run_production_and_are_isolated(self):
        runner = read("Scripts/test-pet-control.sh")
        for marker in ("architectures=(arm64 arm64e)", "Shared/PetControl/PetControl.c",
                       "ldid -STests/PetHUDLifecycle/Tool.entitlements", 'rm -rf -- "${work:?}"'):
            self.assertIn(marker, runner)
        probe = read("Tests/PetHUDLifecycle/control_transport.c")
        for marker in ("TestEndpoint()", "TestWire()", "MSG_PEEK", "duration >= .65 && duration < 1.5",
                       "APPetControlReceive(fd, &wrong", "APProcessSnapshotHasExited"):
            self.assertIn(marker, probe)
        self.assertNotIn("LPPetControlDirectory", probe)
        self.assertIn("Scripts/test-pet-control.sh", read("Scripts/test-chat-transcript.sh"))

    def test_control_module_headers_are_not_resources(self):
        project = read("Apelin.xcodeproj/project.pbxproj")
        self.assertEqual(project.count("PetControl/module.modulemap,"), 2)
        self.assertEqual(project.count("PetControl/PetControl.h,"), 2)
        self.assertIn("Application/PetHUDProcessExecutor.h,", project)
        self.assertIn("$(SRCROOT)/Shared/PetControl", read("Configuration/Base.xcconfig"))


    def test_mirror_is_bounded_readonly_and_identity_checked_around_body(self):
        wire = read("Shared/PetControl/PetControl.c")
        body = wire[wire.index("bool APPetControlReceiveMessage("):wire.index("bool APPetMirrorRequest(")]
        self.assertIn("count > AP_PET_MIRROR_MAX_BYTES || count > capacity", body)
        self.assertEqual(body.count("APProcessPeerMatches(fd, peer)"), 2)
        self.assertLess(body.index("count > AP_PET_MIRROR_MAX_BYTES"), body.index("Transfer(fd, body, count, false, deadline)"))
        self.assertIn("ReadFrame(fd, peer, words, deadline)", body)
        self.assertIn("AP_PET_MIRROR_MAX_BYTES = 65536", read("Shared/PetControl/PetControl.h"))
        server = read("Apelin/PetHUD/LPControl.m")
        self.assertLess(server.index("owner->_authorize(fd)"), server.index("APPetControlReceiveMessage(fd"))
        self.assertIn("[owner->_mirror acceptData:data peerSnapshot:&peer]", server)
        for forbidden in ("agentApprove(", "ownerVerified: true", "agentAbort("):
            self.assertNotIn(forbidden, server)

    def test_mirror_expiry_order_and_original_ids_are_enforced(self):
        mirror = read("Apelin/PetHUD/LPStateMirror.m")
        for marker in ("now - [root[@\"observedAt\"] doubleValue] >= 8", "age >= 8", "_sequence",
                       "_receivedAt", "renewLeaseForPeerSnapshot:", "APProcessSnapshotEqual(&_source, peer)",
                       "APProcessSnapshotHasExited(&_source)", "pending.sessionID = selected[@\"sessionID\"]", "pending.approvalID = approval[@\"id\"]",
                       "pending.allowsSessionScope = NO", "[root[@\"sessions\"] count] > 24"):
            self.assertIn(marker, mirror)
        for forbidden in ("writeToFile:", "NSUserDefaults", "agentApprove(", "ownerVerified: true", "selectedOptions"):
            self.assertNotIn(forbidden, mirror)
        host = read("Apelin/PetHUD/PetHUDHost.swift")
        self.assertIn("mirror.containsApproval(approvalID, session: sessionID)", host)
        self.assertIn("mirror.snapshot(pinned: pinned, focus: focus)", host)
        self.assertNotIn("会话状态尚未连接", host)
        overlay = read("Apelin/PetHUD/LPOverlay.m")
        self.assertIn("![oldApproval isEqualToString:newApproval]", overlay)

    def test_mirror_producer_does_not_rebuild_ui_or_leak_content(self):
        producer = read("Apelin/Service/PetHUDMirrorPublisher.swift")
        projection = read("Apelin/Service/PetHUDMirrorProjection.swift")
        for forbidden in ("runtime.transcript(", "prepareEvents(", "loadEvents(", "attachment(", "ChatWidget"):
            self.assertNotIn(forbidden, producer + projection)
        self.assertIn("petHUDHostCheckedAt.map { now >= $0 && now - $0 < 8 }", producer)
        self.assertIn("ApprovalCardText.isRoot(event.payload)", projection)
        self.assertIn("ApprovalCardText.question(event.payload)", projection)
        self.assertIn("for event in record.events.dropFirst(entry.count)", projection)
        self.assertIn("sessionID: sessionID", projection)
        self.assertIn("record.run != .ended", projection)
        supervisor = read("Apelin/Service/PetHUDSupervisor.swift")
        self.assertIn("!hasFreshWorkCount", supervisor)
        self.assertIn("held != nil || launch != nil ? model.desired : nil", supervisor)
        self.assertIn("APPetMirrorRequest(fd, snapshot", supervisor)
        self.assertIn("APPetHeartbeatRequest(fd, $0)", supervisor)
        self.assertIn("sameMirrorState", supervisor)
        self.assertIn("if !working", projection)
        self.assertIn("Entry(count: record.events.count", projection)
        self.assertIn("newestEventAt", projection)
        harness = read("Scripts/test-chat-transcript.sh")
        self.assertIn("Tests/ChatTranscript/PetHUDMirrorCheck.swift", harness)
        self.assertIn("Scripts/test-pet-state-mirror.sh", harness)


    def test_settings_entry_is_separate_from_background_and_uses_native_preferences(self):
        entry = read("Apelin/Interface/Settings/SettingsViewController.swift")
        settings = read("Apelin/Interface/Settings/PetHUDSettingsController.swift")
        self.assertIn("case .petHUD: page = PetHUDSettingsController()", entry)
        self.assertIn("case .foregroundBackground: page = ForegroundBackgroundController()", entry)
        for marker in ("enabled = LPLoadEnabled()", "interactive = LPLoadInteractive()", "lifecycle = LPLoadLifecycle()",
                       "settings = LPLoadSettings()", "await PetHUDSupervisor.shared.settingsStatus()", "statusText = status.summary"):
            self.assertIn(marker, settings)
        for forbidden in ("UserDefaults", "register(defaults:", "ForegroundBackground.", "ChatWidgetPublisher",
                          "ownerVerified", "posix_spawn(", "agentApprove("):
            self.assertNotIn(forbidden, settings)
        self.assertIn("return saved", read("Apelin/PetHUD/LPSettings.m"))

    def test_settings_writes_only_selected_fields_and_reads_back(self):
        settings = read("Apelin/Interface/Settings/PetHUDSettingsController.swift")
        for marker in ("var updated = LPLoadSettings()", "LPSaveFields(updated, mask)", "mask = [.horizontal, .edge]",
                       "text.utf8.allSatisfy", "number.isFinite", "number >= lower, number <= upper",
                       "readPreferences()", 'presentNotice(title: "未确认设置写入"', "choice.selected != indexPath.row"):
            self.assertIn(marker, settings)
        self.assertNotIn("LPSaveSettings(", settings)
        self.assertNotIn("LPSaveEnabled(true)", settings)
        self.assertIn("cell.accessibilityTraits = selected ? [.button, .selected] : .button", settings)
        self.assertIn("control.accessibilityLabel = label", settings)
        self.assertNotIn("UIAccessibility.post", settings)

    def test_master_read_sync_failure_is_closed_and_numbers_exclude_booleans(self):
        prefs = read("Apelin/PetHUD/LPSettings.m")
        enabled = prefs[prefs.index("BOOL LPLoadEnabled("):prefs.index("BOOL LPLoadInteractive(")]
        self.assertLess(enabled.index("if (!CFPreferencesAppSynchronize(domain)) return NO"), enabled.index("CFPreferencesCopyAppValue"))
        number = prefs[prefs.index("static double PrefNumber("):prefs.index("LPSettings LPLoadSettings(")]
        self.assertIn("CFBooleanGetTypeID()", number)
        self.assertIn("BOOL LPSaveFields(", prefs)
        self.assertIn("if (saved) notify_post", prefs)

    def test_manual_activation_cannot_survive_master_or_lifecycle_changes(self):
        supervisor = read("Apelin/Service/PetHUDSupervisor.swift")
        self.assertIn("active && LPLoadEnabled() && LPLoadLifecycle() == PetHUDLifecycleMode.manualOnly.rawValue", supervisor)
        self.assertIn("if !enabled || lifecycle != PetHUDLifecycleMode.manualOnly.rawValue { manualActivation = false }", supervisor)
        settings = read("Apelin/Interface/Settings/PetHUDSettingsController.swift")
        self.assertIn("resetManualActivation: true", settings)
        self.assertIn("resetManualActivation: choice == .lifecycle", settings)
        self.assertIn("await PetHUDSupervisor.shared.setManualActivation(false)", settings)
        self.assertIn("poller?.cancel()", settings)

    def test_hud_reloads_visual_preferences_without_control_authority(self):
        overlay = read("Apelin/PetHUD/LPOverlay.m")
        reload = overlay[overlay.index("- (void)reloadSavedSettings {"):overlay.index("- (void)reloadAppearance {")]
        for marker in ("if (_closed || _dragging) return", "LPSettings saved = LPLoadSettings()", "_settings = saved"):
            self.assertIn(marker, reload)
        self.assertIn("[s reloadSavedSettings]", overlay)
        self.assertIn("[self reloadSavedSettings]", overlay)
        self.assertNotIn("LPSaveEnabled", reload)

    def test_settings_catalog_keys_and_shipped_languages_are_complete(self):
        settings = read("Apelin/Interface/Settings/PetHUDSettingsController.swift")
        entry = read("Apelin/Interface/Settings/SettingsViewController.swift")
        keys = set(re.findall(r'String\(localized: "([^"]+)", table: "PetHUD"\)', settings + entry))
        catalog = json.loads(read("Apelin/Resources/PetHUD.xcstrings"))["strings"]
        self.assertEqual(keys, set(catalog))
        for key in keys:
            self.assertNotIn("shouldTranslate", catalog[key])
            for language in ("en", "ar", "de", "es", "fr", "it", "ja", "ko", "pt-BR", "ru", "vi", "zh-Hans", "zh-Hant"):
                unit = catalog[key]["localizations"][language]["stringUnit"]
                self.assertEqual(unit["state"], "translated")
                self.assertTrue(unit["value"])
            self.assertEqual(catalog[key]["localizations"]["zh-Hans"]["stringUnit"]["value"], key)

    def test_preference_probe_replaces_dependencies_not_production_behavior(self):
        harness = read("Scripts/test-chat-transcript.sh")
        runner = read("Scripts/test-pet-settings.sh")
        self.assertIn("Scripts/test-pet-settings.sh", harness)
        for marker in ("-include Tests/PetHUDLifecycle/settings_dependencies.h", "Apelin/PetHUD/LPSettings.m",
                       "for arch in arm64 arm64e", "ldid -STests/PetHUDLifecycle/Tool.entitlements", 'rm -rf -- "${work:?}"'):
            self.assertIn(marker, runner)
        deps = read("Tests/PetHUDLifecycle/settings_dependencies.h")
        self.assertIn("#define CFPreferencesCopyAppValue LPPetTestCopyValue", deps)
        self.assertIn("#define notify_post LPPetTestNotify", deps)
        self.assertNotIn("settings_dependencies", read("Apelin/PetHUD/LPSettings.m"))


    def test_pack_preparation_is_read_only_and_freezes_fd_bytes(self):
        core = read("Apelin/PetHUD/LPPetPack.m")
        for marker in ("realpath(", "O_NOFOLLOW", "O_NONBLOCK", "AT_SYMLINK_NOFOLLOW", "st_nlink != 1",
                       "SameFile(&before, &after)", "SameFile(&snapshot, &named)", "DirectoryNames(fd)",
                       "NSData dataWithBytes:data.bytes length:data.length"):
            self.assertIn(marker, core)
        for forbidden in ("writeToFile:", "writeToURL:", "mkdir(", "unlink(", "rename(", "removeItem", "URLSession", "LPSave"):
            self.assertNotIn(forbidden, core)
        self.assertIn('openat(fd, ".",', core)
        self.assertNotIn("fdopendir(dup(", core)

    def test_pack_manifest_is_closed_and_builtin_reserved(self):
        core = read("Apelin/PetHUD/LPPetPack.m")
        for marker in ('hasPrefix:@"builtin."', "CFBooleanGetTypeID()", "round(number) == number",
                       "OnlyKeys(state", "OnlyKeys(json", "[keys containsObject:key]", "depth > 8", "c->keys > 512"):
            self.assertIn(marker, core)
        self.assertIn('NS_SWIFT_UNAVAILABLE("请通过角色包原生存储封装', read("Apelin/PetHUD/LPPetPack.h"))

    def test_pack_images_have_cumulative_decode_and_frame_budgets(self):
        core = read("Apelin/PetHUD/LPPetPack.m")
        header = read("Apelin/PetHUD/LPPetPackInternal.h")
        for marker in ("LPPackManifestLimit = 64 * 1024", "LPPackImageLimit = 8 * 1024 * 1024",
                       "LPPackTotalLimit = 32 * 1024 * 1024", "LPPackPixelLimit = 4 * 1024 * 1024",
                       "LPPackTotalPixelLimit = 8 * 1024 * 1024"):
            self.assertIn(marker, header)
        for marker in ("CGImageSourceGetCount(source) == 1", "kCGImageSourceShouldCacheImmediately",
                       "LPPackTotalPixelLimit - pixels", "LPPackTotalPixelLimit - framePixels", "frames > width / fw"):
            self.assertIn(marker, core)
        self.assertIn("@autoreleasepool { size = ImageSize(files[name], name); }\n        // NSError", core)

    def test_zip_core_checks_central_local_sizes_crc_and_contiguous_coverage(self):
        zip_core = read("Apelin/PetHUD/LPPetPackZIP.m")
        for marker in ("LPPackZIPLimit", "local != localCursor", "memcmp(header + 30, rawName.bytes, nameLength)",
                       "stream.total_in == compressed", "stream.total_out == length", "crc32(0, data.bytes",
                       "cursor != end || localCursor != directoryOffset", "S_IFDIR : S_IFREG", "flags & ~0x080e",
                       "expanded > LPPackTotalLimit - total", "[names containsObject:folded]"):
            self.assertIn(marker, zip_core)
        for forbidden in ("archive_read_extract", "system(", "popen(", "fopen(", "writeToFile:", "open("):
            self.assertNotIn(forbidden, zip_core)
        self.assertIn("type != 0x5455 && type != 0x7875 && type != 0x000a", zip_core)

    def test_pack_probes_use_independent_zip_fixtures_and_preserve_failures(self):
        runner = read("Scripts/test-pet-pack-core.sh")
        for marker in ("Apelin/PetHUD/LPPetPack.m", "Apelin/PetHUD/LPPetPackZIP.m", "for arch in arm64 arm64e",
                       "ldid -STests/PetHUDLifecycle/Tool.entitlements", "zip_fixtures.py generate", "zip_fixtures.py verify",
                       "-Wall -Wextra -Werror", "status=$?", 'rm -rf -- "${work:?}"'):
            self.assertIn(marker, runner)
        fixtures = read("Tests/PetHUDLifecycle/zip_fixtures.py")
        self.assertIn("zipfile.ZipFile", fixtures)
        self.assertIn("bundle.testzip()", fixtures)
        self.assertIn("Scripts/test-pet-pack-core.sh", read("Scripts/test-chat-transcript.sh"))

    def test_zlib_is_linked_only_in_application_configurations(self):
        project = read("Apelin.xcodeproj/project.pbxproj")
        self.assertEqual(project.count('"-lz",'), 2)
        for config, following in (("0061", "0062"), ("0062", "0071")):
            start = project.index(f"AA000000000000000000{config} /*")
            end = project.index(f"AA000000000000000000{following} /*", start + 1)
            self.assertIn('"-lz",', project[start:end])
        self.assertNotIn("LPPetPack.h", read("Apelin/PetHUD/ApelinPetHUD-Bridging-Header.h"))


    def test_store_anchors_roots_and_refuses_links_or_foreign_writes(self):
        store = read("Apelin/PetHUD/LPPetPackStore.m")
        for marker in ("realpath(", "O_NOFOLLOW", "AT_SYMLINK_NOFOLLOW", "st_uid == getuid()",
                       "value.st_mode & 0022", "BaseStillNamed", "NamedIdentity(_baseFD, @\"Pets\"",
                       "LOCK_EX | LOCK_NB", "@synchronized (self)"):
            self.assertIn(marker, store)
        for forbidden in ("URLSession", "LPSave", "notify_post", "system(", "popen(", "removeItem", "fts_open"):
            self.assertNotIn(forbidden, store)

    def test_store_revalidates_full_target_snapshot_and_case_aliases(self):
        store = read("Apelin/PetHUD/LPPetPackStore.m")
        for marker in ("SameSnapshot", "CC_SHA256_Update", "a.fingerprint isEqualToData:b.fingerprint",
                       "fileStats", "identifier.lowercaseString", "record.rootStat", "LPPackPrepareDirectoryFD"):
            self.assertIn(marker, store)
        self.assertIn('"builtin."', store)
        self.assertIn("renamed ? SameIdentity", store)

    def test_store_publishes_with_atomic_exclusive_or_swap_and_no_recursive_cleanup(self):
        store = read("Apelin/PetHUD/LPPetPackStore.m")
        for marker in ("RENAME_SWAP : RENAME_EXCL", "CleanKnownDirectory", "EqualRecord(record, displaced, YES)",
                       "EqualRecord(record, removed, YES)", "LPPetPackCommitUncertain", "fsync(_petsFD)",
                       "now.st_nlink != 1", "LPStoreEntryLimit = 128", "LPStorePackLimit = 64"):
            self.assertIn(marker, store)
        self.assertNotIn("CleanKnownDirectory(parent", store)  # 不能递归调用自身
        self.assertNotIn("withIntermediateDirectories", store)

    def test_import_confirmation_retains_frozen_bytes_and_root_not_source_url(self):
        service = read("Apelin/Service/PetPackService.swift")
        ui = read("Apelin/Interface/Settings/PetPackController.swift")
        pending = service[service.index("struct PetPackImport:"):service.index("struct PetPackTemporaryExport:")]
        for marker in ("let store: LPPetPackStore", "let prepared: PreparedPetPack", "let replacing: InstalledPetPack?"):
            self.assertIn(marker, pending)
        self.assertNotIn("URL", pending)
        self.assertIn("SecurityScopedFileReader.coordinateRead(at: url)", ui)
        self.assertIn("PreparedPetPack.read(local)", ui)
        self.assertIn("confirmImport(pending)", ui)
        commit = ui[ui.index("private func commitImport"):ui.index("extension PetPackController:")]
        self.assertIn("PetPackService.install(pending)", commit)
        self.assertNotIn("coordinateRead", commit)
        self.assertNotIn("LPSaveAvatarID", commit)

    def test_pack_management_does_not_enable_pet_or_gain_approval_privilege(self):
        ui = read("Apelin/Interface/Settings/PetPackController.swift")
        service = read("Apelin/Service/PetPackService.swift")
        for forbidden in ("LPSaveEnabled", "ownerVerified", "agentApprove", "posix_spawn", "BKSProcessAssertion",
                          "ChatWidgetPublisher", "UserDefaults", "URLSession"):
            self.assertNotIn(forbidden, ui + service)
        self.assertIn("try await PetPackService.validate(record)", ui)
        self.assertIn('LPLoadAvatarID() == record.identifier', ui)
        self.assertIn('LPSaveAvatarID("builtin.cat")', ui)
        self.assertIn('PetPackController {', read("Apelin/Interface/Settings/PetHUDSettingsController.swift"))
        self.assertIn('LPNotifyPetAppearanceChanged()', ui)

    def test_failed_listing_preserves_old_records_and_unknown_disk_entries(self):
        ui = read("Apelin/Interface/Settings/PetPackController.swift")
        failure = ui[ui.index("catch is CancellationError"):ui.index("override func numberOfSections")]
        self.assertNotIn("records = []", failure)
        store = read("Apelin/PetHUD/LPPetPackStore.m")
        listing = store[store.index("- (LPPetPackListing *)readListing"):store.index("- (LPPetPackRecord *)snapshotForIdentifier")]
        self.assertIn("warnings addObject:", listing)
        self.assertNotIn("unlink", listing)

    def test_share_cleanup_handles_cancel_and_anchors_popover(self):
        ui = read("Apelin/Interface/Settings/PetPackController.swift")
        self.assertIn("popoverPresentationController?.sourceRect", ui)
        completion = ui[ui.index("sheet.completionWithItemsHandler"):]
        self.assertIn("PetPackService.finish(export)", completion)
        self.assertNotIn("if completed", completion)
        store = read("Apelin/PetHUD/LPPetPackStore.m")
        self.assertIn("O_WRONLY | O_CREAT | O_EXCL", store)
        self.assertIn("names isEqualToArray:[files.allKeys", store)

    def test_pack_ui_names_busy_action_without_property_setter_collision(self):
        ui = read("Apelin/Interface/Settings/PetPackController.swift")
        self.assertEqual(ui.count("@objc(apelin_setPetBusy:)"), 2)
        self.assertNotIn("@objc private dynamic func setBusy", ui)
        self.assertIn("[.button, .selected]", ui)
        self.assertIn("isAccessibilityElement = true", ui)

    def test_same_id_pack_refresh_has_a_lightweight_heartbeat_fallback(self):
        overlay = read("Apelin/PetHUD/LPOverlay.m")
        reload = overlay[overlay.index("- (void)reloadSavedSettings {"):overlay.index("- (void)reloadAppearance {")]
        for marker in ("LPLoadAvatarID()", "LPExternalAvatarRevision", "_avatarRevision", "appearanceChanged", "LPClearExternalAvatarCache()"):
            self.assertIn(marker, reload)
        assets = read("Apelin/PetHUD/LPAssets.m")
        revision = assets[assets.index("NSString *LPExternalAvatarRevision"):assets.index("NSData *LPReadPackAsset")]
        self.assertIn("O_NOFOLLOW", revision)
        self.assertIn("AT_SYMLINK_NOFOLLOW", revision)
        self.assertNotIn("NSData", revision)
        self.assertNotIn("CGImage", revision)

    def test_storage_failure_and_race_probe_is_production_code(self):
        runner = read("Scripts/test-pet-pack-store.sh")
        for marker in ("Apelin/PetHUD/LPPetPackStore.m", "store_dependencies.h", "for arch in arm64 arm64e",
                       "-Wall -Wextra -Werror", "ldid -STests/PetHUDLifecycle/Tool.entitlements", "status=$?"):
            self.assertIn(marker, runner)
        probe = read("Tests/PetHUDLifecycle/pack_store.m")
        for marker in ("LPPetTestRename", "LPPetTestWrite", "LPPetTestSync", "LPPetTestUnlink", "replaceOnRename",
                       "LOCK_EX | LOCK_NB", "TargetRejection", "ExportTampering", "LPPetPackCommitUncertain"):
            self.assertIn(marker, probe)
        self.assertIn("Scripts/test-pet-pack-store.sh", read("Scripts/test-chat-transcript.sh"))


if __name__ == "__main__":
    unittest.main()
