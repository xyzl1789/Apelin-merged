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

    def test_plane_waits_for_layout_without_blocking_submission(self):
        page = (CHATS / 'ChatController.swift').read_text()
        flight = (CHATS / 'ChatFlight.swift').read_text()
        submit = page.split('private func submitMessage(', 1)[1].split('\n    }', 1)[0]
        self.assertLess(submit.index('flight.send('), submit.index('runtime.submit('))
        self.assertLess(submit.index('runtime.submit('), submit.index('flight.targetDidLayout()'))
        self.assertLess(submit.index('flight.targetDidLayout()'), submit.index('await sending.value'))
        for event in ('list.onContentLayout =', 'func scrollViewDidEndDragging(',
                      'func scrollViewDidEndDecelerating(', 'func scrollViewDidEndScrollingAnimation(',
                      'func stopLatestMessageMotion('):
            with self.subTest(event=event):
                callback = page.split(event, 1)[1].split('\n    }', 1)[0]
                self.assertIn('flight.targetDidLayout()', callback)
        self.assertIn('bubble.intersection(list.convert(viewport, to: self.view))', submit)
        self.assertIn('self.historyWindow == nil', submit)
        self.assertIn('!self.readerIsMoving', submit)
        self.assertNotRegex(flight, r'Task\.sleep|CADisplayLink|Timer\(')

    def test_plane_only_consumes_the_current_request_once_before_expiry(self):
        flight = (CHATS / 'ChatFlight.swift').read_text()
        cancel = flight.split('func cancelFlight()', 1)[1].split('\n    }', 1)[0]
        for reset in ('ticket &+= 1', 'pending = nil', 'checkScheduled = false', 'removeAllAnimations()'):
            self.assertIn(reset, cancel)
        self.assertIn('DispatchTime.now() + .seconds(1)', flight)
        timeout = flight.split('asyncAfter(deadline: deadline)', 1)[1].split('\n        }', 1)[0]
        self.assertIn('ticket == stamp, pending != nil', timeout)
        self.assertNotIn('launch(', timeout)
        self.assertIn('guard pending != nil, !checkScheduled', flight)
        ready = flight.split('func launchIfReady(', 1)[1].split('CATransaction.begin()', 1)[0]
        for condition in ('ChatMotion.allows(.plane)', 'ForegroundBackground.isActuallyVisible',
                          'ticket == stamp', 'DispatchTime.now() < request.deadline', 'target()?.intersection'):
            self.assertLess(ready.index(condition), ready.index('pending = nil'))
        self.assertNotIn('allows(.pet)', ready)
        self.assertEqual(flight.count('launch(from: '), 1)

    def test_plane_lands_before_pet_signal_and_fade(self):
        flight = (CHATS / 'ChatFlight.swift').read_text()
        completion = flight.split('CATransaction.setCompletionBlock', 1)[1].split('launch(from:', 1)[0]
        self.assertLess(completion.index('ticket == stamp'), completion.index('notify_post('))
        self.assertIn('target() != nil', completion)
        self.assertIn('fadeAfterLanding(stamp)', completion)
        self.assertIn('withDuration: 0.16, delay: 0.10', flight)
        self.assertIn('group.duration = 0.90', flight)
        self.assertIn('fade.values = [0.35, 1, 1]', flight)
        self.assertIn('icon.transform = .identity', flight)
        self.assertIn('icon.alpha = 1', flight)
        self.assertIn('ChatMotion.strength', flight)
        self.assertIn('effectiveUserInterfaceLayoutDirection', flight)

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
