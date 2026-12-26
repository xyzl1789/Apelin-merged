"""聊天顶栏、星系与真实事件接线检查。几何验证不替代 UIKit 真机验收。"""
import json
import math
import re
from pathlib import Path
import unittest

APP = Path(__file__).resolve().parents[2] / 'Apelin'
CHATS = APP / 'Interface/Chats'
ROOT = APP / 'Interface/Root'


class ChatStation(unittest.TestCase):
    def test_motion_and_localization(self):
        motion = (CHATS / 'ChatMotion.swift').read_text()
        settings = (APP / 'Interface/Settings/ChatMotionController.swift').read_text()
        for item in ('radar', 'pin', 'lens', 'pulse', 'galaxy', 'transfer', 'factory', 'achievements'):
            self.assertEqual(1, settings.count('item(.' + item + ')'))
            self.assertIn('case .' + item + ':', motion)
        catalog = json.loads((APP / 'Resources/Localizable.xcstrings').read_text())['strings']
        for name in ['ChatSignals', 'ChatRadar', 'ChatMotion']:
            source = (CHATS / (name + '.swift')).read_text()
            for key in re.findall(r'String\(localized: "([^"\\]+)"', source):
                self.assertIn('zh-Hans', catalog[key]['localizations'])
        self.assertIn('row.badge == nil', settings)

    def test_pin_lens_and_wave(self):
        controller = (CHATS / 'ChatController.swift').read_text()
        pin = (CHATS / 'ChatBarMotion.swift').read_text()
        wave = (CHATS / 'ChatTitlePulse.swift').read_text()
        for part in ['self.revision == stamp', 'ChatMotion.allows(.pin)', 'UIImpactFeedbackGenerator', 'previous != next || touched']:
            self.assertIn(part, pin)
        self.assertEqual(1, controller.count('toggleLiveActivityPin(for:'))
        self.assertEqual(1, controller.count('searchLens.highlight('))
        self.assertIn('row.searchText.rect(for: match.range, in: messageList)', controller)
        self.assertIn('guard !self.searchBarTopShown else { return }', controller)
        for part in ['.thinking', '.tool', '.parallel', '.replying', '.approval', '.question', 'snapshot?.latest != beat', '.phase.terminal', 'ChatMotion.allows(.pulse)']:
            self.assertIn(part, wave)

    def test_galaxy_surface(self):
        galaxy = (ROOT / 'ConversationGalaxy.swift').read_text()
        sheet = (ROOT / 'ChatHistorySheetController.swift').read_text()
        for part in ['.minimumZoomScale', '.maximumZoomScale', 'func viewForZooming', 'UIAccessibility.isVoiceOverRunning',
                     'self.sky.isTracking', 'button.accessibilityLabel', 'state == .approval', 'relationship == .derived',
                     'self?.onOpen?(id)', 'ChatMotion.allows(.galaxy)', 'ticker?.cancel()', 'ChatBarMotion.packet']:
            self.assertIn(part, galaxy)
        self.assertIn('galaxy.showing = map', sheet)
        self.assertIn('galaxy.show(current: currentChatID, summaries: runtime.summaries, states: signals)', sheet)
        self.assertNotIn('loadHistory(', galaxy)

    def test_orbits_keep_real_hit_targets_apart(self):
        # 两圈不同角速度，最近距离由径向差给出；同一圈保持相位差。
        src = (ROOT / 'ConversationGalaxy.swift').read_text()
        spacing = float(re.search(r'distance = CGFloat\(orbit.ring\) \* (\d+)', src)[1])
        per_ring = int(re.search(r'seats = min\(total - base, ring \* (\d+)\)', src)[1])
        width, height = map(float, re.search(r'button.bounds = CGRect\(x: 0, y: 0, width: (\d+), height: (\d+)\)', src).groups())
        self.assertGreater(spacing, math.hypot(width, height))
        for count in range(1, 201):
            ring = 1
            while count:
                n = min(per_ring * ring, count)
                if n > 1:
                    self.assertGreater(2 * ring * spacing * math.sin(math.pi / n), math.hypot(width, height))
                count -= n
                ring += 1

    def test_no_history_or_text_trigger(self):
        runtime = (CHATS / 'ChatRuntime.swift').read_text()
        signals = (CHATS / 'ChatSignals.swift').read_text()
        self.assertEqual(runtime.count('signalStream.consume('), 1)
        self.assertIn('signalStream.consume(realtime, chat: id, task: task.taskID)', runtime)
        self.assertIn('records[id]?.replay == nil, !realtime.isEmpty', runtime)
        for part in ['event.seq > turn.cursor', '!ChatFork.isHistorical(event)', 'turn.results.insert(key).inserted',
                     'ChatHistory.isAutomaticReport(event)', 'childSessionID', 'fields["sessionID"]', 'case .conversationCreate, .conversationSend',
                     'case .projectBuild', 'guard !error, let success = fields["succeeded"] as? Bool', 'if recent', 'returning: true', 'returning: false']:
            self.assertIn(part, signals)
        for key in ('text', 'arguments', 'reason'):
            self.assertNotIn('payload?["' + key + '"]', signals)
        self.assertNotIn('apelin_package_install', signals)

    def test_awards_and_factory(self):
        signals = (CHATS / 'ChatSignals.swift').read_text()
        row = (CHATS / 'Messages/ChatTaskStatusRow.swift').read_text()
        page = (CHATS / 'ChatController.swift').read_text()
        self.assertIn('ChatMilestone.octopus.unlock()', page)
        self.assertIn('prefix(5).count == 5', page)
        self.assertIn('case fire, crown, diamond, octopus, moon, hourglass, rocket', signals)
        for threshold in ['turn.calls.count == 100', 'turn.calls.count == 500', '>= 3600', 'streak >= 5', 'success ? old + 1 : 0',
                          '.hour, from: now) == 3', '"published" : "uploaded"', 'guard ChatMotion.enabled(.achievements), !earned']:
            self.assertIn(threshold, signals)
        for part in ['ChatMotion.allows(.factory)', 'TaskBuildGears.coast', 'shippingbox.fill', 'checkmark.circle.fill',
                     'wrench.adjustable.fill', 'nudgeBuildFailure()', 'parcel.layer.removeAnimation(forKey: "factory")']:
            self.assertIn(part, row)


if __name__ == '__main__':
    unittest.main()
