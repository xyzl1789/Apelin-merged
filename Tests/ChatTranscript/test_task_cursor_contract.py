#!/usr/bin/env python3
"""会话任务切换与越界游标恢复的源级约束；不替代 Swift 或真机验收。"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RUNTIME = ROOT / "Apelin/Interface/Chats/ChatRuntime.swift"
STORE = ROOT / "Apelin/Interface/Chats/ChatStore.swift"
REGISTRY = ROOT / "Apelind/Session/TaskRegistry.swift"


def section(text, start, end):
    return text.split(start, 1)[1].split(end, 1)[0]


class TaskCursorContract(unittest.TestCase):
    def test_reconcile_loads_history_before_switching_task(self):
        text = RUNTIME.read_text()
        block = section(text, "private func reconcile(with", "private func adopt(")
        self.assertRegex(block.split("{", 1)[0], r"\basync\b")
        self.assertLess(block.index("try await prepareEvents("), block.index("?.reopen(as:"))
        self.assertIn("current.task == record.task", block)
        self.assertIn("current.sessionID == session.sessionID", block)
        self.assertIn("let starting = records.mapValues { ($0.sessionID, $0.task) }", text)
        for sessions in ("answer.sessions", "[]"):
            self.assertIn(f"await reconcile(with: {sessions}, starting: starting, epoch: epoch)", text)
        self.assertIn("start.0 == record.sessionID, start.1 == record.task", block)
        resume = block[block.index("try await prepareEvents("):block.index("?.reopen(as:")]
        for guard in ("reconciliationEpoch == epoch", "opening[record.summary.id] == nil",
                      "current.task == record.task", "current.sessionID == session.sessionID"):
            self.assertIn(guard, resume)

    def test_launch_only_reclaims_after_successful_history_read(self):
        load = section(RUNTIME.read_text(), 'for record in loaded.records {', 'let remembered = WorkspaceChatSelection()')
        pending = section(load, 'if record.sending != nil {', '} catch {')
        self.assertLess(pending.index('do {'), pending.index('try await prepareEvents(id)'))
        self.assertLess(pending.index('try await prepareEvents(id)'), pending.index('?.reclaimUnsent(folder: .app)'))
        self.assertLess(pending.index('?.reclaimUnsent(folder: .app)'), pending.index('persist(id, urgent: true)'))
        self.assertRegex(load, r'\} catch \{\s*onError\?\(error\)\s*\}\s*\}\s*\}\s*\} catch')

    def test_open_loads_history_before_switching_task(self):
        block = section(RUNTIME.read_text(), "private func open(", "func prewarm(")
        self.assertLess(block.index("try await prepareEvents(id)"), block.index("guard let record = records[id]"))
        self.assertLess(block.index("try await prepareEvents(id)"), block.index("?.reopen(as:"))

    def test_only_open_owner_may_skip_prompt(self):
        text = RUNTIME.read_text()
        sending = section(text, 'private func send(', 'func setRunMode(')
        opening = section(text, 'private func open(', 'func prewarm(')
        self.assertNotIn('canInlinePrompt', sending)
        self.assertIn('let (opened, sentWithOpen) = try await open(', sending)
        self.assertLess(sending.index('if !sentWithOpen {'), sending.index('AgentPromptRequest('))
        waiting = 'return (try await pending.value, false)'
        self.assertEqual(opening.count(waiting), 2)
        self.assertLess(opening.index(waiting), opening.index('try await prepareEvents(id)'))
        self.assertLess(opening.index('guard sender?.isWithdrawn != true'), opening.rindex(waiting))
        self.assertLess(opening.rindex(waiting), opening.index('let prompt = isFreshSession'))
        self.assertIn('messageID: prompt == nil ? nil : sender?.draft', opening)
        self.assertIn('return (result, prompt != nil)', opening)
        shared = section(opening, 'let pending = Task<AgentOpenResponse, Error> {', 'opening[id] = pending')
        self.assertLess(shared.index('?.reopen(as: result.task)'), shared.index('follow(id, task: result.task)'))
        self.assertLess(shared.index('follow(id, task: result.task)'), shared.index('return result'))

    def test_snapshot_precedes_long_poll_and_retries_after_cursor_repair(self):
        runtime = RUNTIME.read_text()
        follow = section(runtime, 'private func follow(', 'private func takeMissedEnd(')
        self.assertLess(follow.index('var needsSnapshot = true'), follow.index('while !Task.isCancelled'))
        self.assertRegex(follow, r'if needsSnapshot \{\s*batch = try await .*attach\(task, afterSeq: cursor, waitMilliseconds: 0\)\s*\} else \{\s*batch = try await .*attach\(task, afterSeq: cursor\)')
        repair = follow.index('?.recoverReplayIfAhead(of: batch)')
        self.assertLess(follow.index('batch.taskID == task.taskID'), repair)
        self.assertIn('needsSnapshot = true', follow[repair:follow.index('continue', repair)])
        self.assertLess(follow.index('continue', repair), follow.index('needsSnapshot = false'))
        self.assertLess(follow.index('needsSnapshot = false'), follow.index('?.take(batch.events)'))

    def test_interactive_history_load_preempts_only_speculative_reads(self):
        text = RUNTIME.read_text()
        loads = section(text, "private enum EventLoadPriority", "/// 尚未准备好的页面")
        self.assertIn("case background", loads)
        self.assertIn("case interactive", loads)
        self.assertIn("existing.task.cancel()", loads)
        self.assertIn("reader.cancel()", loads)
        self.assertIn("eventLoads[id]?.token == token", loads)
        self.assertIn("func warmRecentEvents(limit: Int = 1)", text)
        self.assertIn("priority == .interactive ? 2 : 1", loads)

    def test_ruler_jump_prepares_off_main_and_revalidates_before_install(self):
        text = RUNTIME.read_text()
        jump = section(text, 'func prepareRulerJump(', 'func historyRows(')
        worker = section(jump, 'Task.detached(', 'let result = await')
        self.assertIn('ChatRuntime.foldPage(', worker)
        self.assertNotIn('records[', worker)
        self.assertNotIn('displayRows(', worker)
        self.assertIn('worker.cancel()', jump)
        acceptance = section(jump, 'await worker.value', 'readingPage = page')
        for guard in ('!Task.isCancelled', 'current.window(around: target) == window',
                      'current.revision == page.revision', 'current.offsets(for: window) == page.range',
                      'page.titles.allSatisfy'):
            self.assertIn(guard, acceptance)

    def test_reader_gestures_supersede_older_jumps(self):
        text = (RUNTIME.parent / 'ChatController.swift').read_text()
        for method in ('scrollViewWillBeginDragging', 'beginRulerScrub', 'leaveHistoryWindow',
                       'viewWillDisappear', 'use', 'yourMessagesRotor'):
            block = section(text, f'func {method}(', '\n    }')
            self.assertIn('cancelRulerJump()', block, method)
        settle = section(text, 'func settleRuler(', 'func showRulerEntry(')
        self.assertLess(settle.index('let target = messageRuler.entries[index].id'), settle.index('await runtime.prepareRulerJump'))
        after = settle.split('await runtime.prepareRulerJump', 1)[1]
        self.assertLess(after.index('!Task.isCancelled'), after.index('showRulerEntry(target)'))
        self.assertLess(after.index('chat?.id == chatID'), after.index('showRulerEntry(target)'))
        self.assertNotIn('entries[index]', after)

    def test_lineage_cache_is_derived_private_and_invalidated(self):
        events = (ROOT / "Apelin/Interface/Chats/ChatEventsFile.swift").read_text()
        for text in (
            "static func cachedScan(",
            "saved.stamp == stamp",
            "removeScanCache(for: id, in: folder)",
            "O_EXCL | O_NOFOLLOW",
            "S_IRUSR | S_IWUSR",
            "FileStamp(source) == stamp",
        ):
            self.assertIn(text, events)
        runtime = RUNTIME.read_text()
        self.assertIn("ChatEventsFile.cachedScan(", runtime)

    def test_repair_is_task_scoped_and_preserves_user_data(self):
        text = STORE.read_text()
        self.assertIn("mutating func recoverReplayIfAhead(of batch: TaskEventBatch)", text)
        block = section(text, "mutating func recoverReplayIfAhead(of batch: TaskEventBatch)", "/// The task this replay")
        for guard in ["task?.taskID == batch.taskID", "replay == nil", "batch.snapshotLastSeq", "cursor > latest", "!events.isEmpty"]:
            self.assertIn(guard, block)
        self.assertIn("replay = SessionReplay(of: events)", block)
        for forbidden in ["events =", "events.remove", "sending =", "draft =", "submit(", "send("]:
            self.assertNotIn(forbidden, block)

    def test_follow_repairs_before_filtering_the_batch(self):
        block = section(RUNTIME.read_text(), "private func follow(", "private func takeMissedEnd(")
        repair = block.index("recoverReplayIfAhead(of: batch)")
        take = block.index("?.take(batch.events)")
        self.assertLess(repair, take)
        self.assertIn("persist(id, urgent: true)", block[repair:take])
        self.assertIn("continue", block[repair:take])

    def test_host_reports_actual_agent_tail_not_requested_cursor(self):
        block = section(REGISTRY.read_text(), "func attach(", "func lastEvent(")
        self.assertRegex(block, r"snapshotLastSeq:\s*(?:\([^\n]+\)|[^\n]+)\? current\.lastSeq : nil")
        self.assertIn("current.kind == .agent", block)
        self.assertIn("budgets[id] != nil", block)

    def test_swift_regression_covers_existing_corrupt_head(self):
        text = (ROOT / "Tests/ChatTranscript/ReplayEndCheck.swift").read_text()
        self.assertIn("recoverReplayIfAhead(of:", text)
        self.assertIn("94_224", text)
        self.assertIn("87_601", text)
        self.assertIn("takeEchoed(by:", text)
        self.assertIn("snapshotLastSeq: nil", text)


if __name__ == "__main__":
    unittest.main()
