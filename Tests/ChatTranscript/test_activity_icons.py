"""星系、任务图标和工作区：源码契约与几何、角度边界回归。"""
from pathlib import Path
import json
import math
import re
import unittest


APP = Path(__file__).resolve().parents[2] / 'Apelin'
UI = APP / 'Interface'
ROOT = UI / 'Root'
CHATS = UI / 'Chats'
GALAXY = (ROOT / 'ConversationGalaxy.swift').read_text()


class ActivityIcons(unittest.TestCase):
    def test_sweep_survives_body_refresh(self):
        self.assertNotIn('restartOrbits()', GALAXY)
        self.assertEqual(GALAXY.count('scanner.removeAnimation(forKey: "sweep")'), 1)
        refresh = GALAXY.split('func refreshOrbits()', 1)[1].split('func transfer(', 1)[0]
        self.assertLess(refresh.index('syncSweep()'), refresh.index('guard bodies.count > 1'))
        self.assertNotIn('stopOrbits()', refresh.split('syncSweep()', 1)[1])
        for line in ('sweepPeriod != period || scanner.animation(forKey: "sweep") == nil',
                     'spin.toValue = 2 * Double.pi', 'CAMediaTimingFunction(name: .linear)',
                     'sweepOrigin = now - fraction * period', 'spin.beginTime = sweepOrigin',
                     'spin.repeatCount = .infinity', 'pausedFraction = sweepFraction(at:'):
            self.assertIn(line, GALAXY)

    def test_scan_phase_after_pause_and_speed_change(self):
        now, origin, period = 1000.0, 1000.0, 7.5
        for speed in (0.65, 1, 1.25):
            phase = ((now - origin) / period) % 1
            period = 7.5 / speed
            origin = now - phase * period
            visited = set()
            for frame in range(3 * 1440 + 19):
                if frame in (1, 679, 1439, 1440, 3020):
                    now += 20
                    origin = now - phase * period
                now += period / 1440
                current = ((now - origin) / period) % 1
                self.assertAlmostEqual((current - phase) % 1, 1 / 1440)
                visited.add(round(current * 360) % 360)
                phase = current
            self.assertEqual(len(visited), 360)

    def test_fit_outermost_label_and_sweep(self):
        self.assertIn('min(bounds.width, bounds.height) - 24', GALAXY)
        self.assertIn('fit && !userViewport', GALAXY)
        self.assertIn('fit ? min(0.85, scale, wanted) : 0.85', GALAXY)
        self.assertIn('fit ? radius : max(radius, max(bounds.width, bounds.height) / 2)', GALAXY)
        for width, height in ((320, 200), (390, 650), (393, 570), (844, 224), (768, 960), (1024, 700)):
            side = min(width, height)
            for count in range(201):
                ring = 1
                while count > 3 * ring * (ring + 1):
                    ring += 1
                extent = max(228 + 46, ring * 114 + 66)
                scale = min(1.2, (side - 24) / (2 * extent))
                # 两个默认网格圈必须始终存在，即使当前只有一个卫星。
                self.assertGreaterEqual(extent - 46, 228)
                for bound in (ring * 114 + math.hypot(47, 28), extent - 24):
                    self.assertLessEqual(bound * scale + 12, side / 2)

    def test_distinct_settings_and_fallbacks(self):
        policy = (CHATS / 'ChatMotion.swift').read_text()
        settings = (UI / 'Settings/ChatMotionController.swift').read_text()
        strings = json.loads((APP / 'Resources/Localizable.xcstrings').read_text())['strings']
        keys = ('galaxyFit galaxyIcons radarIcons historyIcons sessionIcons workspaceIcons workspaceCycle '
                'folderGlow folderNudge folderSmoke folderBounce waitMood waitResponse waitQueue '
                'waitApproval waitRoot waitQuestion waitNetwork').split()
        for key in keys:
            title = re.search(r'case \.' + key + r': return String\(localized: "([^"]+)"', policy)[1]
            self.assertEqual(len(strings[title]['localizations']), 12)
            self.assertEqual(len(re.findall(r'item\(\.' + key + r'\b', settings)), 1)
        sheet = (ROOT / 'ChatHistorySheetController.swift').read_text()
        self.assertIn('page == .history ? .historyIcons : .radarIcons', sheet)
        self.assertIn('summary.id != currentChatID', sheet)
        self.assertIn('summary.id == currentChatID ? .checkmark : .none', sheet)
        self.assertIn('show(item == nil ? fallback : nil)', (ROOT / 'ChatRowStatusView.swift').read_text())
        self.assertIn('accessoryView = fallback()', (ROOT / 'WorkspaceActivityCell.swift').read_text())
        self.assertIn('runningChip(for: row)', (ROOT / 'SidebarWorkspacesController.swift').read_text())

    def test_skill_rows_use_shared_icon_and_slash_state(self):
        skills = (UI / 'Settings/Skills/SkillsController.swift').read_text()
        self.assertIn('activationButton.setImage(SettingsGlyph.skills.image, for: .normal)', skills)
        self.assertIn('private let disabledSlash = CAShapeLayer()', skills)
        self.assertIn('disabledSlash.strokeColor = UIColor.systemRed.cgColor', skills)
        self.assertIn('disabledSlash.isHidden = skill.isEnabled', skills)
        self.assertIn('private let disabledSlashView = UIView()', skills)
        self.assertIn('disabledSlashView.isHidden = skill.isEnabled', skills)
        self.assertIn('content.secondaryText = skill.description', skills)
        self.assertNotIn('content.secondaryText = (skill.isEnabled ?', skills)
        self.assertNotIn('checkmark.circle.fill', skills)
        self.assertNotIn('UIImage(systemName: symbol', skills)

        mood = (CHATS / 'Messages/TaskWaitingMood.swift').read_text()
        self.assertIn('[5, 15, 30, 60, 180]', mood)
        self.assertIn('boundaries.prefix { age >= $0 }.count', mood)
        self.assertIn('phaseSince == nil || phase != priorPhase', (CHATS / 'ChatTaskProgress.swift').read_text())
        self.assertIn('request.requestedAt = event.time', (CHATS / 'ChatTranscript.swift').read_text())
        self.assertIn('origin = request?.requestedAt', (CHATS / 'ChatActivityIndex.swift').read_text())
        self.assertIn('mood != drawnMood', (CHATS / 'Messages/TaskGlyphStrip.swift').read_text())
        self.assertIn('stage.clipsToBounds = true', mood)
        self.assertIn('CGRect(x: 1, y: 3.5, width: 13, height: 13)', mood)
        self.assertNotIn('level >= 3 ? 6 : 3.5', mood)
        workspace = (ROOT / 'WorkspaceActivity.swift').read_text()
        self.assertIn('slot.center = CGPoint(x: rtl ? bounds.width - x : x, y: 11)', workspace)
        self.assertIn('height: 22', workspace)
        for seconds, level in ((-2, 0), (4.999, 0), (5, 1), (15, 2), (30, 3), (60, 4), (180, 5), (500, 5)):
            self.assertEqual(sum(seconds >= edge for edge in (5, 15, 30, 60, 180)), level)

    def test_workspace_keeps_questions_in_front(self):
        source = (CHATS / 'ChatActivityIndex.swift').read_text()
        self.assertIn('!ordered[1].phase.needsInput', source)
        self.assertIn('let pinned = ordered[0].phase.needsInput ? 1 : 0', source)
        self.assertIn('next.count - 2', (ROOT / 'WorkspaceActivity.swift').read_text())
        for total in (1, 2, 3, 5, 27, 200):
            for waiting in range(min(total, 3) + 1):
                seen = set()
                fixed = min(2, waiting)
                for step in range(total):
                    pair = list(range(fixed)) + [fixed + (step + i) % (total - fixed)
                                                 for i in range(min(2, total) - fixed)]
                    self.assertEqual(len(set(pair)), min(total, 2))
                    self.assertEqual(pair[:fixed], list(range(fixed)))
                    seen.update(pair)
                if fixed < 2:
                    self.assertEqual(len(seen), total)
