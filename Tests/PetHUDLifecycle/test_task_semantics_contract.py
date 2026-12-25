#!/usr/bin/env python3
"""源码契约只验证安全边界仍接在生产链上，不冒充Swift行为或UI验收。"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
def read(name):
    return (ROOT / name).read_text()

class PetTaskSemanticsContract(unittest.TestCase):
    def test_pet_keeps_native_actions_without_an_extra_work_layer(self):
        overlay = read("Apelin/PetHUD/LPOverlay.m")
        for removed in ("_workProp", "LPCreateWorkProp", "pet.workProp", "updateWorkProp"):
            self.assertNotIn(removed, overlay)
        for kept in ("LPAnimateLayerWithAvatar(_petLayer, avatar, mood", 'forKey:@"pet.catch"',
                     'forKey:@"pet.pageGlance"', 'setBadgeText:_snapshot.badgeText'):
            self.assertIn(kept, overlay)
        for method in ("hideForPrivacy", "close"):
            body = overlay.split(f"- (void){method} {{", 1)[1].split("\n}", 1)[0]
            self.assertIn('[self clearPaperPlane]', body)
            self.assertIn('removeAnimationForKey:@"pet.pageGlance"', body)
        self.assertNotIn("var prop:", read("Shared/Protocol/PetHUDMirrorDocument.swift"))
        for path in ("Apelin/Service/PetHUDMirrorProjection.swift", "Shared/Protocol/PetHUDTaskProjection.swift"):
            projection = read(path)
            self.assertNotIn("prop:", projection)
            self.assertIn("runningTools: entry.tools.count", projection)

    def test_plugin_identity_and_lifetime_are_native_envelope_data(self):
        source = read("Packages/ApelinKit/Sources/ApelinProtocol/Operations/AgentPlugins.swift")
        block = source.split("public struct AgentPluginPetBubble:", 1)[1].split("public struct AgentPluginSyncRequest:", 1)[0]
        for field in ("binding", "id", "text", "duration", "expiresUptime"):
            self.assertIn("public let " + field + ":", block)
        for budget in ("text.utf16.count <= 160", "duration.isFinite", "(0.5 ... 15).contains(duration)", "expiresUptime.isFinite"):
            self.assertIn(budget, block)
        self.assertNotIn("approvalID:", block)
        self.assertNotIn("sessionID:", block)
        self.assertIn("petBubble: AgentPluginPetBubble? = nil", source)

    def test_relay_checks_binding_fixed_event_and_epoch_before_accepting(self):
        source = read("Apelind/Session/Agent/AgentPluginRelay.swift")
        for marker in ("request.instances.contains(where: { $0.binding == incoming.binding })", "incoming == bubble",
                       "!seenBubbles.contains(incoming.id)", "seenBubbles.count < 4096", "request.sequence > sequence",
                       "!retired.contains(request.epoch)", "incoming.expiresUptime <= instant + incoming.duration",
                       "min(bubble.expiresUptime, heartbeat + 3)"):
            self.assertIn(marker, source)
        self.assertLess(source.index("try incoming.validate()"), source.index("bubble = request.petBubble"))
        self.assertIn("bubble = request.petBubble", source)

    def test_only_proxy_authenticated_application_can_feed_agent_relay(self):
        source = read("Apelind/Dispatch/AgentPluginHandler.swift")
        self.assertEqual(source.count("let source = request.applicationPeer"), 2)
        self.assertIn("host.pluginRelay.sync($0, source: source)", source)
        self.assertIn("host.pluginRelay.reply($0, source: source)", source)
        self.assertNotIn("bindPetHUDPluginRelay", source)
        proxy = read("Apelind/Proxy/Proxy.swift")
        for marker in (".agentPluginSync", ".agentPluginReply", "AppProcessKernelSnapshot.read(auditToken: token)"):
            self.assertIn(marker, proxy)

    def test_registry_does_not_cache_stale_plugin_payload(self):
        source = read("Apelind/Session/TaskRegistry.swift")
        block = source.split("func petHUDMirror(", 1)[1].split("func record(", 1)[0]
        self.assertNotIn("petHUDPluginRelay", source)
        self.assertNotIn("Data(contentsOf:", block)
        supervisor = read("Apelind/Session/Notice/PetHUDSessionSupervisor.swift")
        for marker in ("event.binding.instanceID", "event.binding.reviewDigest", "seenBubbles.insert(event.id).inserted",
                       "leaseExpiresAt: min(event.expiresUptime, now + 3)", "event.expiresUptime > now",
                       "start >= latestBubbleStart", "seenBubbles.count < 4096"):
            self.assertIn(marker, supervisor)

    def test_native_publisher_checks_running_binding_and_retires_failed_event(self):
        source = read("Apelin/Service/PluginAgentBridge.swift")
        for marker in ("func publishPetBubble(binding: AgentPluginBinding", "func revokePetBubble(binding: AgentPluginBinding)",
                       "runningSnapshot().instances", "$0.binding == binding", "expiresUptime: now + duration", "try event.validate()",
                       "if petBubble == event", "petBubble = nil", "pendingPetBinding == binding"):
            self.assertIn(marker, source)
        self.assertNotIn("ownerVerified", source)

    def test_backend_terminal_is_display_only_and_frozen(self):
        source = read("Shared/Protocol/PetHUDTaskProjection.swift")
        for marker in ("!entry.taskEnded", "event.seq.rawValue > entry.sequence", 'event.payload?["historical"]',
                       "entry.taskEnded = true", "working = false; pending = []; tools = []", "? 30 : 4",
                       "activeWorkCount: working.count", "PetHUDSafeSummary.text"):
            self.assertIn(marker, source)
        for key in ('["text"]?.stringValue', '["message"]?.stringValue', '["arguments"]?.stringValue'):
            # 标题只读text；其他正文/错误/参数不能进入摘要。
            if "text" not in key:
                self.assertNotIn(key, source)
        summary = read("Shared/Protocol/PetHUDMirrorDocument.swift").split("enum PetHUDSafeSummary", 1)[1]
        self.assertNotIn("payload", summary)

    def test_mirror_hard_lease_and_source_identity_remain_enforced(self):
        source = read("Apelin/PetHUD/LPStateMirror.m")
        for marker in ("age >= 8", "APProcessSnapshotEqual", "APDaemonPeerEqual", "APDaemonPeerHasExited",
                       'root[@"sequence"] doubleValue] <= _sequence', 'observedAt + 3',
                       'pending.reviewOnly = YES', 'result.pluginBubbleLeaseExpiresAt'):
            self.assertIn(marker, source)
        self.assertNotRegex(source, r"ownerVerified\s*=\s*(YES|true|@YES)")

    def test_review_fallback_and_direct_reply_keep_separate_bindings(self):
        source = read("Apelin/PetHUD/LPContextMenu.m")
        block = source.split("if (approval.reviewOnly) {", 1)[1].split("} else if (isQuestion)", 1)[0]
        self.assertIn('title:@"前往原会话处理"', block)
        self.assertIn("s.onReviewApproval(sid, aid)", block)
        self.assertNotIn("onSubmitApproval", block)
        self.assertIn("NSString *actionID = approval.approvalActionID.copy", source)
        for marker in ("AP_PET_APPROVAL_ANSWER", "AP_PET_APPROVAL_DENY", "AP_PET_APPROVAL_ONCE",
                       "AP_PET_APPROVAL_SESSION", "if (![s->_currentApproval.approvalActionID isEqual:actionID]) return"):
            self.assertIn(marker, source)
        host = read("Apelin/PetHUD/PetHUDHost.swift")
        self.assertIn("mirror.containsApproval(approvalID, session: sessionID)", host)
        self.assertIn("LPPetHUDRegisterOpenSessionCallback", host)
        self.assertIn("LPPetHUDRegisterApprovalCallback { actionID, decision, optionMask in", host)
        self.assertIn("mirror.queueApproval(actionID, decision: decision, optionMask: optionMask)", host)
        self.assertNotIn("ownerVerified:", host)

    def test_direct_reply_is_consumed_before_current_binding_and_original_gate(self):
        source = read("Apelind/Session/Notice/PetHUDSessionSupervisor.swift")
        poll = source.split("private func pollApproval(", 1)[1].split("private struct ApprovalResponse", 1)[0]
        self.assertLess(poll.index("approvalTickets.removeValue"), poll.index("await registry.petHUDApprovalBinding"))
        self.assertLess(poll.index("consumedApprovals.insert"), poll.index("try await approvalActionHandler"))
        for marker in ("approvalSequence == document.sequence", "ticket.consume(", "current: current",
                       "configuration.interactive", "held?.isSameProcess(as: peer) == true"):
            self.assertIn(marker, poll)
        handler = read("Apelind/Dispatch/AgentHandler.swift")
        submit = handler.split("static func submitPetHUDApproval(", 1)[1].split("private static func approve(", 1)[0]
        for marker in ("approve.ownerVerified == nil", "approve.note == nil", "entry.task.taskID == binding.taskID",
                       "host.registry.petHUDApprovalBinding", "binding.request(decision:", "AgentApprovals.relay",
                       "worker.call(wire, descriptors: [])"):
            self.assertIn(marker, submit)
        self.assertNotIn("recordApproval(", submit)

    def test_pass_through_uses_current_one_time_ticket_and_supervised_handoff(self):
        mirror = read("Apelin/PetHUD/LPStateMirror.m")
        self.assertIn('if ([kind isEqual:@"passThrough"]) return [value[@"title"] isEqual:@"切换为触摸穿透"]', mirror)
        self.assertIn("passThroughActions > 1", mirror)
        self.assertIn("result.passThroughActionID = passThroughActionID", mirror)
        self.assertIn("LPSaveInteractive(NO)", mirror)
        overlay = read("Apelin/PetHUD/LPOverlay.m")
        self.assertIn("_snapshot.passThroughActionID.copy", overlay)
        self.assertIn("owner->_snapshot.passThroughActionID isEqualToString:passThroughActionID", overlay)
        self.assertIn("gDispatchHUDActionBlock(passThroughActionID)", overlay)
        menu = read("Apelin/PetHUD/LPContextMenu.m")
        self.assertIn("BOOL canSwitchPassThrough = self.onSwitchPassThrough != nil", menu)
        self.assertIn("s.onSwitchPassThrough()", menu)
        supervisor = read("Apelind/Session/Notice/PetHUDSessionSupervisor.swift")
        for marker in (".passThrough", "private func requestPassThrough(from peer:",
                       "held?.isSameProcess(as: peer) == true", "model.running == peer.identity",
                       "lastPeer?.isSameProcess(as: peer) == true", "invalidateActionDirectory()",
                       "AP_PET_ACTION_REQUESTED",
                       "peer.identity.role == .petHUD(interactive: false, instance: ticket)",
                       "已切换为触摸穿透"):
            self.assertIn(marker, supervisor)
        self.assertNotIn("LPSpawnHUDProcess", overlay + supervisor)

    def test_catalog_refresh_polls_queued_clicks_before_ticket_rotation(self):
        source = read("Apelind/Session/Notice/PetHUDSessionSupervisor.swift")
        step = source.split("private func reconcileOnce() async {", 1)[1].split("let outgoing = document", 1)[0]
        before, after = step.split("catalog = await plugins.exchange(", 1)
        self.assertIn("await pollApproval(peer: peer, document: accepted", before)
        self.assertIn("await pollAction(peer: peer, document: accepted", before)
        self.assertLess(after.index("await pollApproval(peer: peer, document: accepted"), after.index("await registry.petHUDMirror("))
        self.assertLess(after.index("await pollAction(peer: peer, document: accepted"), after.index("await registry.petHUDMirror("))
        self.assertLess(after.index("allowedPlugins: catalog?.actions ?? []"), after.index("document.actions = actionDirectory("))
        self.assertNotIn("applicationAlive", before.split("var catalog:", 1)[1])
        poll = source.split("private func pollAction(", 1)[1].split("private func executePlugin(", 1)[0]
        for check in ("ticket.sequence == document.sequence", "ticket.expiresAt > now", "isCurrent(revision)",
                      "actionPeer?.isSameProcess(as: peer)", "click.sequence > lastActionClickSequence",
                      "actionTickets.removeValue(forKey: key)", "allowedPlugins?.contains(action)", "pluginJob == nil"):
            self.assertLess(poll.index(check), poll.index("PetPluginRequest(id: ticket.id"))
        self.assertIn("pluginJob = Task", poll)
        invoke = source.split("private func executePlugin(", 1)[1].split("private nonisolated static func pullAction(", 1)[0]
        self.assertEqual(invoke.count("plugins.exchange(request)"), 1)
        self.assertIn("await reconcile()", invoke)
        self.assertNotIn("reply.bubble", invoke)

    def test_pet_transport_uses_installed_host_and_no_app_rpc_fallback(self):
        client = read("Apelind/Session/Plugin/PetPluginClient.swift")
        host = read("Apelin/Plugins/Runtime/PetPluginServer.swift")
        hud = read("Apelin/PetHUD/PetHUDHost.swift")
        for queue in ("queueAction(actionID)", "queueApproval(actionID, decision: decision, optionMask: optionMask)"):
            body = hud.split("if mirror." + queue + " {", 1)[1].split("}", 1)[0]
            self.assertEqual(body.count("notify_post(PetPluginRequest.clickNotification)"), 1)
        for guard in ("APDaemonProcessIsSessionHost(daemon)", "peer.isMobile", "peer.identity.role == .pluginHost",
                      "peer.isTrustedApplicationExecutable(executable)", "peer.stillOwnsPeer(on: fd)"):
            self.assertLess(client.index(guard), client.index("APPetPluginExchange("))
        self.assertLess(host.index("APDaemonPeerRead("), host.index("JSONCoding.decode(PetPluginRequest.self"))
        for guard in ("PluginAgentHostOffer(entry)", "actions.contains(action)", "APDaemonPeerMatches(fd, peer)",
                      "$0.agentHostIdentity.matches(entry.binding)"):
            self.assertLess(host.index(guard), host.index("PluginAgentHostAdapter.dispatch("))
        for name in ("PluginRPCRequest", "spawnProcess(", "PluginAppExecutorClient", "PluginHostClient", "PluginNativeExecutor"):
            self.assertNotIn(name, client + host)

    def test_invalid_receipt_cannot_clear_a_newer_approval(self):
        control = read("Apelin/PetHUD/LPControl.m")
        ack = control.split("operation == AP_PET_ACTION_ACK", 1)[1].split("operation == AP_PET_HEARTBEAT", 1)[0]
        self.assertIn("ActionPrivacyAllows()", ack)
        self.assertIn("if (daemonMode && current && !allowed)", ack)
        self.assertNotIn("invalidateQueuedAction", ack.split("APPetActionDecodeAck", 1)[1])

    def test_plugin_bubble_does_not_override_privacy_or_urgent_task(self):
        source = read("Apelin/PetHUD/LPOverlay.m")
        for marker in ("_snapshot.pluginBubbleLeaseExpiresAt", "!_snapshot.pendingApproval", "_snapshot.mood != LPMoodSad",
                       "_pluginBubbleDeadline = fmin(_pluginBubbleDeadline, resolved.pluginBubbleExpiresAt)"):
            self.assertIn(marker, source)
        block = source.split("- (void)hideForPrivacy {", 1)[1].split("- (void)scheduleDisplayRebind", 1)[0]
        self.assertIn("_activePluginBubbleText = nil", block)
        self.assertIn("[_contextMenu hide]", block)

    def test_terminal_display_can_only_retain_verified_existing_hud(self):
        source = read("Apelind/Session/Notice/PetHUDSessionSupervisor.swift")
        block = source.split("if target == nil, configuration.enabled", 1)[1].split("if model.pending == nil, model.running == nil", 1)[0]
        for guard in ("mode == .activeTasksOnly", "document.connected", "model.pending == nil", "let running = model.running",
                      "held?.identity == running", "ready, peer.identity == running", "let existing = model.desired", "age < 4", "target = existing"):
            self.assertIn(guard, block)
        self.assertNotIn("activeWorkCount:", block)
        self.assertNotIn("Self.start", block)

    def test_action_deadlines_use_snapshot_time_after_identity_probe(self):
        source = read("Apelind/Session/Notice/PetHUDSessionSupervisor.swift")
        block = source.split("private func reconcileOnce() async {", 1)[1].split("private func recordExit(", 1)[0]
        self.assertLess(block.index("Self.probe(executable: path)"), block.index("await registry.petHUDMirror("))
        self.assertRegex(block, r"actionDirectory\(drafts, generation: generation, peer: peer,\s*now: document\.observedAt\)")
        directory = source.split("private func actionDirectory(", 1)[1].split("private func approvalKey(", 1)[0]
        self.assertIn("actionDirectoryExpiresAt = now + 3.5", directory)
        self.assertNotIn("ProcessInfo", directory)
        approvals = source.split("private func approvalDirectory(", 1)[1].split("private func pollApproval(", 1)[0]
        self.assertIn("expiresAt: now + 3.5", approvals)
        self.assertNotIn("ProcessInfo", approvals)

    def test_failed_heartbeat_resends_one_full_snapshot_and_updates_receipt(self):
        source = read("Apelind/Session/Notice/PetHUDSessionSupervisor.swift")
        block = source.split("let outgoing = document", 1)[1].split("if configuration.interactive, ready, passThroughTransition == nil", 1)[0]
        fallback = block.split("if !sent, unchanged {", 1)[1].split("if sent {", 1)[0]
        self.assertEqual(fallback.count("Self.send("), 1)
        self.assertIn("Self.send(outgoing, heartbeat: false, expected: peer, executable: path)", fallback)
        self.assertIn("guard isCurrent(revision) else { return }", fallback)
        self.assertIn("sentFullDocument = true", fallback)
        self.assertRegex(block, r"if sentFullDocument\s*\{\s*lastDocument = document")
        self.assertIn("ticket.sequence = document.sequence", block)
        send = source.split("private nonisolated static func send(", 1)[1].split("private nonisolated static func start(", 1)[0]
        self.assertIn("peer.isSameProcess(as: expected)", send)
        self.assertIn("APPetMirrorRequest(fd, pointer", send)
        fixture = read("Tests/PetHUDLifecycle/host_control_server.m")
        self.assertIn("ActionDocument(5, 0.75, 0.75)", fixture)
        self.assertIn("ActionDocument(5, 0.75, 0)", fixture)

    def test_shortcuts_and_official_assets_use_separate_validated_stores(self):
        source = read("Apelin/PetHUD/LPAssets.m")
        for marker in ("LPPetHUDAvailableAvatarIDs", "createIfMissing:NO", "[store validateRecord:record error:nil]",
                       "LPOfficialPetOverrideRevision", "LPReadOfficialPetOverrideAsset"):
            self.assertIn(marker, source)
        ordinary = source.split("NSData *LPReadPackAsset", 1)[1]
        self.assertIn('[avatarID.lowercaseString hasPrefix:@"builtin."]', ordinary)
        character = read("Apelin/PetHUD/LPCharacter.m")
        self.assertIn("LPReadOfficialAvatarAsset", character)
        self.assertIn("LPBuiltinCharacterFrames(isBuiltin ? builtin : LPBuiltinCat", character)
        self.assertIn('revision, (long)mood, (long)edge', character)

if __name__ == "__main__":
    unittest.main()
