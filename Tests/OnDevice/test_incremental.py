"""离线检查真实工程图、Swift 命令及缓存，记录器不调用 Swift 编译器。"""
from pathlib import Path
import json
import os
import tempfile
import unittest
from unittest.mock import patch

from Scripts.ondevice.__main__ import PRODUCTS, configuration, dependency_errors, fingerprint, pins, tool_errors
from Scripts.ondevice.compiler import BuildEngine, CompileError
from Scripts.ondevice.env import ROOT, BuildEnv
from Scripts.ondevice.manifests import BuildGraph, TargetSpec, build_graph


class ProjectTests(unittest.TestCase):
    def test_products(self):
        graph = build_graph('debug')
        self.assertEqual(set(graph.executables), set(PRODUCTS))
        for name in PRODUCTS:
            spec = graph.executables[name]
            self.assertNotEqual(spec.path, ROOT)
            swift, native = BuildEngine.collect_sources(None, spec)
            self.assertTrue(swift)
            self.assertEqual(len(swift), len(set(p.name for p in swift)))
            if name in ('Apelin', 'apelind'):
                self.assertIn(ROOT / 'Shared/PetControl/PetControl.c', native)
                self.assertIn(ROOT / 'Shared/ProcessIdentity/ProcessIdentity.c', native)
                self.assertNotIn(ROOT / 'Shared/AndroidRuntimeShim/wx_jit.c', native)
        self.assertIn(ROOT / 'Packages/ApelinKit/Sources/ApelinProtocol/ControlDirectory.swift',
                      BuildEngine.collect_sources(None, graph.targets['ApelinProtocol'])[0])

    def test_identity(self):
        version, build, deployment = configuration()
        self.assertRegex(version, r'^\d+\.\d+\.\d+$')
        self.assertTrue(build.isdigit() and float(deployment) >= 16)
        self.assertTrue(pins())
        self.assertTrue(all(len(revision) == 40 for revision in pins().values()))

    def test_missing_tools(self):
        errors = ' '.join(tool_errors({}))
        for item in ('swiftc', 'clang', 'ar', 'SDKROOT'):
            self.assertIn(item, errors)

    def test_partial_product_fails_before_compiling(self):
        app = TargetSpec('App', 'Fixture', ROOT, 'executable', deps=['Library'])
        native = TargetSpec('Native', 'Fixture', ROOT, 'c')
        graph = BuildGraph({'App': app, 'Native': native}, {'Alias': ['Native']}, {})
        for members in ([], ['Native', 'Missing'], ['Native', 'Alias']):
            with self.subTest(members=members):
                graph.products['Library'] = members
                self.assertEqual(dependency_errors(graph, ['App']), ['缺少依赖 ' + (members[-1] if members else 'Library')])
                with self.assertRaisesRegex(KeyError, 'Library'):
                    graph.topo_order(['App'])
        graph.products['Library'] = ['Native']
        self.assertFalse(dependency_errors(graph, ['App']))
        self.assertEqual(graph.topo_order(['App']), [native, app])

    def test_graph_errors(self):
        spec = TargetSpec('Test', 'Test', ROOT, 'executable', deps=['Product'])
        graph = BuildGraph({'Test': spec}, {'Product': ['Unresolved']}, {})
        self.assertEqual(dependency_errors(graph, ['Test']), ['缺少依赖 Unresolved'])
        spec.deps = ['Test']
        with self.assertRaises(SystemExit):
            graph.topo_order(['Test'])


class IncrementalTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(dir=ROOT)
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.src = self.root / 'Sources'
        self.src.mkdir()
        self.file = self.src / 'main.swift'
        self.file.write_text('print(1)\n')
        self.env = BuildEnv(self.root, self.root / 'out', 'SDK', 'tools', 'arm64', 'rootless',
                            '16.0', '1.0.0', '45', 'debug', 'fixture', 2, self.root / 'cache')
        self.spec = TargetSpec('Demo', 'Demo', self.src, 'executable')
        self.graph = BuildGraph({'Demo': self.spec}, {}, {})
        self.calls = []

    def record(self, cmd):
        self.calls.append(cmd)
        path = self.root / cmd[cmd.index('-output-file-map') + 1]
        for outputs in json.loads(path.read_text()).values():
            for output in outputs.values():
                (self.root / output).write_bytes(b'fixture')
        if '-emit-module-path' in cmd:
            (self.root / cmd[cmd.index('-emit-module-path') + 1]).write_bytes(b'module')
        return 0, '', 0.0

    def build(self):
        engine = BuildEngine(self.env, self.graph, {})
        with patch.object(BuildEnv, 'tool', return_value='swiftc'), patch.object(engine, '_run', side_effect=self.record):
            engine.build_targets(['Demo'])

    def test_binary_record_uses_relative_path_and_rechecks_library(self):
        library = self.src / 'Native.a'
        library.write_bytes(b'fixture')
        binary = TargetSpec('Native', 'Demo', self.src, 'binary', xcframework_lib=library)
        engine = BuildEngine(self.env, self.graph, {})
        self.assertEqual(engine.compile_target(binary)['lib'], 'Sources/Native.a')
        library.unlink()
        with self.assertRaisesRegex(CompileError, '缺少二进制依赖 Native'):
            BuildEngine(self.env, self.graph, {}).compile_target(binary)

    def test_missing_sources_do_not_succeed_as_header_only(self):
        self.file.unlink()
        with self.assertRaisesRegex(CompileError, 'Demo 缺少 Swift 源文件'):
            self.build()
        self.spec.kind = 'c'
        with self.assertRaisesRegex(CompileError, 'Demo 缺少 C 源文件'):
            self.build()
        (self.src / 'Public.h').write_text('int demo(void);\n')
        self.build()
        self.assertTrue((self.root / 'out/modulemaps/Demo/module.modulemap').is_file())
        self.assertFalse(self.calls)

    def test_incremental_and_invalidations(self):
        self.build()
        self.assertIn('-incremental', self.calls[0])
        self.assertIn('-j', self.calls[0])
        self.build()
        self.assertEqual(len(self.calls), 1)
        stamp = self.file.stat().st_mtime_ns
        self.file.write_text('print(2)\n')
        os.utime(self.file, ns=(stamp, stamp))
        self.build()
        self.assertEqual(len(self.calls), 2)
        for name in ('master.swiftdeps', 'output-file-map.json', '*.o'):
            next((self.root / 'out/objects').rglob(name)).unlink()
            self.build()
        self.assertEqual(len(self.calls), 5)
        self.spec.swift_flags.append('-DNEW')
        self.build()
        self.assertEqual(len(self.calls), 6)

    def test_wmo(self):
        self.spec.kind = 'swift'
        self.build()
        self.assertIn('-wmo', self.calls[0])
        self.assertNotIn('-incremental', self.calls[0])
        self.build()
        self.assertEqual(len(self.calls), 1)

    def test_cache_identity(self):
        key = fingerprint([self.file], ['sdk', 'compiler'])
        self.assertNotEqual(key, fingerprint([self.file], ['other', 'compiler']))
        self.file.write_text('print(3)\n')
        self.assertNotEqual(key, fingerprint([self.file], ['sdk', 'compiler']))

    def test_failed_update_then_revert(self):
        self.build()
        original = self.file.read_text()
        self.file.write_text('print(2)\n')
        engine = BuildEngine(self.env, self.graph, {})
        def partial(cmd):
            self.record(cmd)
            return 1, 'failure', 0
        with patch.object(BuildEnv, 'tool', return_value='swiftc'), patch.object(engine, '_run', side_effect=partial):
            with self.assertRaises(CompileError):
                engine.compile_target(self.spec)
        self.assertNotIn('Demo', json.loads(engine.state_file.read_text())['targets'])
        self.file.write_text(original)
        self.build()
        self.assertEqual(len(self.calls), 3)
        self.build()
        self.assertEqual(len(self.calls), 3)

    def test_project_move(self):
        from dataclasses import replace
        self.build()
        for path in (self.root / 'out').rglob('*.json'):
            self.assertNotIn(str(self.root), path.read_text())
        with tempfile.TemporaryDirectory(dir=ROOT) as parent:
            moved = Path(parent) / 'moved'
            self.root.rename(moved)
            self.root = moved
            self.spec.path = moved / 'Sources'
            self.env = replace(self.env, root=moved, build_dir=moved / 'out', module_cache=moved / 'cache')
            self.build()
            self.assertEqual(len(self.calls), 1)
            (moved / 'Sources/main.swift').write_text('print(3)\n')
            self.build()
            self.assertEqual(len(self.calls), 2)

    def test_damaged_map_is_replaced(self):
        self.build()
        path = next((self.root / 'out/objects').rglob('output-file-map.json'))
        expected = path.read_bytes()
        path.write_bytes(b'{}')
        self.build()
        self.assertEqual(path.read_bytes(), expected)
        self.assertEqual(len(self.calls), 2)

    def test_moved_sdk_and_toolchain(self):
        from dataclasses import replace
        from Scripts.ondevice.env import logical_path
        original = '/first/.jbroot-' + '1' * 16
        moved = '/second/.jbroot-' + '2' * 16
        self.assertEqual(logical_path(original + '/tools/a'), logical_path(moved + '/tools/a'))
        self.assertNotEqual(logical_path(original + '/tools/a'), logical_path(moved + '/tools/b'))
        for base in (original, moved):
            self.env = replace(self.env, sdk=base + '/SDKs/one', toolchain_bin=base + '/tools/a')
            self.build()
        self.assertEqual(len(self.calls), 1)
        self.env = replace(self.env, sdk=moved + '/SDKs/two')
        self.build()
        self.assertEqual(len(self.calls), 2)
        self.assertIn(self.env.sdk, self.calls[-1])

    def test_no_outputs(self):
        engine = BuildEngine(self.env, self.graph, {})
        with patch.object(BuildEnv, 'tool', return_value='swiftc'), patch.object(engine, '_run', return_value=(0, '', 0)):
            with self.assertRaises(CompileError):
                engine.compile_target(self.spec)
        self.assertFalse(engine.state_file.exists())

    def test_native_cache_and_archive_retry(self):
        source = self.src / 'Demo.c'
        source.write_text('int demo = 1;\n')
        spec = TargetSpec('Native', 'Demo', self.src, 'c', sources=['Demo.c'])
        graph = BuildGraph({'Native': spec}, {}, {})
        fail_archive = False

        def record(cmd):
            self.calls.append(cmd[0])
            if cmd[0] == 'clang':
                (self.root / cmd[cmd.index('-o') + 1]).write_bytes(source.read_bytes())
            else:
                self.assertEqual(cmd[:2], ['ar', 'rcs'])
                (self.root / cmd[2]).write_bytes(b'incomplete' if fail_archive else b'archive')
                if fail_archive:
                    return 1, 'failure', 0
            return 0, '', 0

        def build():
            engine = BuildEngine(self.env, graph, {'include': self.src})
            with patch.object(BuildEnv, 'tool', side_effect=lambda name: name), patch.object(engine, '_run', side_effect=record):
                engine.build_targets(['Native'])

        build()
        build()
        self.assertEqual(self.calls, ['clang', 'ar'])
        state = self.root / 'out/state.json'
        self.assertNotIn(str(self.root), state.read_text())
        stamp = source.stat().st_mtime_ns
        source.write_text('int demo = 2;\n')
        os.utime(source, ns=(stamp, stamp))
        fail_archive = True
        with self.assertRaises(CompileError):
            build()
        self.assertNotIn('c:Native', json.loads(state.read_text())['targets'])
        source.write_text('int demo = 1;\n')
        fail_archive = False
        build()
        self.assertEqual(self.calls, ['clang', 'ar'] * 3)
        self.assertEqual(next((self.root / 'out/libs').glob('*.a')).read_bytes(), b'archive')

    def test_failed_compile(self):
        engine = BuildEngine(self.env, self.graph, {})
        with patch.object(BuildEnv, 'tool', return_value='swiftc'), patch.object(engine, '_run', return_value=(1, 'failure', 0)):
            with self.assertRaises(CompileError):
                engine.compile_target(self.spec)
        self.assertFalse(engine.state_file.exists())
