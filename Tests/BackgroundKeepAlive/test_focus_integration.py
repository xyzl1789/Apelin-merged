#!/usr/bin/env python3
"""前台适配的依赖接入与原版差异检查；不替代安装后验收。"""
import hashlib
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))

class FocusIntegration(unittest.TestCase):
    def test_only_reviewed_original_files_changed(self):
        base = ROOT / "Packages/ApelinDiagnostics/Vendor/icli"
        upstream = json.loads((base / "UPSTREAM.json").read_text())
        changed = set()
        for row in upstream["files"]:
            path = base / row["path"]
            self.assertTrue(path.is_file(), row["path"])
            if hashlib.sha256(path.read_bytes()).hexdigest() != row["sha256"]:
                changed.add(row["path"])
        self.assertEqual(changed, {"Sources/IcliLaunchPrivate/Launch.m", "Sources/IcliKit/Apps/Apps.swift"})
        self.assertEqual(upstream["revision"], "62a07b896db2e4b88f28e627f15f22f9f7d86deb")

    def test_build_graph_uses_the_fixed_local_dependency(self):
        from Scripts.ondevice.manifests import build_graph
        graph = build_graph()
        for name in ("IcliLaunchPrivate", "IcliKit"):
            path = graph.targets[name].path
            self.assertIn("ApelinDiagnostics/Vendor/icli", str(path))
        from Scripts.ondevice.compiler import BuildEngine
        _, c_files = BuildEngine.collect_sources(None, graph.targets["IcliLaunchPrivate"])
        self.assertIn("FocusBridge.m", [path.name for path in c_files])

    def test_lock_files_and_license_inventory_agree(self):
        for relative in ("Packages/ApelinDiagnostics/Package.resolved", "Apelin.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"):
            pins = json.loads((ROOT / relative).read_text())["pins"]
            self.assertNotIn("icli", [pin["identity"] for pin in pins])
        review = json.loads((ROOT / "Licenses/review.json").read_text())["notices"]
        self.assertNotIn("icli/LICENSE", review)
        text = (ROOT / "Licenses/icli/LICENSE").read_text()
        self.assertEqual(hashlib.sha256(text.encode()).hexdigest(), review["vendored/icli"]["sha256"])

if __name__ == "__main__":
    unittest.main()
