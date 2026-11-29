#!/usr/bin/env python3
"""ObjC 导出的描述符契约与生产类型渲染器回归。"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
EXT = ROOT / 'Extensions/AgentTools/ReverseAnalysis'


class ObjCHeaderContractTests(unittest.TestCase):
    def test_descriptor_is_read_only_and_has_no_destination_or_command(self):
        tools = json.loads((EXT / 'Descriptors.json').read_text())['tools']
        tool = next(t for t in tools if t['name'] == 'dump_objc_headers')
        self.assertEqual(tool['risk'], 'readOnly')
        self.assertEqual(set(tool['parameters']['properties']), {'binary', 'arch', 'timeout_seconds'})
        self.assertEqual(tool['parameters']['required'], ['binary', 'arch'])
        self.assertFalse(tool['parameters']['additionalProperties'])
        self.assertEqual(len({t['name'] for t in tools}), 5)

    def test_parser_is_offline_and_does_not_load_target(self):
        sources = '\n'.join((EXT / 'Sources' / f).read_text() for f in ('ObjCMachO.m', 'ObjCHeaders.m'))
        for forbidden in ('dlopen(', 'objc_getClass(', 'objc_copyClassList(', 'system(', 'popen('):
            self.assertNotIn(forbidden, sources)
        analysis = (EXT / 'Sources/Analysis.m').read_text()
        self.assertIn('headers ? &contents : NULL', analysis)
        self.assertLess(analysis.index('RADumpObjCHeaders(contents, call, digest)'), analysis.index('NSString *key = [@[digest'))

    def test_runtime_uses_formal_attachment_not_base64_or_output_path(self):
        server = (EXT / 'Sources/Server.m').read_text()
        self.assertIn('SCM_RIGHTS', server)
        self.assertIn('O_RDONLY | O_NOFOLLOW | O_CLOEXEC', server)
        self.assertIn('@"type": @"attachment"', server)
        self.assertNotIn('base64Encoded', server)


@unittest.skipUnless(sys.platform == 'darwin', '生产 ObjC 原生回归需要 Foundation；Linux 只运行契约')
class ObjCTypeNativeTests(unittest.TestCase):
    def test_production_type_renderer(self):
        base = ROOT / 'build/reverse-analysis/objc-type-tests'
        base.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=base) as temporary:
            binary = Path(temporary) / 'check'
            device = bool(os.environ.get('APELIN_TOOLCHAIN_BIN'))
            args = ['clang', '-fobjc-arc', '-fblocks', '-Wall', '-Wextra', '-Werror', '-framework', 'Foundation']
            if device:
                args += ['-arch', 'arm64']
            args += ['Tests/ReverseAnalysis/objc_types_check.m', '-o', str(binary.relative_to(ROOT))]
            built = subprocess.run(args, cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(built.returncode, 0, built.stderr)
            if device:
                subprocess.run(['ldid', '-STests/ReverseAnalysis/Tool.entitlements', str(binary.relative_to(ROOT))], cwd=ROOT, check=True)
            result = subprocess.run(['./' + str(binary.relative_to(ROOT))], cwd=ROOT, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertGreaterEqual(json.loads(result.stdout)['checks'], 30)


if __name__ == '__main__':
    unittest.main(verbosity=2)
