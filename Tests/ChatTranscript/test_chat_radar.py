import unittest
from pathlib import Path


class RadarRemovalContract(unittest.TestCase):
    def test_title_click_only_opens_history(self):
        root = Path(__file__).resolve().parents[2]
        title = (root / 'Apelin/Interface/Chats/ChatTitleView.swift').read_text()
        controller = (root / 'Apelin/Interface/Chats/ChatController.swift').read_text()
        settings = (root / 'Apelin/Interface/Settings/ChatMotionController.swift').read_text()
        for source in (title, controller, settings):
            self.assertNotIn('ChatRadar', source)
            self.assertNotIn('radarSignals', source)
            self.assertNotIn('onRadar', source)
        for text in ('onTap?()', 'override func accessibilityActivate'):
            self.assertIn(text, title)
        self.assertIn('presentConversationHistory()', controller)
        self.assertNotIn('item(.radar)', settings)

    def test_runtime_events_have_no_radar_channel(self):
        root = Path(__file__).resolve().parents[2]
        runtime = (root / 'Apelin/Interface/Chats/ChatRuntime.swift').read_text()
        root_controller = (root / 'Apelin/Interface/Root/RootInterfaceController.swift').read_text()
        self.assertNotIn('radarChanged', runtime)
        self.assertNotIn('radarSignals', runtime)
        self.assertNotIn('refreshRadar', root_controller)

    def test_reconnect_snapshot_survives_chat_switch(self):
        root = Path(__file__).resolve().parents[2]
        controller = (root / 'Apelin/Interface/Chats/ChatController.swift').read_text()
        progress = (root / 'Apelin/Interface/Chats/ChatTaskProgress.swift').read_text()
        self.assertIn('taskDisplayCache', controller)
        self.assertIn('taskDisplayCache[previousID] = taskDisplay', controller)
        self.assertIn('taskDisplay.rebind(to: chat.id)', controller)
        self.assertIn('mutating func rebind(to id: UUID)', progress)


if __name__ == '__main__':
    unittest.main()
