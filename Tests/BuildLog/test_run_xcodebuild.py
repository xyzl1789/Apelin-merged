#!/usr/bin/env python3
"""用合成 Xcode 输出执行真实包装脚本，不编译或访问设备服务。"""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts/run-xcodebuild.sh"


class BuildLogTests(unittest.TestCase):
    def setUp(self):
        scratch = ROOT / ".build"
        scratch.mkdir(exist_ok=True)
        self.fixture = tempfile.TemporaryDirectory(prefix="build-log-", dir=scratch)
        self.addCleanup(self.fixture.cleanup)
        self.directory = Path(self.fixture.name)
        tools = self.directory / "bin"
        tools.mkdir()
        for name, body in {
            "xcodebuild": 'printf "%s" "${FIXTURE_LOG-}"\nexit "${FIXTURE_STATUS:?}"\n',
            "xcbeautify": 'if [[ "${FIXTURE_HIDE_LOG:-0}" == 1 ]]; then cat >/dev/null; else cat; fi\n',
        }.items():
            path = tools / name
            path.write_text("#!/bin/bash\nset -eu\n" + body, encoding="utf-8")
            path.chmod(0o755)
        self.env = os.environ.copy()
        self.env.update(PATH=str(tools) + os.pathsep + self.env["PATH"],
                        TMPDIR=str(self.directory), XCBUILD_LABEL="回归/日志", LC_ALL="C")

    def run_log(self, text, status=0, hide_log=False):
        self.env.update(FIXTURE_LOG=text, FIXTURE_STATUS=str(status),
                        FIXTURE_HIDE_LOG="1" if hide_log else "0")
        return subprocess.run(["bash", str(SCRIPT), "-scheme", "Synthetic"],
                              cwd=ROOT, env=self.env, text=True, capture_output=True, timeout=15)

    def test_numbered_swift_source_is_not_an_error(self):
        source = "24 | let error: Error\n   |          `- note: candidate\n** BUILD SUCCEEDED **\n"
        result = self.run_log(source)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("24 | let error: Error", result.stdout)
        self.assertEqual(result.stderr, "")

    def test_unnumbered_source_and_crlf_are_not_errors(self):
        result = self.run_log("  | let error: Error\r\n25 | case error: break\r\n")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_real_compiler_error_remains_a_failure(self):
        result = self.run_log("source.swift:3:7: error: 类型不匹配\n3 | let error: Error\n")
        self.assertEqual(result.returncode, 1)
        self.assertIn("类型不匹配", result.stderr)
        self.assertNotIn("3 | let error:", result.stderr)

    def test_real_error_is_read_before_beautifier(self):
        result = self.run_log("error: 真正的链接失败\n", hide_log=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("真正的链接失败", result.stderr)

    def test_original_exit_status_is_preserved(self):
        result = self.run_log("error: 编译失败\n", status=65)
        self.assertEqual(result.returncode, 65)

    def test_failure_without_diagnostic_keeps_log_tail(self):
        result = self.run_log("依赖解析失败的具体原因\n", status=69)
        self.assertEqual(result.returncode, 69)
        self.assertIn("依赖解析失败的具体原因", result.stderr)

    def test_failure_markers_remain_failures(self):
        for marker in ("** BUILD FAILED **", "** TEST FAILED **", "Testing failed:", "Failing tests:"):
            with self.subTest(marker=marker):
                self.assertEqual(self.run_log(marker + "\n").returncode, 1)

    def test_success_cleans_its_temporary_logs(self):
        result = self.run_log("** BUILD SUCCEEDED **\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(list(self.directory.glob("apelin-*")), [])


if __name__ == "__main__":
    unittest.main()
