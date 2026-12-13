#!/usr/bin/env python3
"""生产桥源码安全契约；不能代替 Swift 类型检查、并发模型或真机验收。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
P = "Packages/ApelinAgent/Sources/ApelinAgent/"


def read(path):
    return (ROOT / path).read_text(encoding="utf-8")


class AgentPluginBridgeBoundary(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.wire = read("Packages/ApelinKit/Sources/ApelinProtocol/Operations/AgentPlugins.swift")
        cls.handler = read("Apelind/Dispatch/AgentPluginHandler.swift")
        cls.relay = read("Apelind/Session/Agent/AgentPluginRelay.swift")
        cls.runner = read(P + "Tools/ToolRunner+Plugins.swift")
        cls.tools = read(P + "Tools/ToolRunner.swift")
        cls.session = read(P + "Session/AgentSession.swift")
        cls.bridge = read("Apelin/Service/PluginAgentBridge.swift")

    def test_closed_four_operations_have_typed_routing(self):
        operations = read("Packages/ApelinKit/Sources/ApelinProtocol/AppOperation.swift")
        for name in ("Catalog", "Dispatch", "Sync", "Reply"):
            self.assertIn("case agentPlugin" + name, operations)
            self.assertIn("AgentPlugin" + name + "Request.self", operations)
            self.assertIn("func agentPlugin" + name, self.wire)
            self.assertIn(".agentPlugin" + name, self.handler)

    def test_only_application_publishes_claims_and_replies(self):
        for case in ("case .agentPluginSync:", "case .agentPluginReply:"):
            part = self.handler.split(case)[1].split("case .")[0]
            self.assertIn("request.caller == .app", part)
            self.assertIn("request.descriptors.isEmpty", part)
        policy = read("Apelind/Session/CallerPolicy.swift").split("static let agentOperations")[1].split("static let diagnosticsOperations")[0]
        self.assertIn(".agentPluginCatalog, .agentPluginDispatch", policy)
        self.assertNotIn(".agentPluginSync", policy)
        self.assertNotIn(".agentPluginReply", policy)

    def test_worker_must_be_original_open_session(self):
        for text in (".worker(.agent, instance?)", "instance == id", "!task.state.isTerminal", "request.descriptors.isEmpty"):
            self.assertIn(text, self.handler)

    def test_plugin_callback_rechecks_the_original_worker_after_dispatch(self):
        route = self.handler.split('case .agentPluginDispatch:', 1)[1].split('default:', 1)[0]
        before, after = route.split('host.pluginRelay.dispatch(', 1)
        for part in (before, after):
            self.assertIn('session(invocation.sessionID, request: request, host: host)', part)
        session = self.handler.split('private static func session(', 1)[1]
        self.assertIn('request.workerTaskID == entry.task.taskID', session)
        self.assertIn('!task.state.isTerminal, !task.cancelRequested', session)

    def test_host_consumes_exact_actual_approval_once_in_every_mode(self):
        for text in ("host.registry.lastEvent(entry.task.taskID", 'kind: "approvalRequested"', "equals: dispatch.approvalID", 'asked["tool"]', 'asked["toolCallID"]',
                     'asked["projectID"]', 'asked["workingDirectory"]', 'asked["allowsSessionScope"] == .bool(false)',
                     "== invocation.approvalArguments", "consume(entry.sessionID, approvalID: dispatch.approvalID, task: entry.task.taskID)"):
            self.assertIn(text, self.handler)
        self.assertNotIn(".relaxed", self.handler.replace("// 所有模式逐次批准：没有 relaxed／preset／session 凭证，也不能消费另一个工具的批准。", ""))
        self.assertLess(self.handler.index("consume(entry.sessionID"), self.handler.index("host.pluginRelay.dispatch"))

    def test_complete_bound_identity_and_input(self):
        for key in ("requestID", "sessionID", "toolCallID", "pluginID", "version", "reviewDigest", "instanceID", "member", "kind", "argumentsJSON"):
            self.assertIn('"' + key + '":', self.wire)
        self.assertIn("JSONCoding.encode(approvalArguments).count <= 64 * 1024", self.wire)
        self.assertIn("allowsSessionScope: false", self.runner)
        self.assertIn("case .approve(.once)", self.runner)

    def test_plugin_does_not_call_original_tool_or_approval_endpoint(self):
        for text in ("agentApprove(", "ownerVerified:", "runCode(", "execute(name", "AgentRunCodeRequest(", "posix_spawn", "APPluginRuntime"):
            self.assertNotIn(text, self.runner + self.relay + self.handler + self.bridge)

    def test_relay_is_bounded_and_cannot_restart_or_persist(self):
        for text in ("pending.count < 16", "seen.count < 4096", "instances.count <= 4", "256 * 1024", "now() + 8",
                    "age >= 0 && age < 3", "heartbeat + 3"):
            self.assertIn(text, self.relay)
        for text in ("Data(contentsOf:", "FileManager", "write(to:", "posix_spawn", "JSEvaluate", "APPluginHostClient"):
            self.assertNotIn(text, self.relay)

    def test_epoch_sequence_and_seen_request_ids_are_not_recycled(self):
        for text in ("request.sequence > sequence", "retired.contains(request.epoch)", "retired.insert(epoch)", "seen.insert(invocation.requestID)"):
            self.assertIn(text, self.relay)
        self.assertNotIn("seen.remove", self.relay)
        self.assertNotIn("seen = []", self.relay)

    def test_claims_delivered_once_and_full_reply_is_bound(self):
        for text in ("item.claim == nil", "item.claim = claim", "item.claim == request.claim.claimID", "item.invocation == request.claim.invocation", "item.deadline == request.claim.expiresUptime"):
            self.assertIn(text, self.relay)
        self.assertIn("pending[id]?.result = .failure(AgentPluginWire.invalid)", self.relay)
        self.assertLess(self.relay.index("pending[id]?.result = .failure(AgentPluginWire.invalid)"), self.relay.index("try item.invocation.result(text)"))

    def test_timeout_cancel_or_withdrawal_never_returns_success(self):
        for text in ("Task.checkCancellation()", "now() < item.deadline", "try $0.contains(invocation)", "item.result == nil"):
            self.assertIn(text, self.relay)
        self.assertGreaterEqual(read("Apelind/Dispatch/AgentHandler.swift").count("host.pluginRelay.cancel(sessionID:"), 2)

    def test_only_current_host_instances_are_exposed(self):
        bridge = self.bridge
        self.assertIn("PluginHostClient.shared.agentHostCatalog()", bridge)
        self.assertIn("PluginAgentHostOffer", bridge)
        self.assertIn("source == .jsHost", bridge)
        for text in ("readListing", "snapshot(identifier", "PluginSupervisor", "APPluginRuntime"):
            self.assertNotIn(text, bridge)

    def test_real_instance_ticket_and_expiry_are_checked_at_io(self):
        bridge = self.bridge
        for text in ("hostOffers[claim.invocation.binding]?.matchesRegistration(hostOffer) == true",
                     "hostOffers[claim.action.binding]?.matchesRegistration(hostOffer) == true",
                     "ProcessInfo.processInfo.systemUptime < claim.expiresUptime",
                     "dispatchAgentHost(request)"):
            self.assertIn(text, bridge)

    def test_bridge_never_replays_history_or_retries_execution(self):
        bridge = self.bridge
        for text in ("agentAttach", "events.jsonl", "readListing", "agentApprove", "agentAbort", ".start(record", "UserDefaults"):
            self.assertNotIn(text, bridge)
        self.assertIn("PluginHostClient.shared.agentHostCatalog()", bridge)
        self.assertIn("PluginHostClient.shared.dispatchAgentHost", bridge)
        self.assertIn("sequence += 1", bridge)
        self.assertIn("expiresUptime: claim.expiresUptime", bridge)
        self.assertNotIn("PluginSupervisor", bridge)

    def test_plan_cannot_run_plugins_or_hooks(self):
        self.assertGreaterEqual(self.runner.count("currentRunMode != .plan"), 4)
        self.assertIn("guard runTask == nil, compaction == nil", self.session)

    def test_no_names_shadow_builtin_mcp_or_extensions(self):
        for text in ("AgentToolName.allCases.map", "mcpTools.map", "installed.tools.map"):
            self.assertIn(text, self.session)
        for text in ("AgentToolName.canonical(name) == nil", "names.insert(name).inserted", "offered.count <= 4"):
            self.assertIn(text, self.runner)
        self.assertIn('tool["isReadOnly"] == .bool(false)', self.wire)

    def test_pre_hook_cannot_change_arguments_or_approve_original_tool(self):
        self.assertLess(self.tools.index("try await pluginBeforeTool("), self.tools.index("switch policy.evaluate(facts"))
        self.assertIn("let arguments = switch tool", self.tools)
        self.assertIn("\"block\", \"reason\"", self.wire)
        self.assertNotIn('payload["approval"]', self.runner)
        self.assertNotIn("HostCallContext(", self.runner)

    def test_post_hook_is_separate_event_and_returns_original_result(self):
        self.assertIn("await runner.pluginPostTool", self.session)
        self.assertIn("isError: isError", self.session)
        self.assertIn("pluginToolArguments.removeValue(forKey: id)", self.session)
        self.assertNotIn("await pluginPostTool", self.runner.split("private func runPlugin")[1].split("private func approvedPlugin")[0])
        self.assertLess(self.session.index("await record(.toolCallFinished"), self.session.index("await runner.pluginPostTool"))
        self.assertIn(".pluginAnnotation(invocation:", self.runner)
        part = self.runner.split("func pluginPostTool")[1]
        self.assertNotIn("result.content =", part)
        self.assertNotIn(".error(message:", part)
        self.assertIn(".pluginDiagnostic", part)

    def test_credential_save_is_not_exposed_to_plugin_hooks(self):
        self.assertEqual(self.runner.count("AgentToolName.canonical(name) != .gitSaveCredential"), 2)

    def test_before_prompt_and_after_turn_keep_original_session_and_stop(self):
        for text in ("runner.pluginHooks(.beforePrompt", "generation == stopGeneration, stillReserved", "pluginNotes.joined", "runner.pluginHooks(.afterTurn", "if !aborted", "if aborted { reason = .aborted }"):
            self.assertIn(text, self.session)

    def test_separate_visible_annotations_never_rewrite_tool_rows(self):
        ui = read("Apelin/Interface/Chats/ChatTranscript.swift")
        block = ui.split('case "pluginAnnotation":')[1].split('case "approvalRequested":')[0]
        self.assertNotIn("toolRows[", block)
        self.assertNotIn(".failure =", block)
        self.assertIn('row.tool = "plugin_annotation"', block)
        self.assertIn('row.tool = "plugin_diagnostic"', block)

    def test_stop_generation_covers_prompt_preparation_and_hook_loops(self):
        for text in ("pluginGeneration &+= 1", "pluginCallsAllowed = false", "generation == pluginGeneration", "try checkPluginGeneration(generation)"):
            self.assertIn(text, self.runner)
        self.assertGreaterEqual(self.runner.count("try checkPluginGeneration(generation)"), 5)
        accept = self.session.split("public func acceptAbort(")[1].split("public func finishAbort(")[0]
        finish = self.session.split("public func finishAbort(")[1].split("public func abort(")[0]
        self.assertIn("runner.cancelPluginCalls(for: stopped.generation)", accept)
        self.assertLess(finish.index("await pausePending()"), finish.index("await gate.cancelAll"))
        self.assertLess(finish.index("await gate.cancelAll"), finish.rindex("guard stopped.generation &+ 1 == stopGeneration"))
        self.assertIn('generation: stopped.generation', finish)
        self.assertIn("await runner.beginPluginCalls(for: generation)", self.session)

    def test_stop_fence_rejects_approvals_not_yet_enqueued_and_prior_turn(self):
        for text in ("blockedSessions.insert(sessionID)", "!blockedSessions.contains(invocation.sessionID)",
                     "approvalSequence > (approvalCutoff[taskID] ?? 0)", "approvalCutoff.count < 1024", "stopLedgerFull = true"):
            self.assertIn(text, self.relay)
        self.assertIn("approvalSequence: event.seq.rawValue", self.handler)
        host = read("Apelind/Dispatch/AgentHandler.swift")
        self.assertIn("host.pluginRelay.beginInput(sessionID: prompt.sessionID", host)
        self.assertIn("through: record.lastSeq.rawValue", host)

    def test_relay_ignores_late_stop_input_and_exit_after_reopen(self):
        relay = self.relay
        self.assertIn('activeTasks[invocation.sessionID] == taskID', relay)
        register = relay.split('func register(sessionID:', 1)[1].split('func ended(', 1)[0]
        self.assertLess(register.index('revokePending(sessionID: sessionID)'),
                        register.index('activeTasks[sessionID] = taskID'))
        self.assertIn('activeTasks.count < 1024', register)
        self.assertNotIn('blockedSessions.remove', register)
        for name in ('cancel', 'beginInput', 'ended'):
            with self.subTest(name=name):
                body = relay.split('func ' + name + '(sessionID:', 1)[1].split('\n    }', 1)[0]
                self.assertIn('guard activeTasks[sessionID] == taskID', body)
                self.assertNotIn('await ', body)
        handler = read('Apelind/Dispatch/AgentHandler.swift')
        opened = handler.split('let handle = await host.registry.create(kind: .agent', 1)[1]
        self.assertLess(opened.index('host.pluginRelay.register('), opened.index('AgentSessionTable.shared.add('))
        self.assertLess(opened.index('if resolved.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false'),
                        opened.index('host.pluginRelay.beginInput('))
        self.assertLess(opened.index('host.pluginRelay.beginInput('), opened.index('host.workers.openAgent('))
        self.assertIn('host.pluginRelay.ended(sessionID: sessionID, taskID: handle.taskID.rawValue)', opened)
        host = read('Apelind/Session/SessionHost.swift')
        self.assertIn('pluginRelay.ended(sessionID: session, taskID: task.rawValue)', host)
        ticket = host.split('func cancelAgentTask(', 1)[1].split('private func routeCancellation(', 1)[0]
        self.assertIn('AgentHandler.stopFromPetHUD(sessionID: sessionID, taskID: taskID, host: self)', ticket)
        hud = handler.split('static func stopFromPetHUD(', 1)[1].split('private static func stopTurn(', 1)[0]
        self.assertIn('stopTurn(wire, descriptors: [], in: sessionID, task: taskID', hud)
        turn = handler.split('private static func stopTurn(', 1)[1].split('private static func deliver(', 1)[0]
        self.assertLess(turn.index('host.pluginRelay.cancel(sessionID: id, taskID: task.rawValue)'),
                        turn.index('await deliver(wire, descriptors: descriptors, to: id'))
        self.assertIn('stopping: by, expectedTask: task', turn)

    def test_idle_bridge_does_not_keep_daemon_awake(self):
        self.assertIn("!instances.isEmpty || announced || !jobs.isEmpty", self.bridge)
        self.assertIn("if instances.isEmpty, jobs.isEmpty { announced = false }", self.bridge)
        self.assertLess(self.bridge.index("!instances.isEmpty || announced"), self.bridge.index("agentPluginSync("))
        for text in ("beginBackgroundTask", "BKSProcessAssertion", "UIApplication.shared", "KeepAlive", "setEnabled("):
            self.assertNotIn(text, self.bridge)

    def test_relay_dispatch_checks_have_a_real_deadline(self):
        checks = read('Tests/SessionHost/AgentPluginRelayChecks.swift')
        helper, cases = checks.split('    func claim(', 1)
        self.assertIn('struct PluginRelayTimeout: LocalizedError', helper)
        self.assertIn('Patience.answer(within: 3, of: { await job.result })', helper)
        self.assertIn('defer { job.cancel() }', helper)
        self.assertIn('throw PluginRelayTimeout()', helper)
        self.assertIn('return try result.get()', helper)
        self.assertIn('try await boundedDispatch(', cases)
        self.assertNotIn('relay.dispatch(', cases)
        harness = read('Tests/SessionHost/main.swift')
        assertion = harness.split('func expectErrorAsync(', 1)[1].split('let scratch =', 1)[0]
        self.assertRegex(assertion, r'catch let error as ApelinError[\s\S]+?\} catch \{\s*failures \+= 1')

    def test_swift_regressions_are_wired_to_existing_harness(self):
        script = read("Scripts/test-session-host.sh")
        self.assertIn("AgentPluginRelay.swift", script)
        self.assertIn("AgentPluginRelayChecks.swift", script)
        self.assertIn("try await pluginRelayChecks()", read("Tests/SessionHost/main.swift"))
        self.assertIn("testFourHooksOnlyAcceptTheirOwnData", read("Packages/ApelinKit/Tests/ApelinProtocolTests/AgentPluginWireTests.swift"))


if __name__ == "__main__":
    unittest.main()
