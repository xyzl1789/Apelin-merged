#!/usr/bin/env python3
"""仅用项目内假 make 检查 CI 门禁，不编译、不打包、不访问生产服务。"""
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
RUNNER = ROOT / "Scripts/run-ci-host-checks.sh"


class CIHostGateTests(unittest.TestCase):
    def setUp(self):
        base = ROOT / ".build"
        base.mkdir(exist_ok=True)
        self.fixture = tempfile.TemporaryDirectory(prefix="ci-host-gate-", dir=base)
        self.addCleanup(self.fixture.cleanup)
        self.directory = Path(self.fixture.name)
        self.bin = self.directory / "bin"
        self.bin.mkdir()
        self.logs = self.directory / "runner"
        self.logs.mkdir()
        fake = self.bin / "make"
        fake.write_text('#!/bin/bash\nset -eu\nprintf "%s\\n" "$@" > "${CI_ARGS_FILE:?}"\n'
                        'printf "模拟回归输出 50%%\\r\\nerror: 合成失败诊断\\n"\n'
                        'for ((i=0; i<${CI_TRAILING_LINES:-0}; i++)); do printf "后续日志 %s\\n" "$i"; done\n'
                        'exit "${CI_MAKE_STATUS:?}"\n', encoding="utf-8")
        fake.chmod(0o755)
        self.env = os.environ.copy()
        self.env.update(PATH=str(self.bin) + os.pathsep + self.env["PATH"],
                        RUNNER_TEMP=str(self.logs), GITHUB_RUN_ID="123", GITHUB_RUN_ATTEMPT="1",
                        GITHUB_STEP_SUMMARY=str(self.directory / "summary.md"),
                        CI_ARGS_FILE=str(self.directory / "arguments.txt"), CI_MAKE_STATUS="0")

    def run_gate(self):
        return subprocess.run(["bash", str(RUNNER)], env=self.env, cwd=ROOT,
                              capture_output=True, text=True, timeout=15)

    def test_success_runs_full_harness_once(self):
        result = self.run_gate()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.directory / "arguments.txt").read_text().splitlines(),
                         ["harness", "SWIFTPM_SCRATCH=" + str(self.logs / "apelin-host-123-1")])
        self.assertIn("完整宿主回归通过", result.stdout)
        self.assertNotIn("::error", result.stdout)
        self.assertFalse((self.directory / "summary.md").exists())

    def test_failure_preserves_exit_status_and_diagnostics(self):
        self.env["CI_MAKE_STATUS"] = "7"
        result = self.run_gate()
        self.assertEqual(result.returncode, 7, result.stderr)
        self.assertIn("禁止后续打包与发布", result.stdout)
        self.assertIn("::error title=宿主回归诊断::模拟回归输出 50%25%0D", result.stdout)
        self.assertIn("合成失败诊断", (self.directory / "summary.md").read_text())
        self.assertIn(b"50%\r\n", (self.logs / "host-regressions.log").read_bytes())
        self.assertNotIn("::notice", result.stdout)

    def test_early_compiler_error_survives_long_traceback(self):
        self.env["CI_MAKE_STATUS"] = "6"
        self.env["CI_TRAILING_LINES"] = "100"
        result = self.run_gate()
        self.assertEqual(result.returncode, 6, result.stderr)
        self.assertIn("::error title=宿主回归诊断::error: 合成失败诊断", result.stdout)
        self.assertIn("::error title=宿主回归诊断::后续日志 99", result.stdout)
        self.assertNotIn("::notice", result.stdout)

    def test_missing_runner_variable_fails_before_make(self):
        for name in ("RUNNER_TEMP", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT"):
            with self.subTest(name=name):
                old = self.env.pop(name)
                result = self.run_gate()
                self.env[name] = old
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.directory / "arguments.txt").exists())

    def test_empty_runner_variable_fails_before_make(self):
        self.env["RUNNER_TEMP"] = ""
        result = self.run_gate()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.directory / "arguments.txt").exists())

    def test_invalid_run_identity_fails_before_make(self):
        for name in ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT"):
            with self.subTest(name=name):
                old = self.env[name]
                self.env[name] = "../错误轮次"
                result = self.run_gate()
                self.env[name] = old
                self.assertEqual(result.returncode, 64)
                self.assertFalse((self.directory / "arguments.txt").exists())

    def test_failure_needs_no_step_summary(self):
        self.env.pop("GITHUB_STEP_SUMMARY")
        self.env["CI_MAKE_STATUS"] = "9"
        result = self.run_gate()
        self.assertEqual(result.returncode, 9, result.stderr)
        self.assertIn("::error title=宿主回归失败", result.stdout)

    def test_workflows_preserve_original_packaging_path(self):
        # 用户选择恢复原出包流程；完整 harness 保留手动入口，不冒充已通过。
        for name, release_marker in (
            ("build-release.yml", "uses: softprops/action-gh-release@"),
            ("debug-build.yml", "- name: Create, upload and publish the release"),
        ):
            with self.subTest(name=name):
                workflow = (ROOT / ".github/workflows" / name).read_text()
                build = workflow.index("make deb")
                release = workflow.index(release_marker)
                self.assertLess(build, release)
                self.assertIn("SKIP_HARNESS=1", workflow)
                self.assertNotIn("run-ci-host-checks.sh", workflow)
                self.assertNotIn("host_regressions", workflow)
                self.assertNotIn("continue-on-error", workflow)
                self.assertNotIn("FAST=1", workflow)
                self.assertNotIn("always()", workflow[workflow.index("- name: Build and package"):build])

    def test_harness_typecheck_imports_production_native_modules(self):
        makefile = (ROOT / "Makefile").read_text()
        line = next(line for line in makefile.splitlines() if "swiftc" in line and "toolhost_modules" in line)
        for path in ("Shared/ProcessIdentity", "Shared/PetControl"):
            self.assertIn('-I "$(ROOT_DIR)/' + path + '"', line)
        self.assertRegex(RUNNER.read_text(), re.compile(r"make harness .*SWIFTPM_SCRATCH="))


if __name__ == "__main__":
    unittest.main()
