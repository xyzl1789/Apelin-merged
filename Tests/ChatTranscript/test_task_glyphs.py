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


if __name__ == '__main__':
    unittest.main()
