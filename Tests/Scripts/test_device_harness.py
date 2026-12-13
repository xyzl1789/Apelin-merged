#!/usr/bin/env python3
"""离线验证设备运行器投递顺序及工具链占用保护，不连接设备。"""
import contextlib
import importlib.util
import io
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("device_harness", ROOT / "Scripts/device.py")
device = importlib.util.module_from_spec(spec)
spec.loader.exec_module(device)


class FakeTarget:
    def __init__(self, projects=(), running=True):
        self.facts = {
            "toolchainProjects": list(projects), "toolchains": [{"installationID": "fixture"}],
            "packages": {}, "sdks": ["fixture"], "inbox": [], "projects": [], "orphanSDKs": [],
        }
        self.actions = []
        self.running = running

    def gather(self):
        return self.facts

    def require_apelin(self):
        return self.facts

    def describe(self):
        return "离线测试目标"

    def app_running(self):
        return self.running

    def stop_app(self):
        self.actions.append("stop")
        self.running = False

    def run(self, command, **kwargs):
        self.actions.append("upload")
        return b""

    def open_app(self, fresh=False):
        if fresh:
            raise AssertionError("脚本投递后不能再关闭应用")
        self.actions.append("open")


class OfflineRun(device.Run):
    def wait_for_idle(self):
        self.target.actions.append("idle")

    def act(self, action):
        self.target.actions.append("setup")

    def start_hooks(self, tag):
        self.target.actions.append("hooks")

    def finish_hooks(self):
        return []

    def save(self):
        pass

    def find_run(self, tag):
        self.target.actions.append("find")

    def follow(self):
        self.target.actions.append("follow")

    def check_output(self):
        pass


class DeviceHarnessTests(unittest.TestCase):
    def execute(self, target, entry=None, no_setup=False):
        options = SimpleNamespace(explicit=True, force=False, no_setup=no_setup, keep=True)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fixture.json"
            path.write_text('{"steps": []}', encoding="utf-8")
            run = OfflineRun(target, "离线回归", path, entry or {}, options)
            with contextlib.redirect_stdout(io.StringIO()):
                run.execute()
            return run

    def test_close_precedes_upload_and_launch(self):
        target = FakeTarget()
        self.assertEqual(self.execute(target).status, "PASS")
        self.assertEqual(target.actions, ["idle", "hooks", "stop", "upload", "open", "find", "follow"])

    def test_already_closed_app_is_not_stopped(self):
        target = FakeTarget(running=False)
        self.execute(target)
        self.assertNotIn("stop", target.actions)
        self.assertLess(target.actions.index("upload"), target.actions.index("open"))

    def test_user_project_blocks_toolchain_removal(self):
        target = FakeTarget(projects=["用户项目"])
        run = self.execute(target, {"needs": ["installed-toolchain", "!toolchain-in-use"]})
        self.assertEqual(run.status, "SKIP")
        self.assertEqual(target.actions, [])

    def test_test_project_released_by_setup_is_allowed(self):
        target = FakeTarget(projects=["Hello"])
        run = self.execute(target, {
            "needs": ["!toolchain-in-use"], "before": [{"removeProject": "Hello"}],
        })
        self.assertEqual(run.status, "PASS")
        self.assertEqual(target.facts["toolchainProjects"], ["Hello"], "前置条件不能改写已采集事实")

    def test_no_setup_keeps_project_in_use(self):
        target = FakeTarget(projects=["Hello"])
        run = self.execute(target, {
            "needs": ["!toolchain-in-use"], "before": [{"removeProject": "Hello"}],
        }, no_setup=True)
        self.assertEqual(run.status, "SKIP")
        self.assertEqual(target.actions, [])

    def test_setup_cannot_release_unrelated_project(self):
        target = FakeTarget(projects=["Hello", "用户项目"])
        run = self.execute(target, {
            "needs": ["!toolchain-in-use"], "before": [{"removeProject": "Hello"}],
        })
        self.assertEqual(run.status, "SKIP")

    def test_stop_failure_prevents_upload(self):
        target = FakeTarget()
        def refuse():
            raise device.HarnessError("应用没有退出")
        target.stop_app = refuse
        with self.assertRaises(device.HarnessError):
            self.execute(target)
        self.assertNotIn("upload", target.actions)

    def test_manifest_remains_valid(self):
        self.assertEqual(device.lint(), [])


if __name__ == "__main__":
    unittest.main()
