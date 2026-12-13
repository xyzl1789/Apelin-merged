#!/usr/bin/env python3
"""工作态更新的源码级独占访问回归；不替代 Swift 执行与真机验收。"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RUNTIME = ROOT / "Apelin/Interface/Chats/ChatRuntime.swift"


def section(text, start, end):
    return text.split(start, 1)[1].split(end, 1)[0]


def separated_update(block):
    # works 会读取 records，必须在左侧可选链开启 _modify 之前求值。
    return re.search(
        r"let\s+(\w+)\s*=\s*works\(id\)\s*"
        r"records\[id\]\?\.summary\.isWorking\s*=\s*\1\b",
        block,
    )


class WorkingStateExclusivity(unittest.TestCase):
    def test_take_back_reads_after_returning_draft_before_writing(self):
        block = section(RUNTIME.read_text(), "private func takeBack(", "private func works(")
        update = separated_update(block)
        self.assertIsNotNone(update, "退回草稿必须分开读取与写入工作态")
        self.assertLess(block.index("?.takeBack(draft)"), update.start())
        self.assertLess(update.end(), block.index("changed(id)"))
        self.assertIn("onDraftRestored?(id)", block)

    def test_stop_not_found_reads_before_writing(self):
        stop = section(RUNTIME.read_text(), "func stop(", "func rewind(")
        block = section(stop, "catch let error as ApelinError where error.code == .notFound", "} catch {")
        # 终态由记录自身更新，不在字典写入期间调用 works 回读整个字典。
        reconcile = block.index("records[id]?.reconcileRun(isActive: false, taskEnded: true)")
        for guard in ("stopContinuations[id] == continuation", "records[id]?.task == stoppedTask",
                      "records[id]?.sessionID == sessionID", "readers.removeValue(forKey: id)?.cancel()"):
            self.assertLess(block.index(guard), reconcile)
        self.assertLess(reconcile, block.index("changed(id, urgent: true)"))
        self.assertNotIn("works(id)", block)
        store = RUNTIME.with_name("ChatStore.swift").read_text()
        terminal = section(store, "mutating func reconcileRun(", "} else if let isActive")
        self.assertIn("if taskEnded {", terminal)
        self.assertIn("run = .ended", terminal)
        self.assertIn("summary.isWorking = isSending", terminal)
        self.assertNotIn("records[", terminal)

    def test_stop_and_resume_are_bound_to_original_task(self):
        runtime = RUNTIME.read_text()
        stop = section(runtime, 'func stop(', 'func rewind(')
        self.assertIn('agentAbort(sessionID: sessionID, expectedTask: stoppedTask?.taskID)', stop)
        self.assertIn('action: .resume, expectedTask: stoppedTask?.taskID', stop)
        self.assertIn('if continueQueue, records[id]?.run != .ended', stop)
        host = (ROOT / 'Apelind/Dispatch/AgentHandler.swift').read_text()
        abort = section(host, 'private static func abort(', 'private static func deliver(')
        self.assertLess(abort.index('abort.expectedTask == target.task.taskID'),
                        abort.index('host.pluginRelay.cancel('))
        self.assertIn('stopping: by, expectedTask: task', abort)
        self.assertIn('(input as? AgentQueueRequest)?.expectedTask', host)
        delivery = section(host, 'private static func deliver(', 'static func submitPetHUDApproval(')
        self.assertIn('expectedTask == entry.task.taskID', delivery)
        self.assertIn('worker.agentTaskID == entry.task.taskID', delivery)

    def test_prompt_is_bound_to_the_opened_task_before_preparing_input(self):
        sending = section(RUNTIME.read_text(), 'if !sentWithOpen {', 'descriptors: descriptors,')
        self.assertIn('expectedTask: opened.task.taskID', sending)
        handler = (ROOT / 'Apelind/Dispatch/AgentHandler.swift').read_text()
        prompt = section(handler, 'private static func prompt(', 'private static func attach(')
        self.assertIn('expectedTask: prompt.expectedTask', prompt)
        self.assertIn('taskID: task.rawValue, through: record.lastSeq.rawValue', prompt)
        rules = (ROOT / 'Apelind/Session/Agent/AgentConversationRules.swift').read_text()
        self.assertIn('expectedTask: target.task.taskID', section(rules, 'static func childPrompt(', 'static func appPrompt('))
        delivery = section(handler, 'private static func deliver(', 'static func submitPetHUDApproval(')
        turn = delivery.index('AgentOpenTurns.shared.run(for: id)')
        self.assertLess(delivery.index('expectedTask == entry.task.taskID'), turn)
        self.assertLess(turn, delivery.index('return await prepare(entry.task.taskID)'))
        self.assertLess(delivery.index('guard prepared == true'), delivery.index('worker.call(wire'))

    def test_report_delivery_retries_if_opener_changes_task(self):
        host = (ROOT / 'Apelind/Session/SessionHost.swift').read_text()
        delivery = section(host, 'func deliverReportPrompt(', 'var wire = prompt')
        self.assertIn('!record.state.isTerminal, !record.cancelRequested', delivery)
        self.assertRegex(delivery, r'worker\.agentTaskID == entry\.task\.taskID, !worker\.channel\.isClosed\s+else \{ return false \}')
        relay = (ROOT / 'Apelind/Session/Agent/AgentReportRelay.swift').read_text()
        self.assertRegex(relay, r'guard await delivery\(prompt\) else \{\s*retryLater\(opener\)\s*return\s*\}')

    def test_close_cleanup_only_affects_the_acknowledged_task(self):
        handler = (ROOT / 'Apelind/Dispatch/AgentHandler.swift').read_text()
        cleanup = section(handler, 'private static func finishClose(', 'private static func retireDeleted(')
        self.assertLess(cleanup.index('AgentOpenTurns.shared.run(for: sessionID)'),
                        cleanup.index('entry(sessionID)?.task.taskID == task'))
        self.assertLess(cleanup.index('entry(sessionID)?.task.taskID == task'),
                        cleanup.index('forgetClosed(sessionID, task: task'))
        self.assertIn('if deleted { await retireDeleted(', cleanup)
        detached = section(handler, 'private static func endDetachedSession(', 'static func closeSessions(')
        self.assertIn('forgetClosed(sessionID, task: task', detached)
        self.assertNotIn('finishClose(', detached)
        self.assertNotIn('AgentOpenTurns.shared.run(', detached)
        project = section(handler, 'static func closeSessions(', 'private static func signInTask(')
        self.assertIn('finishClose(entry.sessionID, task: entry.task.taskID, deleted: true', project)
        forward = section(handler, 'private static func forward<', 'private static func reachable<')
        self.assertLess(forward.index('expectedTask: task'), forward.index('finishClose(id, task: task'))

    def test_rewind_and_restore_are_bound_to_the_opened_task(self):
        runtime = section(RUNTIME.read_text(), 'func rewind(', 'func restoreCode(')
        self.assertLess(runtime.index('expectedTask: opened.task.taskID'),
                        runtime.index('records[id]?.task == opened.task'))
        self.assertIn('records[id]?.sessionID == opened.sessionID', runtime)
        self.assertIn('throw CancellationError()', runtime)
        history = (ROOT / 'Packages/ApelinKit/Sources/ApelinProtocol/Operations/AgentHistory.swift').read_text()
        self.assertIn('public var expectedTask: TaskID?', section(history, 'struct AgentRewindRequest:', 'struct AgentEditMessageRequest:'))
        self.assertIn('expectedTask: expectedTask', section(history, 'func agentRewind(', 'func agentEditMessage('))
        host = (ROOT / 'Apelind/Dispatch/AgentHandler.swift').read_text()
        rewind = section(host, 'if let rewind = input as? AgentRewindRequest', 'let expectedTask = (input as? AgentQueueRequest)')
        self.assertLess(rewind.index('rewind.expectedTask == task'), rewind.index('expectedTask: task'))
        self.assertLess(rewind.index('expectedTask: task'), rewind.index('if case .success'))
        self.assertLess(rewind.index('if case .success'), rewind.index('stopCommands(in: id, task: task) == false'))
        self.assertIn('return request.fail(ApelinError(.conflict', rewind.split('stopCommands(', 1)[1])

    def test_command_stop_checks_task_without_suspending(self):
        table = (ROOT / 'Apelind/Session/Agent/AgentApprovals.swift').read_text()
        stop = section(table, 'func stopCommands(', 'func entry(task taskID:')
        self.assertNotIn('await ', stop)
        self.assertLess(stop.index('guard entries[sessionID]?.task.taskID == task'),
                        stop.index('AgentRunCode.stop(session: sessionID)'))
        host = (ROOT / 'Apelind/Dispatch/AgentHandler.swift').read_text()
        self.assertNotIn('AgentRunCode.stop(session:', host)
        abort = section(host, 'private static func abort(', 'private static func deliver(')
        self.assertEqual(abort.count('stopCommands(in: id, task: task)'), 2)
        self.assertIn('stopCommands(in: sessionID, task: task)', section(host, 'private static func forgetClosed(', 'private static func finishClose('))

    def test_host_binds_worker_requests_and_cleans_up_before_reopen(self):
        host = (ROOT / 'Apelind/Session/SessionHost.swift').read_text()
        handler = (ROOT / 'Apelind/Dispatch/AgentHandler.swift').read_text()
        self.assertIn('workerTaskID: worker.agentTaskID', section(host, 'onRequest: { [self] worker', 'onEvent: { worker'))
        exited = section(host, 'case let .exit(worker):', 'await workers.configure(')
        self.assertIn('stopCommands(in: session, task: task)', exited)
        self.assertLess(handler.index('stopCommands(in: sessionID, task: existing.task.taskID)'),
                        handler.index('AgentSessionTable.shared.add('))
        self.assertIn('request.workerTaskID == entry.task.taskID',
                      section(handler, 'private static func callerSession(', 'private static func open('))
        delegation = (ROOT / 'Apelind/Dispatch/AgentDelegationHandler.swift').read_text()
        self.assertIn('request.workerTaskID == entry.task.taskID', delegation)
        run = handler.split('private static func runCode(', 1)[1]
        self.assertLess(run.index('request.workerTaskID == entry.task.taskID'), run.index('AgentApprovals.authorize('))
        self.assertIn('!record.state.isTerminal, !record.cancelRequested', run)

    def test_approval_consumption_requires_the_same_task_as_the_event(self):
        source = (ROOT / 'Apelind/Session/Agent/AgentApprovals.swift').read_text()
        consume = section(source, 'func consume(_ sessionID:', 'func addGrant(')
        self.assertLess(consume.index('entries[sessionID]?.task.taskID == task'),
                        consume.index('entries[sessionID]?.approvals[approvalID] = nil'))
        self.assertNotIn('await ', consume)
        for path in ('Session/Agent/AgentApprovals.swift', 'Session/Agent/AgentScreenRules.swift',
                     'Dispatch/AgentPluginHandler.swift'):
            calls = [line for line in (ROOT / 'Apelind' / path).read_text().splitlines()
                     if 'AgentSessionTable.shared.consume(' in line]
            self.assertTrue(calls, path)
            for call in calls:
                self.assertIn('task: entry.task.taskID', call)

    def test_pet_stop_leaves_the_session_available_for_the_next_prompt(self):
        host = (ROOT / 'Apelind/Session/SessionHost.swift').read_text()
        ticket = section(host, 'func cancelAgentTask(', 'private func routeCancellation(')
        for check in ('entry.task.taskID == taskID', 'current.kind == .agent', 'current.owner == .agent',
                      'current.ownerKey == sessionID', '!current.state.isTerminal', '!current.cancelRequested'):
            self.assertLess(ticket.index(check), ticket.index('AgentHandler.stopFromPetHUD('))
        self.assertNotIn('requestCancel(', ticket)
        self.assertNotIn('routeCancellation(', ticket)
        handler = (ROOT / 'Apelind/Dispatch/AgentHandler.swift').read_text()
        hud = section(handler, 'static func stopFromPetHUD(', 'private static func stopTurn(')
        self.assertIn('AgentAbortRequest(sessionID: sessionID, expectedTask: taskID)', hud)
        self.assertIn('stopTurn(wire, descriptors: [], in: sessionID, task: taskID, by: .user', hud)
        self.assertIn('throw error', hud)
        self.assertNotIn('caller: .app', hud)
        turn = section(handler, 'private static func stopTurn(', 'private static func deliver(')
        self.assertIn('host.pluginRelay.cancel(sessionID: id, taskID: task.rawValue)', turn)
        self.assertIn('Patience.answer(within: stopPatience)', turn)
        self.assertNotIn('requestCancel(', turn)
        self.assertIn('!record.cancelRequested', section(handler, 'private static func prompt(', 'private static func attach('))
        worker = (ROOT / 'Packages/ApelinAgent/Sources/ApelinAgentWorker/AgentWorker.swift').read_text()
        self.assertIn('try await state.stop(abort.sessionID)', section(worker, 'case .agentAbort:', 'case .agentCompact:'))
        self.assertIn('guard closeWhenFinished else { return }', section(worker, 'private func runFinished(', 'func close(_ state:'))

    def test_generic_cancel_cannot_mark_a_chat_or_reopen_a_cancelled_task(self):
        host = (ROOT / 'Apelind/Session/SessionHost.swift').read_text()
        generic = host.split('func cancel<R: TaskCancelRequest>', 1)[1]
        self.assertLess(generic.index('registry.record(cancel.taskID)?.kind == .agent'),
                        generic.index('registry.requestCancel(cancel.taskID)'))
        handler = (ROOT / 'Apelind/Dispatch/AgentHandler.swift').read_text()
        reuse = section(handler, 'if let record = await host.registry.record(existing.task.taskID)',
                        'task: existing.task)), [])')
        self.assertIn('!record.state.isTerminal, !record.cancelRequested', reuse)
        self.assertIn('worker.agentTaskID == existing.task.taskID', reuse)

    def test_control_cancellation_cannot_reach_replacement_agent(self):
        host = (ROOT / 'Apelind/Session/SessionHost.swift').read_text()
        routing = section(host, 'private func routeCancellation(', 'func cancel<R: TaskCancelRequest>')
        self.assertLess(routing.index('record.kind != .agent || worker.agentTaskID == taskID'),
                        routing.index('worker.channel.sendControl(WorkerControl.cancel, taskID: taskID)'))
        self.assertIn('await registry.finish(taskID, .cancelled)', routing)

    def test_shared_agent_cancellation_is_not_gated_by_worker_role(self):
        handler = (ROOT / 'Apelind/Dispatch/AgentHandler.swift').read_text()
        host = (ROOT / 'Apelind/Session/SessionHost.swift').read_text()
        routing = section(host, 'private func routeCancellation(', 'func cancel<R: TaskCancelRequest>')
        self.assertNotIn('role != .agent', routing)
        for operation, following, kind in [('agentModelTest', 'agentModelActivate', 'modelTest'),
                                           ('agentModelActivate', 'agentSignIn', 'signIn'),
                                           ('agentSignIn', 'agentSignInRespond', 'signIn')]:
            with self.subTest(operation=operation):
                route = section(handler, f'case .{operation}:', f'case .{following}:')
                self.assertIn(f'kind: .{kind}, role: .agent, instance: credentialInstance', route)
        self.assertIn('workers.existing(role, instance: record.ownerKey)', routing)

    def test_timeout_preserves_order_of_final_events(self):
        host = (ROOT / 'Apelind/Dispatch/AgentHandler.swift').read_text()
        timeout = section(host, 'guard let reply = taken else {', 'if case let .failure(error) = reply.0.result')
        self.assertIn('host.workers.endAgent(session: id, task: task)', timeout)
        self.assertNotIn('registry.finish(', timeout)
        self.assertNotIn('registry.interrupt(', timeout)
        session = (ROOT / 'Apelind/Session/SessionHost.swift').read_text()
        self.assertIn('feed.send(.exit(worker))', session)
        exit_handler = section(session, 'case let .exit(worker):', 'await workers.configure(')
        self.assertLess(exit_handler.index('registry.ownerExited(role: worker.role, key: session, task: task)'),
                        exit_handler.index('AgentReportRelay.shared.interrupted(session: session, task: task'))
        self.assertLess(exit_handler.index('entry(session)?.task.taskID == task'),
                        exit_handler.index('self.toolHosts.closeAll('))

    def test_no_inline_working_state_reads_in_record_assignment(self):
        self.assertNotRegex(
            RUNTIME.read_text(),
            r"records\[[^\n]+\?\.summary\.isWorking\s*=\s*(?:self\.)?works\(",
        )

    def test_guard_rejects_original_crashing_expression(self):
        self.assertIsNone(separated_update("records[id]?.summary.isWorking = works(id)"))
        self.assertIsNotNone(separated_update(
            "let isWorking = works(id)\nrecords[id]?.summary.isWorking = isWorking"
        ))


if __name__ == "__main__":
    unittest.main()
