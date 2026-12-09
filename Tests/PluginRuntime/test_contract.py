#!/usr/bin/env python3
"""源码接入边界检查；不替代原生 JSC 回归、完整编译或生产宿主验收。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text(encoding="utf-8")


class PluginBoundary(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.core = read("Apelin/Plugins/Runtime/APPluginRuntime.m")
        cls.validation = read("Apelin/Plugins/Runtime/APPluginValidation.m")
        cls.bootstrap = read("Apelin/Plugins/Runtime/APPluginBootstrap.h")

    def test_preparation_freezes_raw_manifest_and_source_without_execution(self):
        for marker in ("manifestJSON.copy", "entrySource.copy", "APPluginReview-v1", "CFSwapInt64HostToBig", "CC_SHA256_Update"):
            self.assertIn(marker, self.validation)
        for forbidden in ("JSEvaluateScript", "JSObjectCallAsFunction", "contentsOfFile", "URLSession", "posix_spawn"):
            self.assertNotIn(forbidden, self.validation)

    def test_manifest_capabilities_are_closed_and_never_default_enabled(self):
        for marker in ("APPluginOnlyKeys", '"schemaVersion"', '"permissions"', '"tools.register"', '"hooks."',
                       'isEqualToSet:[NSSet setWithArray:permissions]', "CFBooleanGetTypeID()"):
            self.assertIn(marker, self.validation)
        top_level = self.validation[self.validation.index("if (!APPluginOnlyKeys(m"):self.validation.index("NSDictionary *contributes")]
        self.assertNotIn('"backgroundService"', top_level)
        self.assertIn('contributes[@"backgroundService"]', self.validation)
        self.assertIn('@"background.service"', self.validation)
        for forbidden in ('@"enabled"', 'defaultCatalogURL'):
            self.assertNotIn(forbidden, self.validation)
        activation = self.core[self.core.index("- (BOOL)activateEnabled:"):]
        self.assertLess(activation.index("if (!enabled"), activation.index("JSGlobalContextCreate"))
        self.assertIn("digest isEqualToString:_prepared.reviewDigest", activation)

    def test_json_depth_size_duplicates_and_finite_numbers_are_checked(self):
        for marker in ("APPluginDepthLimit", "APPluginNodeLimit", "APPluginJSONLimit", "[keys containsObject:key]", "FiniteJSON(result)"):
            self.assertIn(marker, self.validation)
        header = read("Apelin/Plugins/Runtime/APPluginInternal.h")
        for marker in ("256 * 1024", "APPluginToolLimit = 32", "APPluginHooksPerEvent = 8"):
            self.assertIn(marker, header)

    def test_no_os_privilege_or_approval_bridge_is_installed(self):
        for forbidden in ("posix_spawn", "system(", "popen(", "URLSession", "NWListener", "FileManager",
                          "NSClassFromString", "JSExport", "agentApprove", "ownerVerified", "LPSaveEnabled",
                          "ChatWidgetPublisher", "BKSProcessAssertion", "notify_post"):
            self.assertNotIn(forbidden, self.core + self.bootstrap)
        self.assertIn("JSObjectMakeFunctionWithCallback", self.core)
        self.assertNotIn("JSObjectSetProperty", self.core)

    def test_tools_are_namespaced_and_never_self_declared_readonly(self):
        self.assertIn('@"xyzl_plugin_"', self.validation)
        for marker in ("APPluginText(name, 32", 'containsString:@"__"', 'hasSuffix:@"_"', '@"isReadOnly": @NO',
                       "_tools[name]", "APPluginSchema(parameters", "APPluginMatchesSchema(input"):
            self.assertIn(marker, self.core)

    def test_registration_is_limited_to_activation_and_poisoned_on_denial(self):
        for marker in ("if (!_registering", "_registrationFailed = YES", "APPluginRegistrationRejected",
                       "_tools.count >= APPluginToolLimit", "_hooks[event].count >= APPluginHooksPerEvent"):
            self.assertIn(marker, self.core)
        self.assertIn("if (!registering", self.bootstrap)
        self.assertIn("registrationDenied(); throw e", self.bootstrap)
        self.assertIn("RegistrationDenied", self.core)

    def test_result_encoder_has_no_unsafe_implicit_to_string_or_json_bridge(self):
        for marker in ("Object.getOwnPropertyDescriptors", "Object.getOwnPropertySymbols", "Number.isFinite",
                       "keys.length > 4097", "d.get || d.set", "65536 - text.length"):
            self.assertIn(marker, self.bootstrap)
        self.assertNotIn("JSValueCreateJSONString", self.core)
        self.assertIn("JSValueIsString", self.core)
        self.assertNotIn("toString()", self.core)
        self.assertEqual(self.core.count("encoded.length > APPluginJSONLimit"), 3)

    def test_budget_is_required_and_cumulative_across_c_api_reentry(self):
        for marker in ("JSContextGroupSetExecutionTimeLimit", "JSContextGroupClearExecutionTimeLimit",
                       "CLOCK_THREAD_CPUTIME_ID", "_cpuDeadline - cpu", "cpu >= _cpuDeadline",
                       "if (!BudgetAvailable() || !ThreadCPU())", "ap_armRemainingBudget"):
            self.assertIn(marker, self.core)
        invoke = self.core[self.core.index("- (id)ap_invoke:"):self.core.index("- (NSDictionary *)callTool:")]
        self.assertNotIn("ap_beginBudget", invoke)
        self.assertIn("[self ap_beginBudget]", self.core[self.core.index("- (NSDictionary *)runHook:"):])

    def test_revoke_is_atomic_and_stop_runs_no_untrusted_cleanup(self):
        self.assertIn("atomic_store(&_revoked, true)", self.core)
        self.assertIn("JSValueUnprotect", self.core)
        self.assertIn("JSGlobalContextRelease", self.core)
        self.assertIn("[_tools removeAllObjects]", self.core)
        self.assertIn("[_hooks removeAllObjects]", self.core)
        stop = self.core[self.core.index("- (void)revoke"):]
        self.assertNotIn("JSObjectCallAsFunction", stop)

    def test_hook_results_cannot_rewrite_approved_arguments_or_approve(self):
        hook = self.core[self.core.index("- (NSDictionary *)runHook:"):]
        self.assertIn('@[@"block", @"reason"]', hook)
        self.assertIn('@[@"prompt"]', hook)
        self.assertIn('@[@"note"]', hook)
        for forbidden in ('@"arguments"', '@"output"', '@"approvalID"', '@"ownerVerified"'):
            self.assertNotIn(forbidden, hook)
        self.assertIn('@"reviewDigest": _prepared.reviewDigest', hook)

    def test_two_production_entries_stay_separate_and_daemon_refuses_subroles(self):
        # 旧封闭宿主现为独立工具，不能再要求同Mach-O的新宿主进入旧运行时。
        # 保留并增强原安全要求：旧入口只调用闭合原生核心，新入口不能借旧授权降级。
        tool = read("PluginHost/APPluginHostToolMain.m")
        self.assertIn("int main(void)", tool)
        self.assertIn("return APPluginHostMain();", tool)
        for forbidden in ("PluginHostServer", "UIApplicationMain", "APPluginStore", "getenv(", "system("):
            self.assertNotIn(forbidden, tool)
        client = read("Apelin/Plugins/Host/APPluginHostClient.m")
        executable = client[client.index("static bool APPluginHostExecutablePath"):client.index("@implementation APPluginHostClient")]
        self.assertIn('stringByAppendingPathComponent:@"ApelinPluginHost"', executable)
        self.assertIn("realpath(host.fileSystemRepresentation, output)", executable)
        channel = read("Apelin/Plugins/Host/APPluginChannel.m")
        self.assertIn('ExecutableBasenameIs(p, "ApelinPluginHost")', channel)
        self.assertIn("left->executableInode != right->executableInode", channel)
        main = read("Apelin/main.swift")
        plugin = main[main.index("case .pluginHost:"):main.index("case .invalid:")]
        self.assertIn("PluginHostServer().runForever()", plugin)
        for forbidden in ("APPluginHostMain", "APPluginRuntime", "UIApplicationMain", "AppDelegate", "PluginSupervisor"):
            self.assertNotIn(forbidden, plugin)
        self.assertIn("exit(EX_USAGE)", main[main.index("case .invalid:"):])
        spawn = read("Apelind/Session/Plugin/PluginHostSupervisor.swift")
        self.assertIn('let args = [executable, "--plugin-host"]', spawn)
        self.assertIn("let identity = SpawnIdentity.mobile", spawn)
        peer = read("Apelind/PeerAuthenticator.swift")
        self.assertIn("process.identity.role == .application", peer)
        app = read("Apelin/Application/AppDelegate.swift")
        self.assertNotIn("APPluginRuntime", app)
        self.assertIn("PluginSupervisor.shared.startMonitoring()", app)
        self.assertNotIn("PluginSupervisor.shared.start(", app)

    def test_native_runner_uses_production_signing_missing_symbols_and_watchdog(self):
        runner = read("Scripts/test-plugin-runtime-core.sh")
        for marker in ("APPluginRuntime.m", "APPluginValidation.m", "runtime_dependencies.h", "for arch in arm64 arm64e",
                       "-Wall -Wextra -Werror", "ldid -STests/PetHUDLifecycle/Tool.entitlements", "--missing-budget",
                       'rm -rf -- "${work:?}"'):
            self.assertIn(marker, runner)
        self.assertIn("timeout=45", read("Tests/PluginRuntime/run_probe.py"))
        self.assertIn("Scripts/test-plugin-runtime-core.sh", read("Scripts/test-chat-transcript.sh"))
        self.assertNotIn("APPluginTestSymbol", self.core)

    def test_jsc_links_only_into_application_and_headers_not_resources(self):
        project = read("Apelin.xcodeproj/project.pbxproj")
        self.assertEqual(project.count("\t\t\t\t\tJavaScriptCore,"), 4)
        for path in ("APPluginRuntime.h", "APPluginInternal.h", "APPluginBootstrap.h"):
            self.assertIn("Plugins/Runtime/" + path, project)
        daemon = project[project.index("AA0000000000000000000071 /* Debug */ = {"):project.index("AA0000000000000000000112 /* Debug */ = {")]
        self.assertNotIn("JavaScriptCore,", daemon)

    def test_storage_preserves_prepared_manifest_and_never_calls_runtime(self):
        store = read("Apelin/Plugins/Storage/APPluginStore.m")
        self.assertIn("_manifestJSON = text.copy", self.validation)
        for marker in ("ap_manifestJSON", "ap_entrySource", "Fingerprint(files)", "O_NOFOLLOW", "O_NONBLOCK"):
            self.assertIn(marker, store)
        for forbidden in ("JSGlobalContextCreate", "activateEnabled:", "posix_spawn", "system(", "URLSession", "notify_post"):
            self.assertNotIn(forbidden, store)

    def test_storage_authorization_is_explicit_and_updates_are_disabled(self):
        store = read("Apelin/Plugins/Storage/APPluginStore.m")
        install = store[store.index("- (BOOL)installPreparedPlugin:"):store.index("- (BOOL)authorizeRecord:")]
        self.assertIn("enabled:NO", install)
        grant = store[store.index("- (BOOL)authorizeRecord:"):store.index("- (BOOL)disableRecord:")]
        for marker in ("ap_match:record", "isEqual:plugin.reviewDigest", "isEqual:plugin.requestedCapabilities", "enabled:YES"):
            self.assertIn(marker, grant)
        self.assertIn("CFBooleanGetTypeID()", store)
        self.assertIn("value.count != 6", store)
        self.assertIn('NSUUID.UUID.UUIDString', store)

    def test_storage_missing_or_bad_state_never_defaults_to_enabled(self):
        store = read("Apelin/Plugins/Storage/APPluginStore.m")
        for marker in ('@"authorization.json"', "ParseAuthorization", "if (!current.isEnabled)", "APPluginAuthorizationRequired",
                       "[folded countForObject:name.lowercaseString] == 1", "warnings:warnings"):
            self.assertIn(marker, store)
        header = read("Apelin/Plugins/Storage/APPluginStore.h")
        self.assertIn("不是密码学凭证", header)
        self.assertIn("须先撤销并停止", header)

    def test_storage_cleans_only_snapshotted_files_and_preserves_unknown_entries(self):
        store = read("Apelin/Plugins/Storage/APPluginStore.m")
        for marker in ("RENAME_SWAP", "RENAME_EXCL", "EqualRecord(record, displaced, YES)", "APPluginStoreUncertain",
                       "st.st_nlink != 1", "Named(fd, file, st, YES)", "AT_REMOVEDIR", "LOCK_EX | LOCK_NB"):
            self.assertIn(marker, store)
        for forbidden in ("removeItemAt", "enumeratorAt", "rm -", "APPluginTest"):
            self.assertNotIn(forbidden, store)
        self.assertIn("existing || failure", store)

    def test_storage_probe_is_foundation_only_and_in_concentrated_harness(self):
        runner = read("Scripts/test-plugin-store.sh")
        for marker in ("for arch in arm64 arm64e", "store_dependencies.h", "APPluginStore.m", "APPluginValidation.m",
                       "-Wall -Wextra -Werror", "ldid -STests/PetHUDLifecycle/Tool.entitlements", "StoreBridgeCheck.swift"):
            self.assertIn(marker, runner)
        self.assertNotIn("-framework JavaScriptCore", runner)
        self.assertNotIn("APPluginRuntime.m", runner)
        self.assertIn("timeout=45", read("Tests/PluginRuntime/run_store_probe.py"))
        self.assertIn("Scripts/test-plugin-store.sh", read("Scripts/test-chat-transcript.sh"))
        self.assertIn("Plugins/Storage/APPluginStore.h", read("Apelin.xcodeproj/project.pbxproj"))

    def test_host_authenticates_before_limits_and_before_receiving_source(self):
        host = read("Apelin/Plugins/Host/APPluginHostMain.m")
        main = host[host.index("int APPluginHostMain(void)"):]
        self.assertLess(main.index("APProcessPeerMatches(fd, &parent)"), main.index("APPluginApplyResourceLimits(&own)"))
        self.assertLess(main.index("APPluginApplyResourceLimits(&own)"), main.index("APPluginLoad, 2"))
        for marker in ("getppid()", "APPluginMainRole(&parent)", "APPluginChildRole(&own)", "APPluginMainExecutable(&parent)", "APPluginChildExecutable(&own)", "APPluginDistinctExecutables(&own, &parent)", "SO_TYPE"):
            self.assertIn(marker, main)
        for forbidden in ("UIApplicationMain", "ConsoleClient", "APPluginStore", "agentApprove", "ownerVerified", "URLSession", "sandbox_init", "sandbox_check"):
            self.assertNotIn(forbidden, main)

    def test_transport_authenticates_again_and_limits_header_before_allocation(self):
        channel = read("Apelin/Plugins/Host/APPluginChannel.m")
        receive = channel[channel.index("NSData *APPluginReceive"):channel.index("NSData *APPluginEncodeJSON")]
        self.assertLess(receive.index("Check(fd"), receive.index("Transfer(fd"))
        self.assertLess(receive.index("APPluginDecodeHeader"), receive.index("dataWithLength:length"))
        for marker in ("APProcessPeerMatches(fd, peer)", "CLOCK_MONOTONIC", '"APLG"', "Get32(p + 20)", "now < deadline", "poll(&p, 1, 20)"):
            self.assertIn(marker, channel)
        self.assertNotIn("socketpair(", read("Apelin/Plugins/Host/APPluginHostClient.m"))

    def test_child_resource_limits_are_explicit_and_not_claimed_as_sandbox(self):
        gate = read("Apelin/Plugins/Host/APPluginIsolation.m")
        self.assertIn("APPluginApplyResourceLimits", gate)
        for marker in ("APPluginChildRole(own)", "Limit(RLIMIT_CORE, 0)", "Limit(RLIMIT_FSIZE, 0)",
                       "Limit(RLIMIT_NOFILE, 64)", "Limit(RLIMIT_CPU, 8)"):
            self.assertIn(marker, gate)
        self.assertNotIn("sandbox_init", gate)
        self.assertNotIn("sandbox_check", gate)

    def test_client_source_and_result_are_bound_to_current_authorization(self):
        client = read("Apelin/Plugins/Host/APPluginHostClient.m")
        self.assertLess(client.index("authorizedPluginForRecord"), client.index("_pid = Spawn"))
        self.assertLess(client.index("validateRecord:_record"), client.index("APPluginLoad, 2"))
        request = client[client.index("- (NSString *)ap_request:"):client.index("- (NSString *)callTool:")]
        self.assertLess(request.index("validateRecord:_record"), request.index("APPluginSend"))
        self.assertGreater(request.rindex("validateRecord:_record"), request.index("[self ap_receive:"))
        self.assertLess(request.index("APPluginText(payload"), request.index("APPluginEncodeJSON"))
        for marker in ("peer.pid == _pid", "APPluginChildRole(&peer)", "APPluginChildExecutableMatches(&peer, hostCanonical)", "record.authorizationRevision"):
            self.assertIn(marker, client)

    def test_spawning_is_fixed_and_termination_keeps_unknown_owned_child(self):
        client = read("Apelin/Plugins/Host/APPluginHostClient.m")
        for marker in ('"--plugin-host"', "POSIX_SPAWN_CLOEXEC_DEFAULT", "posix_spawn_file_actions_adddup2", "O_NOFOLLOW",
                       "AT_SYMLINK_NOFOLLOW", "SameNode(named, value->socketStat)", "_owner != getpid()", "WNOHANG", "errno == ECHILD"):
            self.assertIn(marker, client)
        stop = client[client.index("- (BOOL)ap_stop"):client.index("- (BOOL)start:")]
        self.assertLess(stop.index("waitpid("), stop.index("kill("))
        self.assertIn("if (result < 0) return NO", stop)
        self.assertIn("kill(_pid, SIGKILL)", stop)
        for forbidden in ("killall", "system(", "popen(", "getenv(", "setuid(", "setgid("):
            self.assertNotIn(forbidden, client)

    def test_parent_samples_resource_evidence_and_never_guesses_success(self):
        client = read("Apelin/Plugins/Host/APPluginHostClient.m")
        for marker in ("proc_pid_rusage", "RUSAGE_INFO_V2", "ri_phys_footprint", "256ull * 1024 * 1024",
                       "APPluginHostResourceLimit", "atomic_store(&_revoked, true)",
                       "_started + 4000000000ull", "allowance = 12000000000ull", "MIN(deadline, APPluginMonotonicNS() + allowance)",
                       "NSEC_PER_SEC && cpu - _usageCPU > NSEC_PER_SEC"):
            self.assertIn(marker, client)
        self.assertNotIn("30000000000ull", client)
        self.assertIn("采样监督不是 JS 堆硬上限", client)
        self.assertIn("没有在主应用中执行", client)

    def test_supervisor_uses_generations_cancellation_and_no_automatic_restart(self):
        supervisor = read("Apelin/Service/PluginSupervisor.swift")
        for marker in ("entry.ticket", "== ticket", "case starting, running, stopping, failed", "onCancel:", "client.revoke()",
                       "entries.count < 4", "recent.count < 3", "now - $0 >= 5", "attempts.count < 128", "validateRunning()", "stopNative"):
            self.assertIn(marker, supervisor)
        monitoring = supervisor[supervisor.index("func startMonitoring()"):supervisor.index("func start(_ record:")]
        self.assertNotIn("readListing", monitoring)
        self.assertNotIn("client.start()", monitoring)
        self.assertNotIn("APPluginRuntime", supervisor)
        for forbidden in ("BKSProcessAssertion", "ForegroundBackground", "ChatWidgetPublisher", "agentApprove", "ownerVerified", "LPSaveEnabled"):
            self.assertNotIn(forbidden, supervisor)

    def test_independent_host_has_closed_sources_copy_phase_and_minimal_signing(self):
        import plistlib
        import re
        project = read("Apelin.xcodeproj/project.pbxproj")
        def obj(identifier):
            match = re.search(r"\n\t\t" + identifier + r" /\*[^\n]*\*/ = \{\n(.*?)\n\t\t\};", project, re.S)
            self.assertIsNotNone(match, identifier)
            return match.group(1)
        target = obj("B30000000000000000000010")
        self.assertIn('productType = "com.apple.product-type.tool"', target)
        self.assertNotIn("fileSystemSynchronizedGroups", target)
        for config in ("B30000000000000000000021", "B30000000000000000000022"):
            settings = obj(config)
            for marker in ("CLANG_ENABLE_OBJC_ARC = YES", "CLANG_ENABLE_MODULES = YES", "JavaScriptCore,", "Packaging/ApelinPluginHost.entitlements"):
                self.assertIn(marker, settings)
        sources = obj("B30000000000000000000012")
        self.assertEqual(len(re.findall(r" in Sources \*/", sources)), 8)
        self.assertNotIn("APPluginStore.m", sources)
        self.assertIn("B30000000000000000000014", obj("AA0000000000000000000030"))
        self.assertIn('dstPath = ""', obj("B30000000000000000000011"))
        self.assertIn("dstSubfolderSpec = 1", obj("B30000000000000000000011"))
        entitlements = plistlib.loads((ROOT / "Packaging/ApelinPluginHost.entitlements").read_bytes())
        self.assertEqual(entitlements, {"platform-application": True})
        package = read("Scripts/package-deb.sh")
        for marker in ('ldid -S"$plugin_host_entitlements"', 'ldid -e "$installed_app/$plugin_host_executable"', 'require_absent "$plugin_host_signed_entitlements"'):
            self.assertIn(marker, package)
        runner = read("Scripts/test-plugin-host.sh")
        self.assertIn("PluginHost/APPluginHostToolMain.m", runner)
        self.assertIn("host-entitlements.plist", runner)

    def test_host_probes_sign_every_binary_and_explicitly_limit_resources(self):
        runner = read("Scripts/test-plugin-host.sh")
        for marker in ("for arch in arm64 arm64e", "-production.o", "host_dependencies.h", "isolation_dependencies.h", "-Wall -Wextra -Werror",
                       "ldid -SPackaging/ApelinPluginHost.entitlements", "ldid -STests/PetHUDLifecycle/Tool.entitlements", "HostBridgeCheck.swift", 'rm -rf -- "${work:?}"'):
            self.assertIn(marker, runner)
        self.assertIn("timeout=45", read("Tests/PluginRuntime/run_host_probe.py"))
        for marker in ("hostMetadataFault", "mutationApplied", "错误对端未消费任何原始字节", "waitFailure"):
            self.assertIn(marker, read("Tests/PluginRuntime/host_core.m"))
        self.assertIn("APPluginApplyResourceLimits", read("Apelin/Plugins/Host/APPluginIsolation.m"))
        for path in (ROOT / "Apelin/Plugins/Host").glob("*.m"):
            self.assertNotIn("APPluginTest", path.read_text())
            self.assertNotIn("XYZL_PLUGIN_TEST_MODE", path.read_text())
        self.assertIn("Scripts/test-plugin-host.sh", read("Scripts/test-chat-transcript.sh"))


class PluginHTMLPanelBoundary(unittest.TestCase):
    def test_panel_handler_is_plugin_owned_synchronous_bounded_json(self):
        runtime = read("Apelin/Plugins/Runtime/APPluginRuntime.m")
        bootstrap = read("Apelin/Plugins/Runtime/APPluginBootstrap.h")
        host = read("Apelin/Plugins/Host/APPluginHostMain.m")
        client = read("Apelin/Plugins/Host/APPluginHostClient.m")
        for marker in ("_uiMessageHandler", "ap_registerPanelMessage", "_registering", "runUIPanelMessage",
                       "invokePanelMessage", "APPluginParseJSON(payload, error)", "APPluginJSONLimit"):
            self.assertIn(marker, runtime)
        for marker in ("onMessage:function", "registerPanelMessage(handler)", "invokePanelMessage:function"):
            self.assertIn(marker, bootstrap)
        self.assertIn('"uiMessage"', host)
        self.assertIn('APPluginOnlyKeys(value, @[@"pluginID", @"reviewDigest", @"result"])', client)
        self.assertIn("invokeUIPanelMessage", read("Apelin/Service/PluginSupervisor.swift"))

    def test_html_resources_are_memory_only_and_external_access_is_blocked(self):
        panel = read("Apelin/Interface/Plugins/PluginWebPanelController.swift")
        store = read("Apelin/Plugins/Storage/APPluginStore.m")
        supervisor = read("Apelin/Service/PluginSupervisor.swift")
        for marker in ("WKURLSchemeHandler", "apelin-plugin", "panel.files[", "percentEncodedPath",
                       "Content-Security-Policy", "connect-src 'none'", "^https?://", "WKScriptMessageHandlerWithReply",
                       "isMainFrame", "securityOrigin", "decisionHandler(.cancel)", "private var networkBlocker",
                       "networkBlocker = ruleList", "else if let networkBlocker", "webView?.stopLoading()",
                       "removeScriptMessageHandler", "panelMessageBusy", "configuration.websiteDataStore = .nonPersistent()",
                       "guard let securedBody = Self.withContentPolicy(data)",
                       "private static func withContentPolicy(_ data: Data) -> Data?",
                       "guard let html = String(data: data, encoding: .utf8) else { return nil }"):
            self.assertIn(marker, panel)
        for forbidden in ("loadFileURL", "URLSession", "Data(contentsOf:", "file://", "NSFileManager", "allowFileAccessFromFileURLs = true"):
            self.assertNotIn(forbidden, panel)
        self.assertIn("panelFilesForRecord", store)
        self.assertIn("authorizedPluginForRecord:record", store)
        self.assertIn("panel.binding == binding", supervisor)
        self.assertIn("host.store.panelFiles(for: record.native)", supervisor)


class PluginManagementBoundary(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.native = read("Apelin/Plugins/Management/APPluginManagement.m")
        cls.service = read("Apelin/Service/PluginManagementService.swift")
        cls.supervisor = read("Apelin/Service/PluginSupervisor.swift")
        cls.listing = read("Apelin/Interface/Settings/Plugins/PluginManagerController.swift")
        cls.detail = read("Apelin/Interface/Settings/Plugins/PluginDetailController.swift")
        cls.review = read("Apelin/Interface/Settings/Plugins/PluginReviewController.swift")

    def test_coordinated_import_freezes_bytes_and_does_not_pass_url_to_review(self):
        prepare = self.listing[self.listing.index("private func prepareDirectory"):]
        for marker in ("SecurityScopedFileReader.coordinateRead(at: url)", "PreparedPluginImport.read(local)",
                       "PluginManagementService.reviewImport(prepared)", "PluginReviewController(review: review)",
                       "forOpeningContentTypes: [.folder, .zip]", "asCopy: false", "urls.count == 1"):
            self.assertIn(marker, self.listing)
        self.assertLess(prepare.index("coordinateRead"), prepare.index("reviewImport(prepared)"))
        prepared = self.service[self.service.index("struct PreparedPluginImport"):self.service.index("struct PluginCatalog")]
        self.assertIn("fileprivate let native: APPreparedPlugin", prepared)
        for forbidden in ("let url:", "let path:", "startAccessingSecurityScopedResource", "contentsOf"):
            self.assertNotIn(forbidden, prepared)
        for forbidden in ("let url:", "URL(", "coordinatedURL"):
            self.assertNotIn(forbidden, self.review)

    def test_native_review_is_owned_consumed_before_writes_and_never_executes(self):
        commit = self.native[self.native.index("- (APPluginManagementOutcome *)commitReview:"):]
        for marker in ("review.owner != self", "review.consumed", "review.consumed = YES", "@synchronized (self)"):
            self.assertIn(marker, commit)
        self.assertLess(commit.index("review.consumed = YES"), commit.index("switch (review.action)"))
        header = read("Apelin/Plugins/Management/APPluginManagement.h")
        for marker in ("readonly", "objc_subclassing_restricted", "NS_SWIFT_NAME(commit(_:))", "直到写后回读结束"):
            self.assertIn(marker, header)
        for forbidden in ("APPluginRuntime", "JSGlobalContext", "posix_spawn", "system(", "URLSession", "notify_post"):
            self.assertNotIn(forbidden, self.native)

    def test_commit_reads_back_identity_digest_capabilities_and_new_revision(self):
        commit = self.native[self.native.index("- (APPluginManagementOutcome *)commitReview:"):]
        for marker in ("snapshotForIdentifier:review.identifier", "current.isEnabled != enabled",
                       "current.identifier isEqual:review.identifier", "current.reviewDigest isEqual:review.reviewDigest",
                       "current.requestedCapabilities isEqual:review.requestedCapabilities",
                       "current.authorizationRevision isEqual:review.previousRecord.authorizationRevision",
                       "validateRecord:current", "if (current || failure)", "APPluginManagementUncertain"):
            self.assertIn(marker, commit)
        self.assertLess(commit.index("if (!success) return nil"), commit.index("snapshotForIdentifier:review.identifier"))
        self.assertIn("review.action == APPluginManagementActionAuthorize", commit)

    def test_maintenance_lease_precedes_stop_and_covers_commit_readback(self):
        transaction = self.supervisor[self.supervisor.index("func withStoppedPlugin<"):self.supervisor.index("func stop(_ identifier:")]
        for marker in ("maintenance.begin(identifier)", "defer { maintenance.finish(identifier, ticket: ticket) }",
                       "try await stop(identifier)", "try Task.checkCancellation()", "return try await mutation()"):
            self.assertIn(marker, transaction)
        self.assertLess(transaction.index("maintenance.begin(identifier)"), transaction.index("try await stop(identifier)"))
        self.assertLess(transaction.index("try await stop(identifier)"), transaction.rindex("try Task.checkCancellation()"))
        self.assertLess(transaction.rindex("try Task.checkCancellation()"), transaction.index("return try await mutation()"))
        native_stop = self.supervisor[self.supervisor.index("private func stopNative"):self.supervisor.index("private func retire")]
        self.assertNotIn("Task.checkCancellation", native_stop)
        self.assertNotIn("onCancel", native_stop)

    def test_start_dispatch_and_late_results_all_respect_maintenance(self):
        start = self.supervisor[self.supervisor.index("func start(_ record:"):self.supervisor.index("func callTool(")]
        request = self.supervisor[self.supervisor.index("private func request("):self.supervisor.index("func withStoppedPlugin<")]
        for body in (start, request):
            self.assertGreaterEqual(body.count("!maintenance.contains(identifier)"), 2)
            self.assertIn("entries[identifier]?.ticket ==", body)
            self.assertIn("!Task.isCancelled", body)
        ledger = read("Apelin/Plugins/Management/PluginMaintenanceLedger.swift")
        for marker in ("leases.count < 64", "leases[identifier] == ticket", "leases[identifier] == nil", "let ticket = UUID()"):
            self.assertIn(marker, ledger)

    def test_file_queue_finishes_before_cancellation_can_release_lease(self):
        commit = self.service[self.service.index("static func commit("):]
        self.assertLess(commit.index("PluginSupervisor.shared.withStoppedPlugin"), commit.index("review.session.commit(review.native)"))
        self.assertIn("try await perform", commit)
        perform = self.service[self.service.index("private static func perform"):self.service.index("static func listing")]
        self.assertEqual(perform.count("Task.checkCancellation()"), 1)
        self.assertLess(perform.index("Task.checkCancellation()"), perform.index("io.async"))
        self.assertIn("continuation.resume(returning: try autoreleasepool(invoking: work))", perform)
        for forbidden in ("onCancel", "Task.detached", "CancellationError", "client.start()"):
            self.assertNotIn(forbidden, perform + commit)
        review_model = self.service[self.service.index("struct PluginManagementReview"):self.service.index("enum PluginManagementService")]
        self.assertIn("fileprivate let session: APPluginManagementSession", review_model)
        self.assertIn("fileprivate let native: APPluginManagementReview", review_model)

    def test_settings_entry_is_independent_and_import_authorization_start_are_separate(self):
        settings = read("Apelin/Interface/Settings/SettingsViewController.swift")
        self.assertIn("case .weChat: page = ChannelController()", settings)
        self.assertIn("case .jsPlugins: page = PluginManagerController()", settings)
        presentation = read("Apelin/Interface/Settings/Plugins/PluginManagementPresentation.swift")
        for marker in ("导入与更新不会授权或启动", "保存授权也不会启动", "ZIP32", "生产工具和钩子始终逐次走原会话审批"):
            self.assertIn(marker, presentation)
        self.assertIn("confirmStart(openPanelAfterStart: true)", self.detail)
        self.assertIn("UIAlertController(title: \"启动本轮独立宿主？\"", self.detail)
        commit = self.service[self.service.index("static func commit("):self.service.index("struct PluginExportArtifact")]
        self.assertNotIn("PluginSupervisor.shared.start", commit + self.review)
        self.assertIn("PluginSupervisor.shared.start(record)", self.listing)
        for forbidden in ("agentApprove", "ownerVerified", "agentAnswer", "agentStop", "BKSProcessAssertion", "ChatWidgetPublisher", "LPSaveEnabled"):
            self.assertNotIn(forbidden, self.service + self.listing + self.detail + self.review)

    def test_full_review_one_attempt_and_failed_listing_never_uses_stale_authority(self):
        for marker in ("review.digest", "review.capabilities.count", "review.capabilities[indexPath.row]", "attempted = true", "!busy && !attempted"):
            self.assertIn(marker, self.review)
        self.assertLess(self.review.index("attempted = true"), self.review.index("PluginManagementService.commit(pending)"))
        for forbidden in (".prefix(", ".suffix(", "Task.checkCancellation()"):
            self.assertNotIn(forbidden, self.review)
        for marker in ("content.textProperties.numberOfLines = 0", "content.secondaryTextProperties.numberOfLines = 0",
                       "cell.isAccessibilityElement = true", "cell.accessibilityValue = detail"):
            self.assertIn(marker, read("Apelin/Interface/Settings/Plugins/PluginManagementPresentation.swift"))
        self.assertIn("current = false", self.listing)
        self.assertIn("!busy && current", self.listing)
        self.assertIn("current = false", self.detail)
        self.assertIn("case .settings: return editor.cell(at: indexPath.row, enabled: current && !busy)", self.detail)
        self.assertIn("toggle.isEnabled = current && record.enabled && !busy && !editor.busy", self.detail)
        self.assertIn("cell.isUserInteractionEnabled = enabled && !busy && !editor.busy", self.detail)
        self.assertIn("guard current else { return }", self.detail)

    def test_management_runner_and_races_are_in_concentrated_harness(self):
        runner = read("Scripts/test-plugin-management.sh")
        for marker in ("for arch in arm64 arm64e", "management-production.o", "management_dependencies.h", "-Wall -Wextra -Werror",
                       "ldid -STests/PetHUDLifecycle/Tool.entitlements", "ManagementBridgeCheck.swift", "-swift-version 6",
                       "PluginMaintenanceLedger.swift", "PluginMaintenanceCheck.swift", "ldid -S", "run_maintenance_probe.py"):
            self.assertIn(marker, runner)
        self.assertNotIn("-framework JavaScriptCore", runner)
        self.assertNotIn("APPluginHostClient.m", runner)
        self.assertIn("Scripts/test-plugin-management.sh", read("Scripts/test-chat-transcript.sh"))
        self.assertIn("timeout=45", read("Tests/PluginRuntime/run_maintenance_probe.py"))
        native_tests = read("Tests/PluginRuntime/management_core.m")
        for marker in ("ConcurrentReplay(Child(work", "CompetingReviews(Child(work", "同 ID 同字节重新导入", "snapshotFailure", "mutateSnapshot"):
            self.assertIn(marker, native_tests)
        races = read("Tests/PluginRuntime/PluginMaintenanceCheck.swift")
        for marker in ("PluginMaintenanceLedger()", "await stop.waitForArrival()", "await write.waitForArrival()",
                       "await read.waitForArrival()", "transaction.cancel()", "withCheckedContinuation", "不代表生产监督器"):
            self.assertIn(marker, races)
        self.assertNotIn("Task.sleep", races)
        self.assertIn("Plugins/Management/APPluginManagement.h", read("Apelin.xcodeproj/project.pbxproj"))
        self.assertIn("APPluginManagement.h", read("Apelin/PetHUD/ApelinPetHUD-Bridging-Header.h"))


if __name__ == "__main__":
    unittest.main()
