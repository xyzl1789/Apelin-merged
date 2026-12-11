#!/usr/bin/env python3
"""批准面板接线回归；实际 Swift 行为测试在 DuplicateApprovalCheck 中。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ApprovalPresentationContract(unittest.TestCase):
    def test_both_ui_paths_use_current_request_not_model_turn(self):
        text = (ROOT / "Apelin/Interface/Chats/ChatController.swift").read_text()
        calls = [line for line in text.splitlines() if "showApproval(" in line]
        self.assertFalse(any("runsTurn" in line for line in calls))
        self.assertEqual(sum("runtime.pendingApproval(" in line for line in calls), 2)
        # 即使正文不变，任务停止或失效也必须刷新面板。
        start = text.index("quietWatch.wake(at: transcript.quietDeadline)")
        update = text.index("showApproval(runtime.pendingApproval(", start)
        conditional = text.index("if summary.isWorking != chat.isWorking", start)
        self.assertLess(update, conditional)
        self.assertIn("canSteer: runtime.runsTurn(chat.id)", text)

    def test_runtime_maps_the_selected_original_id(self):
        text = (ROOT / "Apelin/Interface/Chats/ChatRuntime.swift").read_text()
        block = text.split("func pendingApproval(", 1)[1].split("func runsTurn(", 1)[0]
        self.assertIn("pendingApprovalID(isFollowed: readers[id] != nil)", block)
        self.assertIn("$0.role.needsApproval && current.approvalIDs[$0.id] == approvalID", block)
        turn = text.split("func runsTurn(", 1)[1].split("private func send(", 1)[0]
        self.assertIn("current.isWorking || current.isCompacting", turn)
        self.assertNotIn("pendingApproval", turn)

    def test_behavior_regression_remains_in_existing_harness(self):
        tests = (ROOT / "Tests/ChatTranscript/DuplicateApprovalCheck.swift").read_text()
        self.assertIn("checkPrePromptApprovalSelection()", tests)
        for required in ["plugin_hook_BeforePrompt", "SessionReplay(of:", "ChatRunState.stopping",
                         "!transcript.isWorking && !transcript.isCompacting", 'for decision in ["approve", "deny"]']:
            self.assertIn(required, tests)
        self.assertIn("checkDuplicateApprovals()", (ROOT / "Tests/ChatTranscript/main.swift").read_text())
        self.assertIn("DuplicateApprovalCheck.swift", (ROOT / "Scripts/test-chat-transcript.sh").read_text())


if __name__ == "__main__":
    unittest.main()
