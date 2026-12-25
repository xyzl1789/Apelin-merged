#!/usr/bin/env python3
"""批准面板接线回归；实际 Swift 行为测试在 DuplicateApprovalCheck 中。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ApprovalPresentationContract(unittest.TestCase):
    def test_ui_paths_use_current_request_not_model_turn(self):
        text = (ROOT / "Apelin/Interface/Chats/ChatController.swift").read_text()
        calls = [line for line in text.splitlines() if "showApproval(" in line]
        self.assertFalse(any("runsTurn" in line for line in calls))
        self.assertIn("showApproval(chat.flatMap { runtime.pendingApproval(in: $0.id) })", text)
        # 状态栏与面板共用本次选中的请求，正文未变也必须刷新。
        selected = text.index("let request = runtime.pendingApproval(in: chat.id)")
        status = text.index("refreshTaskStatus(for: chat.id, transcript: transcript, request: request)", selected)
        start = text.index("quietWatch.wake(at: transcript.quietDeadline)", status)
        update = text.index("showApproval(request)", start)
        conditional = text.index("if summary.isWorking != chat.isWorking", start)
        self.assertLess(update, conditional)
        self.assertIn("canSteer: runtime.runsTurn(chat.id)", text)
        failed = text.split("private func approvalFailed(", 1)[1].split("private func askForOwnAnswer(", 1)[0]
        self.assertIn("guard chat?.id == chatID else { return }", failed)
        self.assertIn("failure.code == .notFound, failure.reason == .approvalNotPending", failed)
        self.assertIn("showApproval(runtime.pendingApproval(in: chatID))", failed)
        self.assertEqual(text.count("approvalFailed(error, in: chatID)"), 2)

    def test_only_authoritative_expiry_for_original_task_removes_a_card(self):
        text = (ROOT / "Apelin/Interface/Chats/ChatRuntime.swift").read_text()
        submit = text.split("func approve(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("pendingApproval(in: id)?.id == messageID", submit)
        self.assertIn("expectedTask: task.taskID", submit)
        # 暂时断线、普通 notFound 和无效答案都不能回收卡片。
        self.assertEqual(submit.count("catch "), 1)
        gate = submit.index("catch let error as ApelinError where error.code == .notFound && error.reason == .approvalNotPending")
        match = submit.index("records[id]?.sessionID == sessionID, records[id]?.task == task", gate)
        original = submit.index("transcript(id).approvalIDs[messageID] == approvalID", match)
        self.assertLess(original, submit.index("expiredCards[id]?.ids.insert(approvalID)"))
        self.assertIn("throw error", submit[original:])

    def test_runtime_maps_the_selected_original_id(self):
        text = (ROOT / "Apelin/Interface/Chats/ChatRuntime.swift").read_text()
        block = text.split("func pendingApproval(", 1)[1].split("func runsTurn(", 1)[0]
        self.assertIn("readerTasks[id] == task", block)
        self.assertIn("expired?.task == task", block)
        self.assertIn("record.pendingApprovalID(isFollowed: readers[id] != nil, excluding: excluded)", block)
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
