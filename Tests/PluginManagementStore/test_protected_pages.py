#!/usr/bin/env python3
"""只检查管理审核页的显式保护接线，不冒充 UIKit 或原生策略运行验收。"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
PAGES = ROOT / "Apelin/Interface/Settings/Plugins"


class ProtectedPluginPages(unittest.TestCase):
    def test_page_roots_marked_immediately_after_super(self):
        for name in ("PluginManagerController", "PluginDetailController", "PluginReviewController"):
            with self.subTest(page=name):
                source = (PAGES / f"{name}.swift").read_text()
                self.assertRegex(source, r"override func viewDidLoad\(\)\s*\{\s*super\.viewDidLoad\(\)\s*APPluginNativeSetProtectedRoot\(view, true\)")

    def test_every_actual_confirmation_alert_marked_before_present(self):
        counts = {"PluginManagerController": 1, "PluginDetailController": 2, "PluginReviewController": 1}
        for name, expected in counts.items():
            with self.subTest(page=name):
                source = (PAGES / f"{name}.swift").read_text()
                starts = list(re.finditer(r"let alert = UIAlertController\(", source))
                self.assertEqual(len(starts), expected)
                for match in starts:
                    end = source.find("present(alert,", match.end())
                    self.assertNotEqual(end, -1)
                    scope = source[match.start():end]
                    load = scope.find("alert.loadViewIfNeeded()")
                    protect = scope.find("APPluginNativeSetProtectedRoot(alert.view, true)")
                    self.assertGreaterEqual(load, 0)
                    self.assertGreater(protect, load)

    def test_review_cancel_does_not_consume_confirmation(self):
        source = (PAGES / "PluginReviewController.swift").read_text()
        confirmation = source.split("func confirmCommit()", 1)[1].split("private func commit()", 1)[0]
        self.assertIn('UIAlertAction(title: "取消", style: .cancel)', confirmation)
        self.assertNotIn("attempted = true", confirmation)
        self.assertIn("self?.commit()", confirmation)
        commit = source.split("private func commit()", 1)[1]
        self.assertLess(commit.index("guard !busy, !attempted"), commit.index("attempted = true"))

    def test_review_row_opens_protected_confirmation(self):
        source = (PAGES / "PluginReviewController.swift").read_text()
        selection = source.split("didSelectRowAt", 1)[1].split("func confirmCommit()", 1)[0]
        self.assertIn("confirmCommit()", selection)
        self.assertNotRegex(selection, r"(?<![A-Za-z])commit\(\)")


if __name__ == "__main__":
    unittest.main()
