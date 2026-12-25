"""聊天动效的静态接线检查；不能代替设备上的渲染及手势验收。"""
import json
import re
import unittest
from pathlib import Path

APP = Path(__file__).resolve().parents[2] / 'Apelin'
CHATS = APP / 'Interface/Chats'


class StreamMotion(unittest.TestCase):
    def test_settings_are_complete_and_localized(self):
        motion = (CHATS / 'ChatMotion.swift').read_text()
        settings = (APP / 'Interface/Settings/ChatMotionController.swift').read_text()
        catalog = json.loads((APP / 'Resources/Localizable.xcstrings').read_text())['strings']
        effects = motion.split('case master, ', 1)[1].splitlines()[0].split(', ')
        for name in ['master'] + effects:
            self.assertEqual(settings.count(f'item(.{name})'), 1)
        self.assertIn('selected(.master) && selected(effect)', motion)
        self.assertIn('as? Int ?? 1', motion)
        self.assertEqual(catalog['Lively']['localizations']['zh-Hans']['stringUnit']['value'], '灵动')
        for key in re.findall(r'String\(localized: "([^"\\]+)"', motion + settings):
            self.assertIn('zh-Hans', catalog[key]['localizations'])

    def test_only_new_output_is_animated(self):
        page = (CHATS / 'ChatController.swift').read_text()
        row = (CHATS / 'Messages/ChatMessageRow.swift').read_text()
        for guard in ('projectedTask?.phase == .replying', 'projectedTask?.turn == message.turnMessageID',
                      'runtime.records[chat.id]?.replay == nil', 'self?.allowsTaskEffects == true'):
            self.assertIn(guard, page)
        for guard in ('!firstFill && !textSizeChanged', 'message.text.hasPrefix($0)',
                      'if shouldStream, appended', 'ChatMotion.allows(.ink)',
                      'if firstFill || !markdownView.isStreaming || textSizeChanged', 'markdownView.accent?.resetAccent()'):
            self.assertIn(guard, row)

    def test_comet_and_ribbon_have_distinct_switches_and_lifetimes(self):
        source = (CHATS / 'Messages/ChatStreamAccent.swift').read_text()
        for guard in ('ChatMotion.allows(.code)', 'ChatMotion.allows(.comet)', 'rangeOfComposedCharacterSequence',
                      'block.isDescendant(of: view)', 'move.toValue = targetX', 'generation == stamp',
                      'wrapTicket == ticket', 'if !ForegroundBackground.isActuallyVisible', 'layer.removeFromSuperlayer()'):
            self.assertIn(guard, source)
        self.assertIn('let block = view.trailingCodeBlock', source)
        markdown = (CHATS / 'Messages/ChatMarkdownView.swift').read_text()
        self.assertIn('weak var trailingCodeBlock: UIView?', markdown)
        self.assertIn('newContextViews.last', markdown)
        self.assertNotRegex(source, r'Timer\(|CADisplayLink|pasteboard|setAttributedText')

    def test_paper_plane_uses_optical_tail_correction_only_while_sending(self):
        model_bar = (CHATS / 'Composer/Sections/ComposerModelBar.swift').read_text()
        self.assertIn('let paperPlane = !sendIsStop && ChatMotion.enabled(.plane)', model_bar)
        self.assertIn('CGAffineTransform(translationX: -2.5, y: 2.5)', model_bar)
        self.assertIn(': .identity', model_bar)

    def test_flight_is_bound_to_draft_and_sends_only_a_fixed_signal(self):
        page = (CHATS / 'ChatController.swift').read_text()
        flight = (CHATS / 'ChatFlight.swift').read_text()
        hud = (APP / 'PetHUD/LPOverlay.m').read_text()
        self.assertEqual(page.count('flight.withdraw(draftID)'), 2)
        self.assertIn('row.flightTarget(for: draftID', page)
        self.assertIn('self.chat?.id == chat.id', page)
        self.assertIn('ticket == stamp', flight)
        self.assertIn('ChatMotion.allows(.pet)', flight)
        self.assertIn('LPLoadEnabled(), LPLoadShowInApp()', flight)
        self.assertEqual(re.findall(r'notify_post\(([^)]+)\)', flight), ['"com.xyzl.apelin/pet-paper-plane"'])
        self.assertNotRegex(flight, r'notify_set_state|setEnabled|startHUD|launchHUD')
        catch = hud.split('- (void)catchPaperPlane {', 1)[1].split('\n}', 1)[0]
        for guard in ('_isLocked', '_isBlanked', '_dragging', '_snapshot.pendingApproval', '_snapshot.suppressed',
                      'UIAccessibilityIsReduceMotionEnabled()', '_petLayer.superlayer', 'LPLoadShowInApp()'):
            self.assertIn(guard, catch)
        self.assertIn('notify_cancel(_flightToken)', hud)


if __name__ == '__main__':
    unittest.main()
