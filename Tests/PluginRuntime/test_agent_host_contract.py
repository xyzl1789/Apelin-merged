#!/usr/bin/env python3
"""新 JS 宿主接线的源码契约，不等同 Swift 类型检查、JS 执行或整机验收。"""
from pathlib import Path
import json
import unittest

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text(encoding="utf-8")


class AgentHostContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.adapter = read("Apelin/Plugins/Runtime/PluginAgentHostAdapter.swift")
        cls.wire = read("Packages/ApelinKit/Sources/ApelinProtocol/Operations/PluginAgentHost.swift")
        cls.client = read("Apelin/Plugins/Runtime/PluginHostClient.swift")
        cls.server = read("Apelin/Plugins/Runtime/PluginHostServer.swift")
        cls.context = read("Apelin/Plugins/Runtime/PluginJSContext.swift")
        cls.engine = read("Apelin/Plugins/Runtime/PluginRuntimeEngine.swift")

    def test_new_content_identity_cannot_be_mistaken_for_legacy_grant(self):
        for marker in ("contentDigest", "instanceID", "PluginManifest.isValidID", "contentDigest.utf8.count == 64"):
            self.assertIn(marker, self.wire)
        for forbidden in ("APPluginStore(", "authorization.json", "setNativeGranted(", "setNativeMasterEnabled(", "reviewDigest:"):
            self.assertNotIn(forbidden, self.adapter)
        self.assertIn('directoryName = "JSPlugins"', read("Packages/ApelinKit/Sources/ApelinProtocol/Operations/Plugins.swift"))

    def test_catalog_only_exposes_existing_standalone_contexts(self):
        block = self.adapter.split("static func catalog(")[1].split("static func dispatch(")[0]
        self.assertIn("engine.isStandaloneHost", block)
        self.assertIn("engine.agentHostContexts()", block)
        for forbidden in ("startIfNeeded(", "ensureHostStarted(", "reload(", "PluginSupervisor"):
            self.assertNotIn(forbidden, block)
        self.assertIn("state == .running", self.context.split("func agentHostCatalog(")[1].split("func dispatchAgentHost(")[0])

    def test_each_plugin_catalog_is_independently_checked(self):
        block = self.adapter.split("static func catalog(")[1].split("static func dispatch(")[0]
        self.assertIn("do {", block)
        self.assertIn("} catch {", block)
        self.assertGreaterEqual(block.count("try validate(context"), 2)

    def test_dispatch_is_by_exact_plugin_and_context_not_first_matching_tool(self):
        dispatch = self.adapter.split("static func dispatch(")[1]
        self.assertIn("$0.pluginID == request.binding.pluginID", dispatch)
        self.assertIn("$0 === context", dispatch)
        self.assertIn("current == binding", dispatch)
        self.assertIn("context.agentHostIdentity.matches(binding)", dispatch)
        self.assertNotIn("hasTool(named:", dispatch)
        for marker in ("tools[request.member]", "hooks[event]", "petActions[request.member]"):
            self.assertIn(marker, self.context)

    def test_code_and_configuration_are_rechecked_before_and_after_execution(self):
        for marker in ("record.enabled", "record.manifest == captured.manifest", "record.config == captured.config",
                       "PluginAgentHostContent.digest(record) == binding.contentDigest"):
            self.assertIn(marker, self.adapter)
        dispatch = self.adapter.split("static func dispatch(")[1]
        self.assertGreaterEqual(dispatch.count("try check()"), 2)
        self.assertIn("validate: check", dispatch)
        bridge = self.context.split("private func invokeAsyncJS(")[1].split("private func completePendingOnQueue(")[0]
        self.assertGreaterEqual(bridge.count("try validation?()"), 3)
        self.assertLess(bridge.index("try validation?()"), bridge.index("start(ctx, callbackID)"))

    def test_deactivation_and_configuration_invalidate_before_async_work(self):
        stop = self.context.split("func deactivate()")[1].split("func updateConfig(")[0]
        self.assertLess(stop.index("agentHostIdentity.retire()"), stop.index("queue.sync"))
        config = self.context.split("func updateConfig(")[1].split("func summary()")[0]
        self.assertLess(config.index("agentHostIdentity.invalidate()"), config.index("queue.async"))
        self.assertLess(config.index("configCache = config"), config.index("agentHostIdentity.applyConfiguration(config)"))
        self.assertIn("!existing.agentHostIdentity.configurationMatches(record.config)", self.engine)

    def test_dynamic_registration_rotates_member_ticket(self):
        self.assertEqual(self.context.count("self.agentHostIdentity.rotateMembers()"), 3)
        rotate = self.adapter.split("func rotateMembers()")[1].split("func retire()")[0]
        self.assertIn("instanceID: UUID()", rotate)
        self.assertIn("contentDigest: old.contentDigest", rotate)

    def test_no_fallback_retry_or_implicit_restart_for_agent_rpc(self):
        agent = self.client.split("func agentHostCatalog()")[1].split("func currentMode()")[0]
        for forbidden in ("PluginRuntimeEngine", "ensureHostStarted", "reload(", "for _", "while "):
            self.assertNotIn(forbidden, agent)
        self.assertEqual(agent.count("PluginAgentHostRPC.dispatch"), 1)
        self.assertIn("response.validate(for: invocation", agent)
        self.assertIn("guard resp.id == req.id", self.client)

    def test_cancellation_has_tombstones_and_does_not_free_seen_ids(self):
        ledger = self.adapter.split("final class PluginAgentHostCallLedger")[1].split("enum PluginAgentHostAdapter")[0]
        for marker in ("seen.count < 4096", "active.count < 16", "seen.insert(id).inserted", "token.cancel()", "seen.insert(id)"):
            self.assertIn(marker, ledger)
        self.assertNotIn("seen.remove", ledger)
        self.assertNotIn("seen = []", ledger)
        self.assertIn("PluginAgentHostRPC.cancel", self.client)
        self.assertIn("try engine.agentHostCallLedger.cancel(invocationID)", self.server)

    def test_original_deadline_is_preserved_through_queued_js_and_reply(self):
        for marker in ("expiresUptime > now", "expiresUptime <= now + 8", "64 * 1024"):
            self.assertIn(marker, self.wire)
        self.assertIn("systemUptime < request.expiresUptime", self.adapter)
        self.assertIn("request.expiresUptime - ProcessInfo.processInfo.systemUptime", self.context)
        self.assertIn("try response.validate(for: request", self.adapter)

    def test_digest_is_path_independent_bounded_streaming_and_link_safe(self):
        for marker in ("realpath(", "rootPath == String(cString: parent)", "O_NOFOLLOW", "AT_SYMLINK_NOFOLLOW",
                       "maximumBytes = 16 * 1024 * 1024", "maximumEntries = 2048", "read(child,", "sameFile(opened, after)"):
            self.assertIn(marker, self.adapter)
        self.assertNotIn("hash.update(data: Data(rootPath", self.adapter)
        self.assertIn('".storage.json", ".plugin.log"', self.adapter)
        self.assertIn("encoder.encode(record.config)", self.adapter)

    def test_full_outcomes_are_not_silently_dropped_at_rpc_boundary(self):
        for marker in ("PluginToolCallOutcome?", "PluginHookOutcome?", "petText: String?"):
            self.assertIn(marker, self.wire)
        block = self.context.split("func dispatchAgentHost(")[1].split("// MARK: - Async JS Bridge")[0]
        for marker in ("aggregate.modifiedArguments", "aggregate.modifiedOutput", "aggregate.promptSections", "aggregate.card", "parseToolOutcome(raw)"):
            self.assertIn(marker, block)
        self.assertNotIn("catch {", block)
        self.assertIn("try Task.checkCancellation()", block)

    def test_both_rpc_ends_have_typed_catalog_dispatch_and_cancel(self):
        for method in ("catalog", "dispatch", "cancel"):
            self.assertIn("PluginAgentHostRPC." + method, self.server)
            self.assertIn("PluginAgentHostRPC." + method, self.client)
        self.assertIn("decode(PluginAgentHostDispatchRequest.self", self.server)
        self.assertIn("PluginAgentHostDispatchResponse", self.client)

    def test_loaded_code_cannot_be_rebound_to_new_disk_code_by_configuration(self):
        identity = self.adapter.split("final class PluginAgentHostIdentity")[1].split("enum PluginAgentHostContent")[0]
        self.assertIn("private let loadedContentDigest: String?", identity)
        config = identity.split("func applyConfiguration(")[1].split("func rotateMembers(")[0]
        self.assertNotIn("sourceDigest(record)", config)
        self.assertIn("loadedContentDigest: loadedContentDigest", config)
        self.assertIn("guard depth <= 16", self.adapter)

    def test_agent_rpc_authenticates_kernel_peer_not_only_uid(self):
        peer = self.adapter.split("enum PluginAgentHostPeer")[1].split("enum PluginAgentHostAdapter")[0]
        for marker in ("AppProcessKernelSnapshot.peer(on: fd)", "peer.identity.role == remoteRole", "own.identity.role == localRole",
                       "peer.isMobile", "peer.isTrustedApplicationExecutable(own.executable)", "peer.stillOwnsPeer(on: fd)"):
            self.assertIn(marker, peer)
        server = self.server.split("private func handleConnection(")[1].split("private static func dispatch(")[0]
        self.assertLess(server.index("Self.readFrame(fd: fd)"), server.index("let applicationPeer ="))
        self.assertIn("let requiresPeerAuthentication = PluginAgentHostRPC.contains(req.method)", server)
        self.assertIn("applicationPeer?.stillOwnsPeer(on: fd) == true", server)
        self.assertIn("if let applicationPeer, !applicationPeer.stillOwnsPeer(on: fd)", server)
        self.assertIn("if PluginAgentHostRPC.contains(method)", self.client)
        self.assertIn("PluginAgentHostPeer.host(on: fd)", self.client)
        self.assertIn("peer.stillOwnsPeer(on: fd)", self.client)
        self.assertIn("hostPeer.stillOwnsPeer(on: fd)", self.client)
        self.assertIn("SO_NOSIGPIPE", self.client)

    def test_application_bridge_keeps_new_sources_separate(self):
        bridge = read("Apelin/Service/PluginAgentBridge.swift")
        offer = read("Apelin/Service/PluginAgentHostOffer.swift")
        client = read("Apelin/Plugins/Runtime/PluginHostClient.swift")
        server = read("Apelin/Plugins/Runtime/PluginHostServer.swift")
        engine = read("Apelin/Plugins/Runtime/PluginRuntimeEngine.swift")
        swizzle = read("Apelin/Plugins/Native/PluginNativeSwizzle.swift")
        for name in ("PluginHostClient", "PluginHostServer", "PluginNativeExecutor", "PluginNativeSwizzle"):
            self.assertIn(name, bridge + offer + client + server + engine + swizzle)
        self.assertNotIn("PluginSupervisor", bridge)

    def test_relay_liveness_revokes_inflight_execution_without_reapproval(self):
        bridge = read("Apelin/Service/PluginAgentBridge.swift")
        relay = read("Apelind/Session/Agent/AgentPluginRelay.swift")
        wire = read("Packages/ApelinKit/Sources/ApelinProtocol/Operations/AgentPlugins.swift")
        self.assertIn("public let liveClaimIDs: [UUID]?", wire)
        self.assertIn("item.result == nil, now() < item.deadline, !blockedSessions.contains", relay)
        self.assertIn("liveClaimIDs: liveClaimIDs", relay)
        self.assertIn("if !liveClaims.contains(id) { jobs[id]?.cancel() }", bridge)
        self.assertIn("liveClaims?.contains(claim.claimID) == true", bridge)
        self.assertIn("for task in jobs.values { task.cancel() }", bridge)
        self.assertIn("seenClaims.insert(claim.claimID).inserted", bridge)
        self.assertNotIn("seenClaims.remove", bridge)
        self.assertNotIn("agentApprove", bridge)

    def test_offer_preserves_input_and_upstream_without_adding_authority(self):
        offer = read("Apelin/Service/PluginAgentHostOffer.swift")
        for marker in ('source: .jsHost', '"input": tool.parameters', '"isReadOnly": .bool(false)',
                       'Set(fields.keys) == ["input"]', '"upstream": try JSONCoding.decode',
                       "instance.contains(invocation)", "_ = try invocation.result(text)"):
            self.assertIn(marker, offer)
        self.assertNotIn("sessionID:", offer)
        self.assertNotIn("PluginSupervisor", offer)
        self.assertNotIn("NativeExecutor", offer)
        runner = read("Packages/ApelinAgent/Sources/ApelinAgent/Tools/ToolRunner+Plugins.swift")
        self.assertIn("invocation.binding.source == .jsHost", runner)
        self.assertIn("可能使用插件自身已有能力", runner)
        harness = read("Scripts/test-chat-transcript.sh")
        self.assertIn("AgentHostOfferCheck.swift", harness)
        self.assertIn("PluginAgentHostOffer.swift", harness)

    def test_plugin_creator_prompt_uses_apelin_skill_and_catalog_has_all_languages(self):
        controller = read("Apelin/Interface/Settings/Plugins/PluginsController.swift")
        self.assertIn("Please help me create a new Apelin JS plugin using the apelin-create-plugin skill.", controller)
        self.assertNotIn("luros-create-plugin", controller)
        self.assertNotIn("Luros JS plugin", controller)
        catalog = json.loads(read("Apelin/Resources/Localizable.xcstrings"))["strings"]
        key = "Please help me create a new Apelin JS plugin using the apelin-create-plugin skill. Ask me what capability I want it to add, then write manifest.json, backend.js, and optional ui/index.html, enable it, reload it, and verify its logs."
        self.assertIn(key, catalog)
        for language in ("ar", "de", "en", "es", "fr", "it", "ja", "ko", "pt-BR", "ru", "vi", "zh-Hans", "zh-Hant"):
            unit = catalog[key]["localizations"][language]["stringUnit"]
            self.assertEqual(unit["state"], "translated")
            self.assertIn("apelin-create-plugin", unit["value"])
            self.assertIn("Apelin", unit["value"])
        self.assertEqual(catalog[key]["localizations"]["zh-Hans"]["stringUnit"]["value"],
                         "请使用 apelin-create-plugin 技能帮我创建一个新的 Apelin JS 插件。先询问我想添加什么功能，然后编写 manifest.json、backend.js 与可选的 ui/index.html，启用、热重载并检查其运行日志。")
        skill = read("Packages/ApelinAgent/Sources/ApelinAgent/Skills/BuiltIn/CreatePlugin.swift")
        self.assertNotIn("luros-create-plugin", skill)
        self.assertIn('name: "apelin-create-plugin"', skill)
        legacy = read("Packages/ApelinAgent/Sources/ApelinAgent/Skills/BuiltInSkills.swift")
        self.assertIn('"luros-create-plugin": "apelin-create-plugin"', legacy)

        store = read("Apelin/Plugins/Runtime/PluginStore.swift")
        ui = read("Apelin/Interface/Settings/Plugins/PluginsController.swift")
        for marker in ("ApelinProtocol.PluginCatalogSource", "ApelinProtocol.PluginCatalogEntry"):
            self.assertIn(marker, store)
            self.assertIn(marker, ui)
        self.assertIn("ApelinProtocol.PluginSettingDescriptor", ui)
        header = read("Apelin/Application/Apelin-Bridging-Header.h")
        self.assertIn("PluginNativeExceptionGuard.h", header)
        self.assertIn("APPluginTableFooter.h", header)
        for name in ("APPluginHost.h", "APPluginManagement.h", "APPluginNativePermissions.h", "APPluginNativeSession.h"):
            self.assertNotIn(name, header)

    def test_executed_entry_comes_from_the_same_bytes_as_content_digest(self):
        self.assertIn("let captured = try? PluginAgentHostContent.capture(record)", self.adapter)
        self.assertIn("self.entrySource = captured?.entrySource", self.adapter)
        self.assertIn("entryBytes?.append(chunk)", self.adapter)
        self.assertIn("hash.update(data: chunk)", self.adapter)
        activate = self.context.split("func activate()")[1].split("func deactivate()")[0]
        self.assertIn("let source = agentHostIdentity.entrySource", activate)
        self.assertNotIn("String(contentsOfFile: mainReal", activate)

    def test_state_observer_cannot_self_trigger_an_unbounded_sync_loop(self):
        block = self.engine.split("func syncWithDisk()")[1].split("func reloadAll()")[0]
        self.assertNotIn("notify_post(PluginPaths.changedNotification)", block)
        self.assertIn("publishUISlotsSnapshot()", block)
        self.assertIn("publishPetBridgeSnapshot()", block)

    def test_reverse_executor_cannot_be_replaced_by_other_same_uid_process(self):
        reverse = read("Apelin/Plugins/Runtime/PluginAppExecutorClient.swift")
        handler = self.server.split('private func handleConnection(', 1)[1].split('private static func dispatch(', 1)[0]
        register = handler.index('if req.method == PluginNativeRPC.registerAppExecutor')
        self.assertLess(handler.index('decode(PluginRPCRequest.self'), handler.index('let applicationPeer ='))
        self.assertLess(handler.index('applicationPeer?.stillOwnsPeer(on: fd)'), register)
        self.assertIn('guard let peer = applicationPeer', handler[register:])
        self.assertIn('nativeBridge.attach(fd: fd, peer: peer', handler[register:])
        self.assertIn("guard let hostPeer = PluginAgentHostPeer.host(on: connected)", reverse)
        connection = read("Apelin/Plugins/Runtime/PluginExecutorConnection.swift")
        self.assertIn("let target = PluginExecutorConnection(fd: connected, peer: hostPeer)", reverse)
        self.assertIn("readLoop(target)", reverse)
        self.assertIn("while isCurrent(target), let data = target.readFrame()", reverse)
        self.assertGreaterEqual(connection.count("peer.stillOwnsPeer(on: fd)"), 6)
        self.assertIn("SO_NOSIGPIPE", reverse)
        self.assertIn("SO_NOSIGPIPE", connection)

    def test_import_patches_target_only_fixed_imported_files(self):
        patches = json.loads(read("Scripts/plugin-agent-host-patches.json"))
        self.assertEqual(set(patches), {"Apelin/Plugins/Runtime/" + name + ".swift" for name in (
            "PluginHostClient", "PluginHostServer", "PluginJSContext", "PluginRuntimeEngine", "PluginAppExecutorClient")})
        importer = read("Scripts/import-pinned-plugin-source.py")
        self.assertIn("plugin-agent-host-patches.json", importer)
        self.assertIn('replace_once(text, patch["before"], patch["after"]', importer)


if __name__ == "__main__":
    unittest.main()
