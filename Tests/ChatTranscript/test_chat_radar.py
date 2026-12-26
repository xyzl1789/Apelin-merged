import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CHATS = ROOT / 'Apelin/Interface/Chats'


class ConversationCenterContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.controller = (CHATS / 'ChatController.swift').read_text()
        cls.runtime = (CHATS / 'ChatRuntime.swift').read_text()
        cls.title = (CHATS / 'ChatTitleView.swift').read_text()
        cls.sheet = (ROOT / 'Apelin/Interface/Root/ChatHistorySheetController.swift').read_text()

    def test_radar_and_history_open_the_same_sheet(self):
        self.assertIn('titleView.onTap = { [weak self] in self?.presentConversationHistory()', self.controller)
        self.assertIn('radar.onRadar = { [weak self] in self?.presentConversationCenter(.radar)', self.controller)
        self.assertIn('radar.onGalaxy = { [weak self] in self?.presentConversationCenter(.galaxy)', self.controller)
        self.assertIn('[more, radarBarButtonItem, liveActivityPinButton]', self.controller)
        root = (CHATS.parent / 'Root/RootInterfaceController.swift').read_text()
        self.assertIn('trailing.insert(searchItem, at: radarIndex)', root)
        self.assertIn('presentConversationCenter(.history)', self.controller)
        self.assertEqual(self.controller.count('ChatHistorySheetController('), 1)
        self.assertNotIn('ChatRadarController', self.controller)
        self.assertIn('self.runtime.summary(id)', self.controller)
        self.assertIn('self.onSelectHistoryChat?(summary)', self.controller)
        radar = (CHATS / 'ChatRadar.swift').read_text()
        self.assertNotIn('radar.frame.contains', self.title)
        self.assertIn('override func accessibilityActivate', self.title)
        self.assertIn('UIAccessibilityCustomAction', radar)
        self.assertIn('tap.require(toFail: hold)', radar)
        self.assertIn('override func accessibilityActivate', radar)

    def test_history_search_survives_tab_switches_and_updates(self):
        for text in ('allChats || summary.projectName == currentProjectName', 'summary.displayTitle.range',
                     'project.range', 'runtime.searchPreview(for: summary.id).range', '.caseInsensitive',
                     '.diacriticInsensitive', 'ChatRuntime.searchPreviewsChanged', 'page == .history'):
            self.assertIn(text, self.sheet)
        self.assertIn('showingRadar ? signals[summary.id] != nil : matchesHistory(summary)', self.sheet)
        switch = self.sheet.split('private func applyPage()', 1)[1].split('func previewsChanged(', 1)[0]
        self.assertIn('searchBar.isHidden = page == .radar', switch)
        self.assertIn('scope.isHidden = page == .radar', switch)
        for text in ('query =', 'allChats =', 'searchBar.text =', 'scope.selectedSegmentIndex ='):
            self.assertNotIn(text, switch)

    def test_history_search_controls_are_wired_and_clearable(self):
        self.assertIn('UIStackView(arrangedSubviews: [searchBar, scope])', self.sheet)
        self.assertIn('searchBar.delegate = self', self.sheet)
        self.assertIn('self.allChats = self.scope.selectedSegmentIndex == 1', self.sheet)
        self.assertIn('guard !query.isEmpty else { return true }', self.sheet)
        change = self.sheet.split('textDidChange searchText: String)', 1)[1].split('}', 1)[0]
        self.assertIn('query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)', change)
        self.assertIn('reload()', change)
        preview = self.sheet.split('func previewsChanged(', 1)[1].split('func matchesHistory(', 1)[0]
        self.assertIn('source === runtime', preview)
        self.assertIn('page == .history', preview)
        self.assertIn('reload()', preview)

    def test_real_waiting_cards_take_priority_and_are_not_replayed(self):
        status = self.runtime.split('func radarState(', 1)[1].split('func pendingApproval(', 1)[0]
        self.assertIn('record.replay == nil', status)
        self.assertIn('record.run != .stopping', status)
        self.assertIn('record.run != .ended', status)
        self.assertLess(status.index('pendingApproval(in: id)'), status.index('record.summary.isWorking'))
        self.assertLess(status.index('pendingApproval(in: id)'), status.index('record.isSending'))
        self.assertIn('request.question == nil ? .approval : .question', status)
        self.assertIn('pendingWorkflowApproval(in: id)', status)
        self.assertIn('runtime.pendingWorkflowApproval(in: id)', self.controller)
        self.assertNotIn('loadHistory(', status)
        self.assertNotIn('transcript(', status)
        self.assertLess(self.sheet.index('title: String(localized: "Needs Input")'),
                        self.sheet.index('title: String(localized: "In Progress")'))

    def test_badge_counts_only_other_pending_conversations(self):
        root = (ROOT / 'Apelin/Interface/Root/RootInterfaceController.swift').read_text()
        self.assertIn('changed: Set(changes.keys)', root)
        self.assertIn('chatController.refreshConversationCenter()', root)
        update = self.controller.split('func refreshConversationCenter(', 1)[1].split('func presentConversationHistory()', 1)[0]
        self.assertEqual(update.count('where id != current'), 2)
        self.assertIn('radarStates.values.filter { $0 != .working }.count', update)
        self.assertIn('conversationSheet?.update(radarStates', update)
        self.assertNotIn('ChatMotion.enabled(.radar)', update)
        self.assertNotIn('runtime.summaries', update)

    def test_static_icon_and_badge_do_not_require_motion(self):
        radar = (CHATS / 'ChatRadar.swift').read_text()
        settings = (ROOT / 'Apelin/Interface/Settings/ChatMotionController.swift').read_text()
        self.assertIn('item(.radar)', settings)
        self.assertIn('marker.isHidden = waiting == 0', radar)
        self.assertIn('waiting > 99 ? "99+" : String(waiting)', radar)
        self.assertLess(radar.index('marker.text ='), radar.index('ChatMotion.allows(.radar)'))
        self.assertIn('beam.removeAnimation(forKey: "sweep")', radar)
        self.assertNotIn('radar.isHidden', self.title)
        self.assertIn('let active = canSweep && !signals.isEmpty', radar)
        self.assertIn('ChatBarMotion.orbit(beam, duration: period)', radar)
        self.assertIn('shown && window != nil', radar)
        self.assertIn('if !canSweep { stopSweep() }', radar)
        self.assertIn('radar.shown = false', self.controller)

    def test_only_the_composer_workflow_shortcut_is_removed(self):
        editor = (CHATS / 'Composer/Input/ComposerInputView.swift').read_text()
        layout = (CHATS / 'Composer/Input/ComposerInputView+Layout.swift').read_text()
        for text in ('workflowButton', 'setWorkflowMode', 'refreshWorkflowMode'):
            self.assertNotIn(text, self.controller + editor + layout)
        self.assertIn('rewriteButton.frame', layout)
        for text in ('items.insert(self.workflowMenu(', 'items.insert(self.modelGroupAction()',
                     'next.modelMode = multi ? .multi : .single', 'let key = projectKey ?? globalKey',
                     'self.canChangeWorkflow(id)', 'items.insert(UIMenu(options: .displayInline, children: modes)'):
            self.assertIn(text, self.controller)

    def test_reconnect_snapshot_survives_chat_switch(self):
        progress = (CHATS / 'ChatTaskProgress.swift').read_text()
        self.assertIn('taskDisplayCache', self.controller)
        self.assertIn('taskDisplayCache[previousID] = taskDisplay', self.controller)
        self.assertIn('taskDisplay.rebind(to: chat.id)', self.controller)
        self.assertIn('mutating func rebind(to id: UUID)', progress)


if __name__ == '__main__':
    unittest.main()
