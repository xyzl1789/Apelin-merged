import math
import re
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
MESSAGES = ROOT / 'Apelin/Interface/Chats/Messages'


def motion_entries(source, extension=False):
    if extension:
        pattern = r'case "(\w+)": return Self\("([^"]+)", \.(\w+)\(\.(\w+)\)\)'
    else:
        pattern = r'case \.(\w+): return Self\("([^"]+)", (?:\.(\w+)\(\.(\w+)\)|\.(\w+))\)'
    result = []
    for match in re.findall(pattern, source):
        if extension:
            name, symbol, family, action = match
        else:
            name, symbol, family, action, simple = match
            if simple:
                family, action = simple, ''
        result.append((name, symbol, family, action))
    return result


class TaskGlyphCoverage(unittest.TestCase):
    def test_catalog(self):
        protocol = (ROOT / 'Packages/ApelinKit/Sources/ApelinProtocol/Operations/AgentToolName.swift').read_text()
        glyphs = (MESSAGES / 'TaskGlyph.swift').read_text()
        names = re.findall(r'^    case (\w+) = "', protocol, re.M)
        entries = motion_entries(glyphs)
        self.assertEqual(len(names), 102)
        self.assertCountEqual(names, [entry[0] for entry in entries])
        extensions = motion_entries(glyphs, extension=True)
        self.assertEqual(len(extensions), 8)
        self.assertTrue({'analyze_functions', 'analyze_cfg', 'analyze_references', 'decompile_function',
                         'dump_objc_headers', 'assemble', 'disassemble', 'symbols'} <= {entry[0] for entry in extensions})
        catalog = entries + extensions
        self.assertEqual(len(catalog), len({(entry[1], entry[2], entry[3]) for entry in catalog}), '图标和主动作重复')
        self.assertEqual(len(catalog), len({entry[2:] for entry in catalog}), '仅图标不同，实际运动轨迹重复')

        renderer = '\n'.join(path.read_text() for path in MESSAGES.glob('TaskGlyph*.swift'))
        dispatch = (MESSAGES / 'TaskGlyphMotion.swift').read_text()
        for family in ('page', 'parcel', 'branch', 'flow', 'grid', 'chat', 'globe', 'mark'):
            self.assertIn(f'case let .{family}(', dispatch)
        for family in ('gears', 'terminal', 'cycle', 'toggle', 'clock', 'sand', 'mind'):
            self.assertIn(f'case .{family}:', dispatch)
        methods = {'Page': 'page', 'Parcel': 'parcel', 'Branch': 'branch', 'Flow': 'flow',
                   'Grid': 'grid', 'Chat': 'chat', 'Globe': 'globe', 'Mark': 'mark'}
        for family, method in methods.items():
            declaration = re.search(rf'enum {family}: Hashable \{{([^}}]+)\}}', glyphs).group(1)
            declared = set(re.findall(r'\b[a-zA-Z_]\w*\b', declaration)) - {'case'}
            signature = re.search(rf'func {method}\(_ kind: TaskGlyph\.{family}\) \{{', renderer)
            self.assertIsNotNone(signature, f'{family} 缺少专属绘制器')
            brace = renderer.index('{', signature.start())
            depth = 0
            for end in range(brace, len(renderer)):
                if renderer[end] == '{':
                    depth += 1
                elif renderer[end] == '}':
                    depth -= 1
                    if depth == 0:
                        break
            body = renderer[brace:end + 1]
            rendered = set(re.findall(r'\.([a-zA-Z_]\w*)', body))
            self.assertTrue(declared <= rendered or 'default:' in body,
                            f'{family} 存在未绘制动作：{declared - rendered}')
        print(f'{len(entries)} 个内置工具，{len(extensions)} 个扩展，动作组合无重复')

    def test_gears_have_fixed_axes_reverse_ratio_and_smooth_handoff(self):
        gears = (MESSAGES / 'TaskBuildGears.swift').read_text()
        self.assertIn('private static let large = 12', gears)
        self.assertIn('private static let small = 8', gears)
        self.assertIn('let distance = pitch * CGFloat(large + small)', gears)
        self.assertIn('spin(driver, rate: rate)', gears)
        self.assertIn('spin(driven, rate: -rate * Double(large) / Double(small))', gears)
        self.assertIn('axis + .pi + .pi / CGFloat(small)', gears)
        self.assertIn('cruise.repeatCount = .infinity', gears)
        self.assertIn('static let coast = 0.22', gears)
        self.assertIn('let end = angle + speed * progress * coast / 2', gears)
        self.assertIn('stop.timingFunction = CAMediaTimingFunction(controlPoints: 1.0 / 3, 2.0 / 3, 2.0 / 3, 1)', gears)
        self.assertAlmostEqual(0.3875 * (12 + 8), 0.3875 * 12 + 0.3875 * 8)
        self.assertAlmostEqual(-2 * math.pi / 3 * 12 / 8, -math.pi)

    def test_phase_glyphs_keep_distinct_semantics(self):
        motion = (MESSAGES / 'TaskGlyphMotion.swift').read_text()
        self.assertIn('case .thinking: return TaskGlyph(symbol, .mind)', motion)
        self.assertIn('case .approval, .rootApproval: return TaskGlyph(symbol, .sand)', motion)
        self.assertIn('case .replying: return TaskGlyph(symbol, .chat(.reply))', motion)
        self.assertIn('case .preparingTool: return TaskGlyph(symbol, .mark(.steps))', motion)
        self.assertIn('case .parallel: return TaskGlyph(symbol, .grid(.parallel))', motion)
        self.assertIn('case .compacting: return TaskGlyph(symbol, .flow(.compress))', motion)
        self.assertIn('return TaskGlyph(symbol, .rest)', motion)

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
        self.assertIn('peek.values = [1, 0.78, 1]', strip)
        self.assertIn('slot.icon.layer.add(peek, forKey: "idleBeat")', strip)
        self.assertNotRegex(strip, r'handoff|CAShapeLayer|strokeEnd|strokeStart')
        self.assertIn('removeAnimation(forKey: "idleBeat")', motion)
        self.assertIn('glyphs.stop()', row)
        self.assertEqual(row.count('Task.sleep('), 1)
        self.assertNotRegex(strip + motion, r'CADisplayLink|Timer\(|Task\.sleep|parallelNames')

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
