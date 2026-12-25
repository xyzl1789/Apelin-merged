"""模型组会话边界的源码契约；运行时行为由 Swift 和真机测试覆盖。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
CHAT = ROOT / 'Apelin/Interface/Chats'
STORE = (CHAT.parent / 'Settings/Accounts/ModelGroupStore.swift').read_text()
RUNTIME = (CHAT / 'ChatRuntime.swift').read_text()


class GroupScope(unittest.TestCase):
    def test_isolation(self):
        self.assertIn('scopedPrefix + id.uuidString', STORE)
        self.assertNotIn('forKey: selectedKey', STORE)
        self.assertIn('defaults.string(forKey: selectionKey(conversationID))', STORE)
        self.assertIn('ModelGroupStore.select(group, for: id)', (CHAT / 'ChatController.swift').read_text())
        for file in ['ChatActions.swift', 'ManualCompaction.swift']:
            self.assertIn('ModelGroupStore.select(nil, for: id)', (CHAT / file).read_text())
        self.assertNotIn('composerSingleModelCommitted', (CHAT / 'Composer/ComposerModelSelection.swift').read_text())

    def test_seed_once(self):
        self.assertIn('guard defaults.object(forKey: key) == nil', STORE)
        self.assertIn('group?.id ?? ""', STORE)
        branch = RUNTIME.split('func fork(', 1)[1]
        self.assertLess(branch.index('let branchGroupID'), branch.index('await '))
        self.assertIn('ModelGroupStore.seed(branchGroupID, for: newID)', branch)
        self.assertIn('ModelGroupStore.seed(initialModelGroupID, for: record.summary.id)', RUNTIME)
        self.assertIn('event.payload?["initialModelGroupID"]', RUNTIME)
        self.assertIn('initialModelGroupID: session.initialModelGroupID', RUNTIME)
        self.assertIn('initialModelGroupID: session.initialModelGroupID', (CHAT.parent / 'Root/ChatLinkTarget.swift').read_text())

    def test_queue_snapshot(self):
        submit = RUNTIME.split('func submit(_ draft:', 1)[1]
        self.assertLess(submit.index('ModelGroupStore.snapshot(ModelGroupStore.selected(for: id))'), submit.index('await predecessor'))
        self.assertIn('pending: pending, group: group, workflow: workflow', submit)
        self.assertIn('request.modelGroup = group', submit)


if __name__ == '__main__':
    unittest.main()
