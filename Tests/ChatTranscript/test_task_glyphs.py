import re
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
MESSAGES = ROOT / 'Apelin/Interface/Chats/Messages'


class TaskGlyphCoverage(unittest.TestCase):
    def test_catalog(self):
        protocol = (ROOT / 'Packages/ApelinKit/Sources/ApelinProtocol/Operations/AgentToolName.swift').read_text()
        glyphs = (MESSAGES / 'TaskGlyph.swift').read_text()
        names = re.findall(r'case (\w+) = "', protocol)
        design = r': return Self\("([^"]+)", \.(\w+), \.(\w+)\)'
        entries = re.findall(r'case \.(\w+)' + design, glyphs)
        self.assertCountEqual(names, [e[0] for e in entries])
        extensions = re.findall(r'case "(\w+)"' + design, glyphs)
        self.assertTrue({'analyze_functions', 'analyze_cfg', 'analyze_references', 'decompile_function',
                         'dump_objc_headers', 'assemble', 'disassemble', 'symbols'} <= {e[0] for e in extensions})
        catalog = entries + extensions
        self.assertEqual(len(catalog), len({e[1:3] for e in catalog}), '图标和主动作重复')
        self.assertEqual(len(catalog), len({e[2:] for e in catalog}), '仅图标不同，实际运动轨迹重复')
        renderer = (MESSAGES / 'TaskGlyphMotion.swift').read_text()
        curves = re.findall(r'case \.(\w+): offsets = (\[.*\])', renderer)
        self.assertEqual(len(curves), len({c for _, c in curves}))
        self.assertTrue({e[3] for e in catalog} <= {name for name, _ in curves})
        self.assertIn('path.isAdditive = true', renderer)
        self.assertIn('path.values = [origin] + points + [origin]', renderer)
        self.assertIn('parts.append(path)', renderer)
        print(f'{len(entries)} 个内置工具，{len(extensions)} 个扩展，{len(curves)} 条辅轨，动作组合无重复')

    def test_bounded_strip_without_another_clock(self):
        progress = (MESSAGES.parent / 'ChatTaskProgress.swift').read_text()
        row = (MESSAGES / 'ChatTaskStatusRow.swift').read_text()
        strip = (MESSAGES / 'TaskGlyphStrip.swift').read_text()
        motion = (MESSAGES / 'TaskGlyphMotion.swift').read_text()
        self.assertIn('.prefix(4)', progress)
        self.assertIn('tools[id]?.offset ?? offset', progress)
        self.assertIn('previous?.squad == next.squad', row)
        self.assertIn('value.squad.map', strip)
        self.assertIn('glyph: .tool($0.name)', strip)
        self.assertIn('peek.isAdditive = true', strip)
        self.assertNotRegex(strip, r'handoff|CAShapeLayer|strokeEnd|strokeStart')
        self.assertIn('removeAnimation(forKey: "idleBeat")', motion)
        self.assertIn('glyphs.stop()', row)
        self.assertEqual(row.count('Task.sleep('), 1)
        self.assertNotRegex(strip + motion, r'CADisplayLink|Timer\(|Task\.sleep|parallelNames')

    def test_crown_is_bounded_and_not_replayed_on_mount(self):
        progress = (MESSAGES.parent / 'ChatTaskProgress.swift').read_text()
        row = (MESSAGES / 'ChatTaskStatusRow.swift').read_text()
        page = (MESSAGES.parent / 'ChatController.swift').read_text()
        for key in ('seenCalls.insert(key).inserted', 'seenCalls.count == 100', 'seenCalls.removeAll()',
                    'previous.hundredthCall == nil', 'previous.turn == turn', 'hundredthCall >= since'):
            self.assertIn(key, progress)
        self.assertEqual(page.count('row.crownSquad(turn)'), 1)
        self.assertIn('next.crossedHundred(from: previousTask', page)
        self.assertIn('ChatMotion.allows(.crown)', row)
        self.assertIn('crown.layer.removeAnimation(forKey: "hundred")', row)
        self.assertNotIn('crossedHundred', row)

    def test_completion_is_a_projection_transition_not_a_mount(self):
        page = (MESSAGES.parent / 'ChatController.swift').read_text()
        footer = (MESSAGES / 'MessageFooterView.swift').read_text()
        self.assertEqual(page.count('ChatProcessPresentation.completion('), 1)
        transition = page.split('private func finishTaskEffects(', 1)[1].split('\n    }', 1)[0]
        self.assertIn('self.taskEffectsSince == since', transition)
        self.assertIn('self.messageList === list', transition)
        self.assertIn('self.allowsTaskEffects', transition)
        self.assertNotRegex(transition, r'scrollTo|setContentOffset|layoutIfNeeded')
        for method in ['scrollViewWillBeginDragging', 'beginRulerScrub', 'viewWillDisappear', 'replaceMessageList']:
            self.assertIn('resetTaskEffects()', page.split('func ' + method + '(', 1)[1].split('\n    }', 1)[0])
        feedback = footer.split('func celebrateReply(', 1)[1].split('\n    }', 1)[0]
        self.assertIn('shownMessage == id', feedback)
        self.assertNotRegex(feedback, r'Button|faces\.layer|front\.transform')
        order = [feedback.index(x) for x in ['tokensLabel', 'rateLabel', 'cacheLabel', 'durationLabel']]
        self.assertEqual(order, sorted(order))

    def test_counterclockwise_compaction_keeps_the_measured_arc(self):
        base = MESSAGES.parent / 'Composer/Supplement'
        ring = (base / 'ContextGlowRing.swift').read_text()
        button = (base / 'ContextUsageButton.swift').read_text()
        self.assertIn('arc.strokeEnd = target', ring)
        self.assertIn('sweep.toValue = compacting ? -circle : target * circle', ring)
        self.assertIn('spark.add(sweep, forKey: "sweep")', ring)
        self.assertIn('spark.animation(forKey: "sweep") != nil', ring)
        self.assertNotIn('arc.add(sweep', ring)
        self.assertIn('ForegroundBackground.changed', button)
        self.assertIn('ChatMotion.allows(.ring)', button)
        policy = (MESSAGES.parent / 'ChatMotion.swift').read_text()
        self.assertIn('!UIAccessibility.isReduceMotionEnabled', policy)
        self.assertIn('ProcessInfo.processInfo.isLowPowerModeEnabled', policy)
        self.assertIn('ring.flashFailure()', button)


if __name__ == '__main__':
    unittest.main()
