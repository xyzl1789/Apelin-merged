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
        self.assertIn("await reconcile(with: answer.sessions)", text)
        self.assertIn("await reconcile(with: [])", text)

    def test_open_loads_history_before_switching_task(self):
        block = section(RUNTIME.read_text(), "private func open(", "func prewarm(")
        self.assertLess(block.index("try await prepareEvents(id)"), block.index("guard let record = records[id]"))
        self.assertLess(block.index("try await prepareEvents(id)"), block.index("?.reopen(as:"))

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
