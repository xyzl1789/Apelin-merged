#!/usr/bin/env python3
"""Regression tests for the app exit-call checker."""

import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
CHECKER_PATH = ROOT / "Scripts" / "check-app-exits.py"
SPEC = importlib.util.spec_from_file_location("check_app_exits", CHECKER_PATH)
CHECKER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECKER)


class AppExitRuleTests(unittest.TestCase):
    def test_explicit_child_role_exits_are_allowed_in_main(self):
        source = "\n".join(
            (
                "exit(PetHUDHost.run(interactive: interactive, instance: instance))",
                "exit(APPluginHostMain())",
                "exit(EX_USAGE)",
            )
        )
        self.assertEqual(CHECKER.check_sources({"Apelin/main.swift": source}), [])

    def test_other_exit_in_main_is_rejected(self):
        source = "exit(EX_USAGE)\nexit(0)"
        self.assertEqual(
            CHECKER.check_sources({"Apelin/main.swift": source}),
            ["Apelin/main.swift:2: exit(0)"],
        )

    def test_exit_in_another_app_source_is_rejected(self):
        self.assertEqual(
            CHECKER.check_sources({"Apelin/Feature.swift": "_exit(1)"}),
            ["Apelin/Feature.swift:1: _exit(1)"],
        )

    def test_quiet_exit_implementation_remains_the_allowed_exit_boundary(self):
        self.assertEqual(
            CHECKER.check_sources(
                {"Apelin/Application/QuietExit.swift": "exit(status)"}
            ),
            [],
        )

    def test_line_comments_do_not_trigger_the_rule(self):
        self.assertEqual(
            CHECKER.check_sources({"Apelin/Feature.swift": "    // exit(0)"}),
            [],
        )


if __name__ == "__main__":
    unittest.main()
