#!/usr/bin/env python3
"""离线执行内置 Frida 脚本的真实函数；不联网、不安装、不注入、不运行 Mach-O。"""
import ast
import contextlib
import io
import os
from pathlib import Path
import re
import stat
import struct
import tarfile
import tempfile
import textwrap
import unittest
from unittest import mock
import zipfile

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "Packages/ApelinAgent/Sources/ApelinAgent/Skills/BuiltIn/FridaDebugging.swift"
TEXT = SOURCE.read_text(encoding="utf-8")
BODY_MATCH = re.search(r'body: #"""\n(.*?)\n        """#,', TEXT, re.S)
if BODY_MATCH is None:
    raise RuntimeError("没有找到 Frida 技能正文")
SKILL_BODY = " ".join(BODY_MATCH.group(1).split())
MATCH = re.search(r'static let fridaIOSStageScript = #"""\n(.*?)\n    """#', TEXT, re.S)
if MATCH is None:
    raise RuntimeError("没有找到生产脚本")
SCRIPT = textwrap.dedent(MATCH.group(1))
ast.parse(SCRIPT)
NS = {"__name__": "frida_stage_offline"}
exec(compile(SCRIPT, str(SOURCE), "exec"), NS)

FLATTEN_MATCH = re.search(r'static let fridaObjCBridgeFlattenScript = #"""\n(.*?)\n    """#', TEXT, re.S)
if FLATTEN_MATCH is None:
    raise RuntimeError("没有找到 ObjC 桥拍平脚本")
FLATTEN = textwrap.dedent(FLATTEN_MATCH.group(1))
ast.parse(FLATTEN)


def dylib(path, command=0xC):
    raw = path.encode() + b"\0"
    size = (24 + len(raw) + 7) & ~7
    return struct.pack("<IIIIII", command, size, 24, 0, 0, 0) + raw.ljust(size - 24, b"\0")


def macho(*, appkit=True, chained=False, binding=None, lazy=None):
    commands = [struct.pack("<IIIIII", 0x32, 24, 1, 0xB0000, 0xB0000, 0)]
    if appkit:
        commands.append(dylib("/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"))
    commands.append(dylib("/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation"))
    if chained:
        commands.append(struct.pack("<IIII", 0x80000034, 16, 0, 0))
    info_index = len(commands)
    commands.append(bytes(48))
    header_size = 32 + sum(map(len, commands))
    binding = binding if binding is not None else b"\x11\x40_NSZeroRect\0\x90\0"
    lazy = lazy if lazy is not None else b"\x11\x40_OBJC_CLASS_$_NSApplication\0\x90\0"
    commands[info_index] = struct.pack("<12I", 0x80000022, 48, 0, 0, header_size, len(binding),
                                       0, 0, header_size + len(binding), len(lazy), 0, 0)
    header = struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 8, len(commands), sum(map(len, commands)), 0, 0)
    return bytearray(header + b"".join(commands) + binding + lazy), header_size, info_index


class StageTests(unittest.TestCase):
    def setUp(self):
        (ROOT / "build").mkdir(exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(prefix="frida-offline-", dir=ROOT / "build")
        self.root = Path(self.temporary.name)

    def tearDown(self):
        self.temporary.cleanup()

    def target(self, value):
        with mock.patch.object(NS["tempfile"], "gettempdir", return_value=str(self.root)):
            return NS["validate_target"](value)

    def archive(self, entries):
        path = self.root / "fixture.whl"
        with zipfile.ZipFile(path, "w") as archive:
            for name, content in entries:
                archive.writestr(name, content)
        return path

    def valid_entries(self):
        return [("frida/_frida.abi3.so", b"not executed"), ("frida/__init__.py", b""),
                ("frida-17.0.0.dist-info/METADATA", b"Version: 17.0.0\n")]

    def test_production_script_is_registered_and_not_a_second_python_copy(self):
        registry = (ROOT / "Packages/ApelinAgent/Sources/ApelinAgent/Skills/BuiltInSkills.swift").read_text()
        self.assertIn("fridaDebugging,", registry)
        self.assertIn('name: "apelin-frida-debugging"', TEXT)
        self.assertIn('"frida_ios_stage.py": fridaIOSStageScript', TEXT)
        self.assertIn('"frida_objc_bridge_flatten.py": fridaObjCBridgeFlattenScript', TEXT)
        self.assertNotIn("luros_", TEXT)
        self.assertNotIn("shutil.rmtree(target)", SCRIPT)

    def test_objc_bridge_flatten_joins_members_and_refuses_bad_input(self):
        ns = {"__name__": "frida_objc_bridge_offline"}
        exec(compile(FLATTEN, str(SOURCE), "exec"), ns)
        joined = ns["strip"]("import a from './lib/a.js';\nexport const x = 1;\nexport default y;\n")
        self.assertNotIn("import ", joined)
        self.assertNotIn("export ", joined)
        self.assertIn("const x = 1;", joined)

        package = self.root / "package"
        (package / "lib").mkdir(parents=True)
        (package / "index.js").write_text("export const runtime = 1;\nimport './lib/api.js';\n", encoding="utf-8")
        (package / "lib/api.js").write_text("export function f(){}\n", encoding="utf-8")
        (package / "lib/fastpaths.js").write_text("export class C {}\n", encoding="utf-8")
        files = ns["read_package"](str(package))
        self.assertEqual(sorted(files), ["index.js", "lib/api.js", "lib/fastpaths.js"])

        archive = self.root / "bridge.tgz"
        with tarfile.open(archive, "w:gz") as handle:
            handle.add(package, arcname="package")
        packed = ns["read_tgz"](str(archive))
        self.assertEqual(sorted(packed), ["index.js", "lib/api.js", "lib/fastpaths.js"])

        escape = self.root / "escape.tgz"
        with tarfile.open(escape, "w:gz") as handle:
            handle.add(package / "index.js", arcname="package/../index.js")
        with self.assertRaises(ValueError):
            ns["read_tgz"](str(escape))

    def test_skill_requires_scoped_service_cleanup(self):
        section = TEXT.split('### 每次按需启停服务', 1)[1].split('## 二、', 1)[0]
        for phrase in ('初始', '已加载、未运行', '本次启动且确定不再使用', '失败、超时和取消',
                       '实例已变化', '稍后再查一次', 'KeepAlive', '明确同意', '停止授权', '不改常驻设置'):
            self.assertIn(phrase, section)
        steps = section.split('icli svc start <标签>')
        self.assertEqual(len(steps), 2)
        before_stop, after_stop = steps[1].split('icli svc stop <标签>')
        for phase in (steps[0], before_stop, after_stop):
            self.assertIn('icli svc status <标签>', phase)

    def test_skill_documents_socket_backend_and_attach_evidence(self):
        for phrase in [
            "frida.get_local_device()",
            "frida.DeviceManager.with_socket_backend_only()",
            'manager.get_device("socket")',
            "device.enumerate_processes()",
            'device.attach(pid, realm="native")',
            "不代表 attach 成功",
            "进程枚举成功只证明服务端看见它",
            "不证明目标未被 iOS 挂起",
            "前台不是 Frida API 的硬性条件",
            "后台 App 可按当前 PID 尝试一次",
            "用户同意且可操作时",
            "前台状态查询失败本身也不等于不能附加",
            "daemon／extension",
            "不连续重试",
            "不修复 helper",
            "仍可对核实后的 PID 做一次 attach 测试",
        ]:
            with self.subTest(phrase=phrase):
                self.assertIn(phrase, SKILL_BODY)

    def test_platform_frameworks_and_weak_imports_are_patched_in_place(self):
        data, start, _ = macho()
        length = len(data)
        log = NS["patch_macho"](data)
        self.assertEqual(struct.unpack_from("<II", data, 40), (2, 0xC0000))
        self.assertEqual(struct.unpack_from("<I", data, 56)[0], 0x80000018)
        self.assertIn(NS["UIKIT"] + b"\0", data)
        self.assertNotIn(b".framework/Versions/", data)
        self.assertEqual(data[start + 1], 0x41)
        lazy_start = start + len(b"\x11\x40_NSZeroRect\0\x90\0")
        self.assertEqual(data[lazy_start + 1], 0x41)
        self.assertEqual(len(data), length)
        self.assertTrue(log)

    def test_unrelated_symbols_keep_their_flags(self):
        data, start, _ = macho(appkit=False, binding=b"\x11\x40_malloc\0\x90\0", lazy=b"")
        NS["patch_macho"](data)
        self.assertEqual(data[start + 1], 0x40)

    def test_chained_fixups_are_refused_without_modifying_input(self):
        data, _, _ = macho(chained=True)
        before = bytes(data)
        with self.assertRaisesRegex(ValueError, "链式"):
            NS["patch_macho"](data)
        self.assertEqual(bytes(data), before)

    def test_truncated_and_wrong_architecture_are_refused(self):
        for payload in [b"", bytes(31), bytes(64), struct.pack("<II", 0xCAFEBABE, 1) + bytes(64)]:
            with self.subTest(payload=payload[:8]), self.assertRaises(ValueError):
                NS["patch_macho"](bytearray(payload))

    def test_command_size_count_and_name_offsets_are_checked(self):
        for offset, value in [(16, 10000), (20, 0xFFFFFFFF), (36, 7), (36, 0), (64, 0)]:
            data, _, _ = macho()
            struct.pack_into("<I", data, offset, value)
            before = bytes(data)
            with self.subTest(offset=offset, value=value), self.assertRaises(ValueError):
                NS["patch_macho"](data)
            self.assertEqual(bytes(data), before)

    def test_bind_range_and_unknown_opcodes_fail_atomically(self):
        for stream in [b"\x20\x80", b"\x40_missing", b"\xD0", b"\xE0"]:
            data, _, _ = macho(binding=stream, lazy=b"")
            before = bytes(data)
            with self.subTest(stream=stream), self.assertRaises(ValueError):
                NS["patch_macho"](data)
            self.assertEqual(bytes(data), before)
        for off, size in [(-1, 1), (2, 5), (0, -1)]:
            with self.assertRaises(ValueError):
                NS["weaken"](bytearray(b"abc"), off, size, set(), set())

    def test_uleb_rejects_unterminated_and_oversized_integers(self):
        self.assertEqual(NS["uleb"](bytearray(b"\x81\x01"), 0, 2), (129, 2))
        for raw in [b"\x80", b"\x80" * 12]:
            with self.assertRaises(ValueError):
                NS["uleb"](bytearray(raw), 0, len(raw))

    def test_bind_done_resets_the_lazy_symbol_state(self):
        data = bytearray(b"\x11\x40_NSZeroRect\0\0\x90\0")
        self.assertEqual(NS["weaken"](data, 0, len(data), {1}, NS["WEAK_NAMES"]), [])

    def test_target_must_be_a_fresh_private_child_of_temporary_root(self):
        destination = self.root / "apelin-frida-new"
        self.assertEqual(self.target(str(destination)), str(destination.resolve()))
        self.assertFalse(destination.exists(), "路径检查本身不能创建或删除目录")
        for path in ["", "/", str(self.root), str(self.root / "other"), str(self.root / "apelin-frida-"),
                     str(self.root / "nested/apelin-frida-new"), "\0"]:
            with self.subTest(path=path), self.assertRaises(ValueError):
                self.target(path)

    def test_existing_output_and_symlink_are_never_deleted(self):
        existing = self.root / "apelin-frida-existing"
        existing.mkdir()
        marker = existing / "keep"
        marker.write_text("保留")
        link = self.root / "apelin-frida-link"
        link.symlink_to(existing, target_is_directory=True)
        for path in [existing, link]:
            with self.assertRaises(ValueError):
                self.target(str(path))
        self.assertEqual(marker.read_text(), "保留")
        self.assertTrue(link.is_symlink())

    def test_valid_wheel_extracts_only_the_two_package_roots(self):
        archive = self.archive(self.valid_entries())
        output = self.root / "out"
        output.mkdir()
        so = NS["extract_wheel"](str(archive), str(output))
        self.assertEqual(Path(so).read_bytes(), b"not executed")
        self.assertEqual(sorted(p.name for p in output.iterdir()), ["frida", "frida-17.0.0.dist-info"])

    def test_zip_traversal_and_unexpected_roots_are_rejected_before_writing(self):
        for name in ["../outside", "/outside", "frida/../../outside", "frida\\outside", "other/file"]:
            archive = self.archive(self.valid_entries() + [(name, b"x")])
            output = self.root / "out"
            output.mkdir(exist_ok=True)
            with self.subTest(name=name), self.assertRaises(ValueError):
                NS["extract_wheel"](str(archive), str(output))
            self.assertEqual(list(output.iterdir()), [])

    def test_zip_symlinks_and_missing_metadata_are_rejected(self):
        member = zipfile.ZipInfo("frida/link")
        member.create_system = 3
        member.external_attr = (stat.S_IFLNK | 0o777) << 16
        archive = self.archive(self.valid_entries() + [(member, b"/somewhere")])
        with self.assertRaises(ValueError):
            NS["extract_wheel"](str(archive), str(self.root / "out"))
        archive = self.archive([("frida/_frida.abi3.so", b"x")])
        with self.assertRaises(ValueError):
            NS["extract_wheel"](str(archive), str(self.root / "out"))

    def test_versions_do_not_allow_arbitrary_requirement_text(self):
        self.assertEqual(NS["version_string"]("17.5.2"), "17.5.2")
        for value in ["", "17", "../17.0.0", "17.0.0 --extra-index-url=x", "17.0.0\n"]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                NS["version_string"](value)

    def test_pip_reuses_existing_install_and_only_adds_missing_py39_dependency(self):
        with mock.patch.dict(NS, {"sys": mock.Mock(executable="python3", version_info=(3, 9))}), \
             mock.patch.object(NS["importlib"].util, "find_spec", side_effect=lambda name: object()), \
             mock.patch.object(NS["subprocess"], "check_call") as call:
            NS["ensure_pip_and_deps"](None)
            call.assert_not_called()
        with mock.patch.dict(NS, {"sys": mock.Mock(executable="python3", version_info=(3, 9))}), \
             mock.patch.object(NS["importlib"].util, "find_spec", side_effect=lambda name: object() if name == "pip" else None), \
             mock.patch.object(NS["subprocess"], "check_call") as call:
            NS["ensure_pip_and_deps"]("https://mirror.example/simple")
            argv = call.call_args.args[0]
            self.assertIn("typing_extensions", argv)
            self.assertIn("--user", argv)
            self.assertIn("--no-cache-dir", argv)
            self.assertNotIn("--upgrade", argv)

    def test_existing_target_stops_before_download_or_dependencies(self):
        target = self.root / "apelin-frida-existing"
        target.mkdir()
        with mock.patch.object(NS["sys"], "argv", ["stage", "--target", str(target)]), \
             mock.patch.object(NS["tempfile"], "gettempdir", return_value=str(self.root)), \
             mock.patch.dict(NS, {"ensure_pip_and_deps": mock.Mock(), "download_wheel": mock.Mock()}):
            with self.assertRaises(ValueError):
                NS["main"]()
            NS["ensure_pip_and_deps"].assert_not_called()
            NS["download_wheel"].assert_not_called()

    def test_check_mode_queries_only_and_does_not_import_frida(self):
        with mock.patch.object(NS["sys"], "argv", ["stage", "--check"]), \
             mock.patch.dict(NS, {"server_path": lambda: "/logical/frida-server", "ensure_pip_and_deps": mock.Mock()}), \
             mock.patch.object(NS["subprocess"], "check_output", return_value="17.0.0\n"), \
             mock.patch.object(NS["subprocess"], "check_call") as call, contextlib.redirect_stdout(io.StringIO()) as output:
            NS["main"]()
            self.assertIn('"serverVersion": "17.0.0"', output.getvalue())
            call.assert_not_called()
            NS["ensure_pip_and_deps"].assert_not_called()

    def test_zip_alias_paths_are_rejected_before_extraction(self):
        for name in ["frida//alias", "frida/./alias", "./frida/alias", "frida//"]:
            archive = self.archive(self.valid_entries() + [(name, b"x")])
            output = self.root / "out"
            output.mkdir(exist_ok=True)
            with self.subTest(name=name), self.assertRaises(ValueError):
                NS["extract_wheel"](str(archive), str(output))
            self.assertEqual(list(output.iterdir()), [])
        archive = self.archive(self.valid_entries() + [("frida/", b""), ("frida", b"x")])
        with self.assertRaisesRegex(ValueError, "重复"):
            NS["extract_wheel"](str(archive), str(output))
        self.assertEqual(list(output.iterdir()), [])

    def test_full_staging_runs_real_patch_but_mocks_network_and_signer(self):
        data, _, _ = macho()
        archive = self.archive([("frida/_frida.abi3.so", bytes(data)), ("frida/__init__.py", b""),
                                ("frida-17.0.0.dist-info/METADATA", b"Version: 17.0.0\n")])
        original = archive.read_bytes()
        target = self.root / "apelin-frida-complete"
        dependencies = mock.Mock()
        downloader = mock.Mock(return_value=str(archive))
        with mock.patch.object(NS["sys"], "argv", ["stage", "--target", str(target)]), \
             mock.patch.object(NS["os"], "geteuid", return_value=501), \
             mock.patch.object(NS["tempfile"], "gettempdir", return_value=str(self.root)), \
             mock.patch.object(NS["shutil"], "which", return_value="ldid"), \
             mock.patch.dict(NS, {"server_path": lambda: "/logical/frida-server",
                                  "ensure_pip_and_deps": dependencies, "download_wheel": downloader}), \
             mock.patch.object(NS["subprocess"], "check_output", return_value="17.0.0\n") as version, \
             mock.patch.object(NS["subprocess"], "check_call") as signer, \
             contextlib.redirect_stdout(io.StringIO()) as output:
            NS["main"]()
        so = target / "frida/_frida.abi3.so"
        self.assertEqual(struct.unpack_from("<II", so.read_bytes(), 40), (2, 0xC0000))
        self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(so.stat().st_mode), 0o755)
        signer.assert_called_once_with(["ldid", "-S", str(so)])
        version.assert_called_once_with(["/logical/frida-server", "--version"], text=True, timeout=15)
        dependencies.assert_called_once_with(None)
        downloader.assert_called_once()
        self.assertEqual(downloader.call_args.args[:2], ("17.0.0", None))
        self.assertEqual(archive.read_bytes(), original)
        self.assertEqual(sorted(p.name for p in target.iterdir()), ["frida", "frida-17.0.0.dist-info"])
        self.assertIn("尚未安装或验证导入", output.getvalue())

    def test_version_mismatch_stops_before_creating_or_installing(self):
        target = self.root / "apelin-frida-mismatch"
        dependencies, downloader = mock.Mock(), mock.Mock()
        with mock.patch.object(NS["sys"], "argv", ["stage", "--target", str(target), "--version", "17.0.1"]), \
             mock.patch.object(NS["os"], "geteuid", return_value=501), \
             mock.patch.object(NS["tempfile"], "gettempdir", return_value=str(self.root)), \
             mock.patch.dict(NS, {"server_path": lambda: "/logical/frida-server",
                                  "ensure_pip_and_deps": dependencies, "download_wheel": downloader}), \
             mock.patch.object(NS["subprocess"], "check_output", return_value="17.0.0\n"):
            with self.assertRaisesRegex(ValueError, "版本.*不一致"):
                NS["main"]()
        self.assertFalse(target.exists())
        dependencies.assert_not_called()
        downloader.assert_not_called()

    def test_explicit_version_cannot_bypass_a_missing_server(self):
        target = self.root / "apelin-frida-no-server"
        dependencies = mock.Mock()
        with mock.patch.object(NS["sys"], "argv", ["stage", "--target", str(target), "--version", "17.0.0"]), \
             mock.patch.object(NS["os"], "geteuid", return_value=501), \
             mock.patch.object(NS["tempfile"], "gettempdir", return_value=str(self.root)), \
             mock.patch.dict(NS, {"server_path": mock.Mock(side_effect=ValueError("没有找到 frida-server")),
                                  "ensure_pip_and_deps": dependencies}):
            with self.assertRaisesRegex(ValueError, "没有找到"):
                NS["main"]()
        self.assertFalse(target.exists())
        dependencies.assert_not_called()

    def test_root_cannot_start_staging_or_dependencies(self):
        target = self.root / "apelin-frida-root"
        dependencies, server = mock.Mock(), mock.Mock()
        with mock.patch.object(NS["sys"], "argv", ["stage", "--target", str(target)]), \
             mock.patch.object(NS["os"], "geteuid", return_value=0), \
             mock.patch.object(NS["tempfile"], "gettempdir", return_value=str(self.root)), \
             mock.patch.dict(NS, {"server_path": server, "ensure_pip_and_deps": dependencies}):
            with self.assertRaisesRegex(ValueError, "不能用 root"):
                NS["main"]()
        self.assertFalse(target.exists())
        server.assert_not_called()
        dependencies.assert_not_called()

    def test_missing_signer_stops_before_creating_or_installing(self):
        target = self.root / "apelin-frida-no-signer"
        dependencies = mock.Mock()
        with mock.patch.object(NS["sys"], "argv", ["stage", "--target", str(target)]), \
             mock.patch.object(NS["os"], "geteuid", return_value=501), \
             mock.patch.object(NS["tempfile"], "gettempdir", return_value=str(self.root)), \
             mock.patch.object(NS["shutil"], "which", return_value=None), \
             mock.patch.dict(NS, {"server_path": lambda: "/logical/frida-server",
                                  "ensure_pip_and_deps": dependencies}), \
             mock.patch.object(NS["subprocess"], "check_output", return_value="17.0.0\n"):
            with self.assertRaisesRegex(ValueError, "缺少 ldid"):
                NS["main"]()
        self.assertFalse(target.exists())
        dependencies.assert_not_called()

    def test_missing_pip_uses_user_bootstrap_without_upgrading(self):
        with mock.patch.dict(NS, {"sys": mock.Mock(executable="python3", version_info=(3, 11))}), \
             mock.patch.object(NS["importlib"].util, "find_spec", return_value=None), \
             mock.patch.object(NS["subprocess"], "check_call") as call:
            NS["ensure_pip_and_deps"](None)
            call.assert_called_once_with(["python3", "-m", "ensurepip", "--user"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
