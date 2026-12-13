#!/usr/bin/env python3
"""选定8—10项的生产接线契约；不冒充Swift执行、完整编译或界面验收。"""
from pathlib import Path
import json
import unittest

ROOT = Path(__file__).resolve().parents[2]
def read(path):
    return (ROOT / path).read_text()

class SelectedPlugin112(unittest.TestCase):
    def test_general_invocation_uses_runtime_signature_and_owned_handles(self):
        executor = read("Apelin/Plugins/Native/PluginNativeExecutor.swift")
        invoke = executor.split("private func invoke(", 1)[1].split("private func hook(", 1)[0]
        self.assertIn("PluginNativeExceptionGuard.invokeTarget", invoke)
        self.assertNotIn("unsafeBitCast", invoke)
        resolver = executor.split("private func resolveInvokeValue(", 1)[1].split("private func controllers(", 1)[0]
        self.assertIn('dict["$handle"]', resolver)
        self.assertIn("resolve(handle, pluginID: pluginID)", resolver)
        self.assertIn("items.map { try resolveInvokeValue", resolver)

    def test_swizzle_supports_original_signatures_and_local_inherited_override(self):
        source = read("Apelin/Plugins/Native/PluginNativeSwizzle.swift")
        for signature in ("v", "o", "vo", "vB", "voB", "voo", "oo"):
            self.assertIn('case "' + signature + '":', source)
        for marker in ("object_getClass(base)", "Self.inferSignature(method)", "class_addMethod(cls, selector",
                       "target as? NSObject", "method_setImplementation(method, entry.previousIMP)"):
            self.assertIn(marker, source)
        local = source.split("guard class_addMethod(", 1)[1].split("} else", 1)[0]
        self.assertNotIn("method_setImplementation", local)
        executor = read("Apelin/Plugins/Native/PluginNativeExecutor.swift")
        self.assertIn('payload["self"]', executor)
        self.assertIn('payload["class"]', executor)

    def test_materialized_menu_actions_retained_and_withdrawn_after_await(self):
        source = read("Apelin/Plugins/Native/PluginNativeExecutor.swift")
        menu = source.split("private func menuItems(", 1)[1].split("private func invoke(", 1)[0]
        self.assertLess(menu.index("try await collectMenuElements"), menu.index("retainedMenuActions[pluginID] = actions"))
        self.assertGreaterEqual(menu.count("menuGenerations[pluginID] == generation"), 2)
        self.assertIn("try Task.checkCancellation()", menu)
        self.assertIn("PluginStore.shared.nativeGranted(pluginID: pluginID)", menu)
        restore = source.split("func restore(pluginID:", 1)[1].split("func restoreAll", 1)[0]
        for marker in ("retainedMenuActions[pluginID] = nil", "menuGenerations[pluginID] = nil"):
            self.assertIn(marker, restore)

    def test_expanded_native_grant_never_inherits_old_boolean(self):
        protocol = read("Packages/ApelinKit/Sources/ApelinProtocol/Operations/Plugins.swift")
        self.assertIn("nativeGranted == true && nativeGrantRevision == Self.currentNativeGrantRevision", protocol)
        self.assertIn("nativeGrantRevision: Int? = nil", protocol)
        store = read("Apelin/Plugins/Runtime/PluginStore.swift")
        self.assertIn("entry?.enabled == true && entry?.hasCurrentNativeGrant == true", store)
        self.assertIn("granted ? PluginStateEntry.currentNativeGrantRevision : nil", store)
        self.assertNotIn("nativeGrantRevision = PluginStateEntry.currentNativeGrantRevision", store)

    def test_grant_and_master_writes_unlock_before_restore_and_propagate_errors(self):
        store = read('Apelin/Plugins/Runtime/PluginStore.swift')
        for method in ('setNativeGranted', 'setNativeMasterEnabled', 'setEnabled', 'uninstall'):
            with self.subTest(method=method):
                body = store.split(f'func {method}(', 1)[1].split('\n    }', 1)[0]
                self.assertIn('lock.lock()\n            defer { lock.unlock() }', body)
                self.assertIn('try writeStateUnlocked(state)\n        }', body)
                self.assertLess(body.index('try writeStateUnlocked'), body.index('onNativeRestore?'))
                self.assertNotIn('try? writeStateUnlocked', body)
        grant = store.split('func setNativeGranted(', 1)[1].split('func updateConfig(', 1)[0]
        self.assertIn('guard var entry = state.entry(for: pluginID), !granted || entry.enabled', grant)
        self.assertNotIn('?? PluginStateEntry(', grant)
        runner = read('Scripts/test-chat-transcript.sh')
        self.assertIn('PluginRuntime/GrantPersistenceCheck.swift', runner)
        self.assertIn('run_probe.py" "$work/plugin-grant-persistence"', runner)

    def test_settings_roll_back_failed_switches_and_prompt_revalidates_manifest(self):
        settings = read('Apelin/Interface/Settings/Plugins/PluginsController.swift')
        self.assertNotIn('try? PluginStore.shared.setNative', settings)
        self.assertIn('toggle.setOn(PluginStore.shared.nativeMasterEnabled, animated: false)', settings)
        self.assertIn('toggle.setOn(current?.hasCurrentNativeGrant == true, animated: false)', settings)
        self.assertIn('toggle.isEnabled = current?.enabled == true || toggle.isOn', settings)
        prompt = read('Apelin/Plugins/Runtime/PluginAppExecutorClient.swift').split('enum PluginNativeGrantPrompt', 1)[1]
        self.assertIn('record.manifest.capabilities?.contains(PluginNativeCapability.native) == true', prompt)
        allow = prompt.split('String(localized: "Allow")', 1)[1].split('String(localized: "Deny")', 1)[0]
        self.assertLess(allow.index('current.manifest == record.manifest'), allow.index('try PluginStore.shared.setNativeGranted(true'))
        self.assertIn('guard PluginStore.shared.nativeMasterEnabled', allow)
        self.assertIn('pending.finish(false)', allow.split('} catch {', 1)[1])

    def test_manifest_presentation_reaches_every_panel_entry(self):
        protocol = read("Packages/ApelinKit/Sources/ApelinProtocol/Operations/Plugins.swift")
        self.assertIn('presentation?.lowercased() == "fullscreen"', protocol)
        page = read("Apelin/Interface/Plugins/LurosPluginWebPanelController.swift")
        self.assertIn("presenter.presentPageFullScreen(panel)", page)
        self.assertIn("presenter.presentPageAsFormSheet(panel)", page)
        self.assertIn("LurosPluginWebPanelController.present(record: record, from: self)", read("Apelin/Interface/Root/SidebarController.swift"))
        self.assertEqual(read("Apelin/Interface/Plugins/LurosPluginUISlotManager.swift").count("LurosPluginWebPanelController.present(record: record, from: presenter)"), 2)
        self.assertIn("if record.manifest.ui?.prefersFullScreen == true", read("Apelin/Interface/Settings/Plugins/PluginsController.swift"))

    def test_keyboard_metrics_and_cleanup_match_panel_contract(self):
        source = read("Apelin/Interface/Plugins/LurosPluginWebPanelController.swift")
        for marker in ("keyboardWillChangeFrameNotification", "keyboardWillHideNotification",
                       "NotificationCenter.default.removeObserver(self)", "viewSafeAreaInsetsDidChange",
                       "view.bounds.height - keyboardOverlap", "window.__lurosNativeKeyboard = true",
                       "--luros-safe-top", "--luros-safe-bottom", "--luros-kb-height", "window.__lurosOnInsets"):
            self.assertIn(marker, source)
        did_finish = source.split("func webViewDidFinishLoad(", 1)[1].split("func webView(_: UIWebView, didFail", 1)[0]
        self.assertIn("pushViewportMetricsToWebView()", did_finish)

    def test_toolbar_style_and_reused_objects_reach_production(self):
        source = read("Apelin/Interface/Plugins/LurosPluginGlobalUIEngine.swift")
        for marker in ("previousRight != rightAdds", "previousLeft != leftAdds", "barItem.pluginNavItem = item",
                       "item.iconSize ?? 17", "item.spacing ?? 8", "handleViewWillAppear(self)",
                       "button.accessibilityLabel = item.title"):
            self.assertIn(marker, source)
        js = read("Apelin/Plugins/Runtime/PluginJSContext.swift")
        for key in ("iconSize", "spacing"):
            self.assertIn(f'{key}: dict["{key}"]?.doubleValue', js)
        symbols = read("Apelin/Interface/Plugins/LurosPluginUISlotManager.swift").split("enum PluginSafeSymbol", 1)[1].split("enum PluginSlotColor", 1)[0]
        self.assertIn("UIImage(systemName: key", symbols)
        self.assertNotIn("allowed.contains", symbols)

    def test_spontaneous_bubble_uses_authenticated_catalog_and_frozen_native_identity(self):
        wire = read("Packages/ApelinKit/Sources/ApelinProtocol/Operations/PluginAgentHost.swift")
        self.assertIn("public let petBubble: AgentPluginPetBubble?", wire)
        self.assertIn("petBubble: AgentPluginPetBubble? = nil", wire)
        context = read("Apelin/Plugins/Runtime/PluginJSContext.swift")
        js = context.split("let showPetBubbleBlock:", 1)[1].split('ctx.setObject(registerPetActionBlock', 1)[0]
        self.assertLess(js.index("self.recordPetBubbleOnQueue(bubble)"), js.index("DispatchQueue.global"))
        capture = context.split("private func recordPetBubbleOnQueue(", 1)[1].split("func agentHostCatalog(", 1)[0]
        for marker in ("agentHostIdentity.snapshot()", "source: .jsHost", "expiresUptime: now + bubble.duration", "try? event.validate()"):
            self.assertIn(marker, capture)
        catalog = context.split("func agentHostCatalog(", 1)[1].split("func dispatchAgentHost(", 1)[0]
        for marker in ("state == .running", "agentHostIdentity.matches(binding)", "event.expiresUptime <=", "event.binding.instanceID != binding.instanceID", "petBubble: agentHostPetBubble"):
            self.assertIn(marker, catalog)
        self.assertNotIn("Data(contentsOf:", catalog)
        offer = read("Apelin/Service/PluginAgentHostOffer.swift")
        self.assertIn("guard event.binding == binding", offer)

    def test_host_bubble_is_consumed_before_forward_and_never_recreated_on_heartbeat(self):
        bridge = read("Apelin/Service/PluginAgentBridge.swift")
        adopt = bridge.split("private func adoptHostBubble(", 1)[1].split("private func sendSnapshot()", 1)[0]
        for marker in ("seenHostBubbleIDs.contains", "snapshot.bubbles.contains(current)", "4096 - seenHostBubbleIDs.count", "seenHostBubbleIDs.insert(event.id)", "petBubble = newest"):
            self.assertIn(marker, adopt)
        self.assertNotIn("AgentPluginPetBubble(", adopt)
        self.assertNotIn("seenHostBubbleIDs.remove", bridge)
        self.assertNotIn("Data(contentsOf:", bridge)
        sync = bridge.split("private func sendSnapshot()", 1)[1].split("private func executePetAction(", 1)[0]
        self.assertLess(sync.index("adoptHostBubble(snapshot, now: now)"), sync.index("agentPluginSync("))
        self.assertIn("if petBubble?.id == event?.id", sync)
        self.assertIn("matchesRegistration(hostOffer)", bridge)

    def test_delayed_ui_bubble_cannot_be_rebound_after_configuration_or_reload(self):
        engine = read("Apelin/Plugins/Runtime/PluginRuntimeEngine.swift")
        invoke = engine.split("func invokeUISlot(", 1)[1].split("func listSummaries()", 1)[0]
        self.assertLess(invoke.index("target.agentHostIdentity.snapshot()"), invoke.index("try await target.invokeSlotAction"))
        self.assertIn("target.recordPetBubble(event, binding: bubbleBinding)", invoke)
        context = read("Apelin/Plugins/Runtime/PluginJSContext.swift")
        delayed = context.split("func recordPetBubble(", 1)[1].split("private func recordPetBubbleOnQueue(", 1)[0]
        self.assertLess(delayed.index("agentHostIdentity.matches(binding)"), delayed.index("recordPetBubbleOnQueue(bubble)"))

    def test_selected_overlay_keeps_original_source_and_does_not_claim_whole_parity(self):
        manifest = json.loads(read("Documents/Research/Plugin-Pinned-Source-Map.json"))
        self.assertEqual(manifest["commit"], "93341227eb0d54e5e2cbc53bfe93135f73f8d5f5")
        selected = json.loads(read("Scripts/plugin-112-selected-patches.json"))
        self.assertEqual(selected["referenceCommit"], "e62b0ca0fa0f0218a76eb42eef7b42d19dfba958")
        self.assertIn("非整套", selected["scope"])
        self.assertIn("Scripts/test-plugin-native-invocation.sh", read("Scripts/test-chat-transcript.sh"))

if __name__ == "__main__":
    unittest.main()
