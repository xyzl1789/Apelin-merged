#!/usr/bin/env python3
"""项目会话恢复的生产源码接线检查；不代替 Swift 行为和真机验收。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text()


class WorkspaceSelectionContract(unittest.TestCase):
    def test_only_actual_open_records_selection(self):
        root = read('Apelin/Interface/Root/RootInterfaceController.swift')
        opening = root.split('private func open(_ chat: ChatSummary?, picked: Bool)', 1)[1].split('private func leaveGoneChat()', 1)[0]
        self.assertEqual(root.count('sidebar.rememberOpened(chat)'), 1)
        self.assertLess(opening.index('chatController.use(chat)'), opening.index('sidebar.rememberOpened(chat)'))
        sidebar = read('Apelin/Interface/Root/SidebarController.swift')
        refresh = sidebar.split('func refresh()', 1)[1].split('func startNewChat(', 1)[0]
        self.assertNotIn('chatSelection.remember', refresh)
        runtime_events = root.split('chatRuntime.onEventsChanged =', 1)[1].split('ChatWidgetPublisher.shared.attach', 1)[0]
        self.assertNotIn('rememberOpened', runtime_events)

    def test_switch_uses_memory_not_latest_message(self):
        sidebar = read('Apelin/Interface/Root/SidebarController.swift')
        switching = sidebar.split('private func switchWorkspace(', 1)[1].split('@objc private func projectsChanged', 1)[0]
        self.assertIn('let next = preferredChat', switching)
        self.assertNotIn('SidebarOrder.newest', switching)
        self.assertIn('onSelect?(next, false)', switching)
        preferred = sidebar.split('var preferredChat:', 1)[1].split('private lazy var tabs', 1)[0]
        self.assertIn('guard runtime.isLoaded', preferred)
        self.assertIn('in: runtime.summaries', preferred)
        self.assertNotIn('sessions.summaries', preferred)

    def test_identity_is_not_display_name_or_path(self):
        store = read('Apelin/Interface/Root/WorkspaceChatSelection.swift')
        self.assertIn('Self.prefix + "id." + projectID', store)
        self.assertIn('Self.prefix + "general"', store)
        self.assertIn('Self.prefix + "folder." + projectName', store)
        self.assertNotIn('displayTitle', store)
        self.assertNotIn('displayName', store)
        self.assertNotIn('Data(contentsOf:', store)
        self.assertNotIn('.jbroot-', store)
        # 逐键保存，不做整表读取后回写，损坏项目不会覆盖其他项目。
        self.assertNotIn('dictionary(forKey:', store)
        self.assertIn('defaults.set(chat.id.uuidString, forKey: primary)', store)

    def test_validate_ownership_and_migrate_early_link(self):
        store = read('Apelin/Interface/Root/WorkspaceChatSelection.swift')
        self.assertIn('chats.filter { $0.projectName == projectName }', store)
        self.assertIn('candidates.first(where: { $0.id == id })', store)
        self.assertIn('keys.insert(key(projectName: projectName, projectID: nil), at: 0)', store)
        self.assertIn('if savedKey != primary { remember(chat, projectID: projectID) }', store)
        self.assertIn('return SidebarOrder.newest(candidates)', store)
        self.assertNotIn('lastInteraction =', store)

    def test_launch_preserves_new_chat_and_explicit_link_priority(self):
        root = read('Apelin/Interface/Root/RootInterfaceController.swift')
        restoration = root.split('func restoreChatIfReady()', 1)[1].split('private func restore(', 1)[0]
        self.assertLess(restoration.index('if let link = pendingLink'), restoration.index('if let saved = Self.savedChatID'))
        self.assertLess(restoration.index('Preferences.launch == .newChat'), restoration.index('sidebar.preferredChat'))
        self.assertIn('sidebar.preferredChat ?? SidebarOrder.newest(chatRuntime.summaries)', restoration)

    def test_deletion_cleanup_is_only_after_confirmation_of_loss(self):
        sidebar = read('Apelin/Interface/Root/SidebarController.swift')
        self.assertIn('chatSelection.forget(id, projectName: project?.name, projectID: project?.projectID)', sidebar)
        self.assertIn('let deleted = await runtime.forgetDeletedProjects()', sidebar)
        self.assertIn('for name in deleted {', sidebar)
        delete = sidebar.split('try await runtime.deleteProject(summary.name)', 1)[1]
        self.assertIn('chatSelection.removeProject(named: summary.name, projectID: summary.projectID)', delete)

    def test_startup_keeps_remembered_empty_conversations(self):
        runtime = read('Apelin/Interface/Chats/ChatRuntime.swift')
        loading = runtime.split('func load(keeping selected: UUID?)', 1)[1].split('private func finishInitialReconciliation', 1)[0]
        self.assertIn('let remembered = WorkspaceChatSelection().rememberedIDs', loading)
        self.assertIn('!remembered.contains(record.summary.id)', loading)

    def test_project_link_uses_same_memory_policy(self):
        links = read('Apelin/Interface/Root/ChatLinkTarget.swift')
        project = links.split('private static func project(', 1)[1].split('private static func summary(', 1)[0]
        self.assertIn('WorkspaceChatSelection().preferred(', project)
        self.assertIn('projectID: project.projectID', project)
        self.assertNotIn('SidebarOrder.newest', project)
        self.assertIn('preferred.map(Destination.chat) ?? .newChat(project: project.name)', project)

    def test_swift_regression_is_wired_and_uses_isolated_defaults(self):
        tests = read('Tests/ChatTranscript/WorkspaceChatSelectionCheck.swift')
        self.assertIn('UserDefaults(suiteName: suite)', tests)
        self.assertIn('defer { defaults.removePersistentDomain(forName: suite) }', tests)
        self.assertIn('checkWorkspaceChatSelection()', read('Tests/ChatTranscript/main.swift'))
        harness = read('Scripts/test-chat-transcript.sh')
        self.assertIn('WorkspaceChatSelection.swift', harness)
        self.assertIn('WorkspaceChatSelectionCheck.swift', harness)


if __name__ == '__main__':
    unittest.main()
