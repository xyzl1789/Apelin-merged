"""防止普通排队被计划模式或共享工作流开关劫持。"""
from pathlib import Path
import unittest

CHAT = Path(__file__).resolve().parents[2] / 'Apelin/Interface/Chats'
SETTINGS = (CHAT / 'Composer/WorkflowSettings.swift').read_text()
PAGE = (CHAT / 'ChatController.swift').read_text()
RUNTIME = (CHAT / 'ChatRuntime.swift').read_text()


class WorkflowQueue(unittest.TestCase):
    def test_explicit_per_chat(self):
        self.assertIn('"workflow.enabled.chat." + id.uuidString', SETTINGS)
        self.assertIn('settings.enabled = defaults.bool(forKey: enabledKey(id))', SETTINGS)
        self.assertIn('WorkflowSettings.setEnabled(enabled, for: id)', PAGE)
        self.assertNotIn('WorkflowSettings(enabled: true', PAGE)
        self.assertIn('WorkflowSettings.forget(reused.summary.id)', RUNTIME)
        self.assertIn('WorkflowSettings.forget(id)', RUNTIME)

    def test_busy_ordinary_turn_queues(self):
        route = SETTINGS.split('func route(', 1)[1].split('func resolvedStages', 1)[0]
        self.assertLess(route.index('if active { return .blocked }'), route.index('if working || !enabled { return .ordinary }'))
        self.assertLess(route.index('return .ordinary'), route.index('return .workflow'))
        self.assertIn('settings.route(active: workflowActive(chat.id), working: working)', PAGE)
        ordinary = PAGE.split('switch settings.route(', 1)[1].split('case .ordinary:', 1)[1].split('case .workflow:', 1)[0]
        self.assertIn('submitMessage(draft, workflow: nil', ordinary)

    def test_real_workflow_only(self):
        self.assertIn('return status.phase != "ended"', PAGE)
        start = PAGE.split('private func startWorkflow(', 1)[1].split('private func submitMessage(', 1)[0]
        self.assertIn('guard !workflowActive(chat.id) else {\n            presentNotice', start)
        self.assertNotIn('guard canChangeWorkflow(chat.id) else', start)
        self.assertIn('page.canChangeWorkflow(chat.id) && settings.matches(', start)


if __name__ == '__main__':
    unittest.main()
