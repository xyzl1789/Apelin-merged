import unittest
from pathlib import Path

UI = Path(__file__).resolve().parents[2] / 'Apelin/Interface'
CHATS = UI / 'Chats'


class RadarContract(unittest.TestCase):
    def test_uses_followed_signals_not_transcripts(self):
        runtime = (CHATS / 'ChatRuntime.swift').read_text()
        signals = runtime.split('func radarSignals', 1)[1].split('var onEventsChanged', 1)[0]
        for text in ('readers.keys where id != current', 'record.replay == nil', 'record.run != .ended',
                     'record.run != .stopping', 'pendingApprovalID(isFollowed: true)', 'record.summary.isWorking'):
            self.assertIn(text, signals)
        self.assertNotIn('transcript(', signals)
        root = (UI / 'Root/RootInterfaceController.swift').read_text()
        self.assertIn('change.summaryChanged || change.radarChanged', root)

    def test_title_remains_independent_and_selection_revalidates(self):
        title = (CHATS / 'ChatTitleView.swift').read_text()
        controller = (CHATS / 'ChatController.swift').read_text()
        for text in ('radar.frame.contains', 'accessibilityCustomActions', 'onTap?()', 'override func accessibilityActivate'):
            self.assertIn(text, title)
        for text in ('ChatMotion.enabled(.radar)', 'self.runtime.summary(id)', 'self.onOpenChat?(summary)', 'self.chat?.id == chat.id'):
            self.assertIn(text, controller)
        self.assertLess(controller.index('var radarPage:'), controller.index('extension ChatController'))
        source = (CHATS / 'ChatRadar.swift').read_text()
        self.assertIn('ChatMotion.allows(.radar)', source)
        self.assertNotRegex(source, r'Timer\(|CADisplayLink|repeatCount')


if __name__ == '__main__':
    unittest.main()
