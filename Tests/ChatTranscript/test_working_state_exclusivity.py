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
        update = separated_update(block)
        self.assertIsNotNone(update, "停止失败必须分开读取与写入工作态")
        self.assertLess(update.end(), block.index("records[id]?.run = .ended"))
        self.assertIn("stopContinuations[id] == continuation", block)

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
