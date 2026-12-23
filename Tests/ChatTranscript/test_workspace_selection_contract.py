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

    def test_launch_is_one_real_head_pass_and_never_needs_the_index(self):
        store = read('Apelin/Interface/Chats/ChatStore.swift')
        runtime = read('Apelin/Interface/Chats/ChatRuntime.swift')
        root = read('Apelin/Interface/Root/RootInterfaceController.swift')
        self.assertLess(root.index('chatRuntime.prefetchHeads()'), root.index('await chatRuntime.load(keeping:'))
        self.assertIn('if let launchHeads { return launchHeads }', runtime)
        self.assertEqual(runtime.count('store.load(readingEvents: false, sweepAttachments: false)'), 1)
        self.assertIn('let loaded = try await prefetchHeads().value', runtime)
        self.assertNotIn('deferredIDs', runtime + store)
        self.assertNotIn('awaitingHydration', read('Apelin/Interface/Chats/ChatController.swift'))
        loading = store.split('func load(readingEvents:', 1)[1].split('private func read(', 1)[0]
        for operation in ('readIndex(', 'persistIndex(', 'ChatEventsFile.read', 'makePreview('):
            self.assertNotIn(operation, loading)
        self.assertIn('catch RecordError.wrongIdentity', loading)
        decode = store.split('private func read(', 1)[1].split('private func migrate(', 1)[0]
        self.assertLess(decode.index('guard head.summary.id == id'), decode.index('if !readingEvents'))
        self.assertLess(decode.index('return (head.record(events: []), head.eventCount)'), decode.index('ChatEventsFile.read('))
        self.assertLess(decode.index('guard record.summary.id == id'), decode.index('try migrate('))

    def test_search_index_runs_after_presentation_and_does_not_publish_selection(self):
        root = read('Apelin/Interface/Root/RootInterfaceController.swift')
        self.assertLess(root.index('sidebar.refresh()'), root.index('if hasAppeared { chatRuntime.startSearchIndexIfNeeded() }'))
        appeared = root.split('override func viewDidAppear(', 1)[1].split('private dynamic func enteredForeground', 1)[0]
        self.assertIn('chatRuntime.startSearchIndexIfNeeded()', appeared)
        runtime = read('Apelin/Interface/Chats/ChatRuntime.swift')
        launch = runtime.split('func startSearchIndexIfNeeded()', 1)[1].split('func searchPreview(', 1)[0]
        self.assertIn('guard isLoaded, !startedSearchIndex', launch)
        self.assertIn('self.records[id] != nil && self.unloadedEvents.contains(id)', launch)
        self.assertNotIn('onChange?', launch)
        for page in ('ChatHistorySheetController', 'SidebarSessionsController'):
            source = read(f'Apelin/Interface/Root/{page}.swift')
            self.assertIn('ChatRuntime.searchPreviewsChanged', source)
            self.assertIn('source === runtime, !query.isEmpty', source)
        publisher = read('Apelin/Widgets/ChatWidgetPublisher.swift')
        home = publisher.split('func refreshHomePreviews(', 1)[1].split('private dynamic func publish()', 1)[0]
        self.assertIn('publishHome(', home)
        self.assertNotIn('chatsChanged()', home)
        self.assertNotIn('showActivity(', home)

    def test_background_index_never_overwrites_new_events_or_resurrects_deletions(self):
        store = read('Apelin/Interface/Chats/ChatStore.swift')
        self.assertEqual(store.count('readIndex(in:'), 1)
        refresh = store.split('func refreshSearchIndex(', 1)[1].split('private static func fileStamp(', 1)[0]
        for token in ('Task.detached(priority: .utility)', 'Self.readIndex(in: directory)',
                      'entry.id == id', 'entry.eventsMtime == stamp.mtime', 'entry.eventsSize == stamp.size',
                      'current == stamp', 'revisions[id] != Int.max', '!changedWhileIndexing.contains(id)'):
            self.assertIn(token, refresh)
        self.assertLess(refresh.index('await receive(hits)'), refresh.index('Self.makePreview('))
        self.assertNotIn('written[id]', refresh)
        save = store.split('func save(\n', 1)[1].split('func note(eventsOnDisk', 1)[0]
        self.assertLess(save.index('guard writesEvents else'), save.index('changedWhileIndexing.insert(id)'))
        self.assertNotIn('readIndex(', save)
        self.assertIn('revisions[id] = Int.max', store)

    def test_first_paint_uses_real_activity_not_a_placeholder(self):
        sidebar = read('Apelin/Interface/Root/SidebarController.swift')
        refreshing = sidebar.split('private func refreshWorkspaces()', 1)[1].split('private let workspacesPage', 1)[0]
        self.assertIn('guard hasLoadedProjects, let runtime, runtime.isLoaded', refreshing)
        self.assertIn(r'ChatWorkspaceActivity(runtime.records.values.map(\.summary))', refreshing)
        self.assertIn('if !runtime.isReconciled { current.running.removeAll() }', refreshing)
        self.assertNotIn('workspacePreview', sidebar)
        self.assertNotIn('runtime?.summaries ?? []', sidebar)
        self.assertNotIn('Data(contentsOf:', refreshing)
        self.assertNotIn('UserDefaults', refreshing)
        summary = read('Apelin/Interface/Chats/ChatSummary.swift')
        interaction = summary.split('func includeInteraction(', 1)[1].split('init(_ chats:', 1)[0]
        self.assertIn('chat.lastInteraction', interaction)
        self.assertNotIn('running', interaction)
        page = read('Apelin/Interface/Root/SidebarWorkspacesController.swift')
        sessions = read('Apelin/Interface/Root/SidebarSessionsController.swift')
        initial = page.split('override func viewDidLoad()', 1)[1].split('func showProjectsUnavailable()', 1)[0]
        self.assertNotIn('LoadingView', page + sessions)
        self.assertNotIn('applyFirst(', initial)
        self.assertIn('dataSource.applyFirst(snapshot, to: tableView)', sessions)
        self.assertIn('dataSource.applyFirst(snapshot, to: tableView)', page)
        self.assertIn('if leftTime != rightTime { return leftTime > rightTime }', page)
        self.assertIn('guard let row = dataSource.itemIdentifier(for: indexPath)', page)

    def test_early_taps_wait_for_the_real_directory(self):
        sidebar = read('Apelin/Interface/Root/SidebarController.swift')
        switching = sidebar.split('private func switchWorkspace(', 1)[1].split('@objc private func projectsChanged', 1)[0]
        early = switching.split('guard runtime.isLoaded else {', 1)[1].split('}', 1)[0]
        self.assertIn('pendingPick.record(', early)
        self.assertIn('return', early)
        self.assertNotIn('onSelect?', early)
        self.assertNotIn('startNewChat', early)
        self.assertLess(switching.index('pendingPick.record('), switching.index('guard summary?.name'))
        self.assertIn('ready: hasLoadedProjects && runtime.isLoaded', sidebar)
        self.assertEqual(sidebar.count('switchWorkspace(to: nil)'), 1)
        self.assertEqual(sidebar.count('leaveDeletedWorkspace()'), 3)
        root = read('Apelin/Interface/Root/RootInterfaceController.swift')
        restoration = root.split('func restoreChatIfReady()', 1)[1].split('private func restore(', 1)[0]
        take = restoration.index('let launchPick = sidebar.takeLaunchPick()')
        self.assertLess(restoration.index('if let link = pendingLink'), take)
        self.assertLess(restoration.index('if let interrupted = previousOpeningInterrupted'), take)
        self.assertIn('Preferences.launch == .newChat, launchPick == .none', restoration)
        self.assertLess(restoration.index('switch launchPick'), restoration.index('if let saved = Self.savedChatID'))
        picked = restoration.split('case .restore:', 1)[1].split('case .unavailable:', 1)[0]
        self.assertLess(picked.index('restoredChat = true'), picked.index('open(sidebar.preferredChat'))
        self.assertNotIn('SidebarOrder.newest', picked)

    def test_partial_listing_cannot_reset_memory_or_create_a_chat(self):
        selection = read('Apelin/Interface/Root/WorkspaceChatSelection.swift')
        self.assertLess(selection.index('guard listComplete else { return nil }'), selection.index('defaults.removeObject(forKey: savedKey)'))
        runtime = read('Apelin/Interface/Chats/ChatRuntime.swift')
        self.assertIn('isChatListComplete = loaded.unreadable.isEmpty && !loaded.skippedRecord', runtime)
        links = read('Apelin/Interface/Root/ChatLinkTarget.swift')
        self.assertIn('guard preferred != nil || runtime.isChatListComplete else { return nil }', links)
        root = read('Apelin/Interface/Root/RootInterfaceController.swift')
        restoration = root.split('func restoreChatIfReady()', 1)[1].split('private func restore(', 1)[0]
        self.assertLess(restoration.index('else if !chatRuntime.isChatListComplete'), restoration.index('SidebarOrder.newest'))
        opening = root.split('private func open(_ chat: ChatSummary?, picked: Bool)', 1)[1].split('sidebar.highlight(chat)', 1)[0]
        self.assertIn('guard chatRuntime.isLoaded else { return }', opening)
        self.assertIn('if isDrawer, chatRuntime.isChatListComplete', opening)
        sessions = read('Apelin/Interface/Root/SidebarSessionsController.swift')
        self.assertIn('guard runtime?.isLoaded == true', sessions)
        self.assertIn('newChatButton.isEnabled = false', sessions)
        self.assertIn('newChatButton.isEnabled = true', sessions)
        self.assertIn('Unable to Load Chats', sessions)

    def test_wait_for_manual_selection_also_guards_layout_and_imports(self):
        root = read('Apelin/Interface/Root/RootInterfaceController.swift')
        layout = root.split('override func viewDidLayoutSubviews()', 1)[1].split('private dynamic func layoutColumns()', 1)[0]
        self.assertLess(layout.index('guard !awaitingChatSelection, chatRuntime.isChatListComplete'), layout.index('sidebar.startNewChat'))
        delivery = root.split('private func deliverPendingFiles(', 1)[1].split('private let previousOpeningInterrupted', 1)[0]
        self.assertLess(delivery.index('!awaitingChatSelection'), delivery.index('pendingInbox.removeAll()'))
        self.assertLess(delivery.index('!awaitingChatSelection'), delivery.index('pendingFiles.removeAll()'))
        opened = root.split('private func open(_ chat: ChatSummary?, picked: Bool)', 1)[1].split('private func leaveGoneChat()', 1)[0]
        self.assertLess(opened.index('chatController.use(chat)'), opened.index('deliverPendingFiles(alreadyOpened: true)'))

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
