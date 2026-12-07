#!/usr/bin/env python3
"""桌宠呈现只读边界的源码核对；不是 Swift 类型检查或真机状态测试。"""
from pathlib import Path
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
PIN = "93341227eb0d54e5e2cbc53bfe93135f73f8d5f5"


def read(path):
    return (ROOT / path).read_text()


class PetStatusPresentationContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.protocol = read("Packages/ApelinKit/Sources/ApelinProtocol/Operations/PetHUD.swift")
        cls.host = read("Apelind/Session/Notice/PetHUDSessionSupervisor.swift")
        cls.client = read("Apelin/Service/PetHUDSupervisor.swift")
        cls.projection = cls.host.split("private func settingsPresentation()", 1)[1].split("func configureActionHandlers", 1)[0]
        cls.original = subprocess.check_output(["git", "show", f"{PIN}:Luros/PetHUD/PetHUDController.swift"],
                                               cwd=ROOT, text=True)

    def test_protocol_is_optional_and_unknown_values_remain_unknown(self):
        self.assertIn("public var presentation: PetHUDPresentation?", self.protocol)
        self.assertIn("presentation: PetHUDPresentation? = nil", self.protocol)
        self.assertIn("decodeIfPresent(String.self, forKey: .presentation)", self.protocol)
        self.assertIn(".flatMap { PetHUDPresentation(rawValue: $0) }", self.protocol)
        self.assertNotIn("?? .stopped", self.protocol)
        self.assertNotIn("?? .running", self.protocol)

    def test_running_needs_matching_authenticated_process_and_window(self):
        for marker in ("guard !stopping, let lastStatusProbe", "guard ready, windowReady, model.pending == nil",
                       "model.running == peer.identity", "held?.identity == peer.identity",
                       "case let .petHUD(interactive, _) = peer.identity.role"):
            self.assertIn(marker, self.projection)
        self.assertIn("return interactive ? .runningInteractive : .runningPassThrough", self.projection)
        self.assertNotIn("configuration.", self.projection)
        self.assertNotIn("summary", self.projection)

    def test_unknown_probe_cannot_look_stopped_and_live_identity_blocks_off(self):
        self.assertIn("case .unavailable:\n            return nil", self.projection)
        self.assertIn("model.running == nil, held == nil, launch == nil, model.failure == nil", self.projection)
        self.assertIn("case .absent:", self.projection)
        self.assertIn("return .stopped", self.projection)

    def test_stage_uses_existing_effects_not_new_control_actions(self):
        self.assertIn("case let .stop(_, expected) = model.pending, expected == peer.identity", self.projection)
        self.assertIn("case .start = model.pending", self.projection)
        for forbidden in ("await", "requestStop(", "model.request(", "Self.start(", "manualActivation =", "configuration ="):
            self.assertNotIn(forbidden, self.projection)

    def test_probe_has_current_revision_and_is_cleared_at_boundaries(self):
        self.assertIn("guard isCurrent(revision) else { return }\n        lastStatusProbe = probe", self.host)
        self.assertIn("let revision = intentRevision\n        lastStatusProbe = nil", self.host)
        configure = self.host.split("func configure(_ request:", 1)[1].split("func holdsHost()", 1)[0]
        self.assertIn("intentRevision = UUID()\n        windowReady = false\n        lastStatusProbe = nil", configure)
        exit_block = self.host.split("private func recordExit(", 1)[1].split("private func requestStop", 1)[0]
        self.assertIn("lastStatusProbe = nil", exit_block)
        transition = self.host.split("private func requestPassThrough(", 1)[1].split("private func actionDirectory", 1)[0]
        self.assertIn("lastStatusProbe = nil", transition)
        shutdown = self.host.split("func shutdown()", 1)[1].split("private nonisolated static func connect", 1)[0]
        self.assertIn("lastStatusProbe = nil", shutdown)

    def test_client_uses_exact_fixed_original_words_and_keeps_real_errors(self):
        expected = {"Off", "Starting…", "Stopping…", "Running · Interactive", "Running · Pass-Through"}
        actual = set(re.findall(r'String\(localized: "([^"\n]+)"\)', self.client))
        self.assertEqual(actual, expected)
        for value in expected:
            self.assertIn(f'String(localized: "{value}")', self.original)
        self.assertIn("default: summary = state.summary", self.client)
        self.assertIn(".some(.runningInteractive) where state.windowReady", self.client)
        self.assertIn(".some(.runningPassThrough) where state.windowReady", self.client)

    def test_swift_compatibility_regressions_are_present_not_claimed_executed(self):
        tests = read("Packages/ApelinKit/Tests/ApelinProtocolTests/PetHUDPresentationTests.swift")
        for marker in ("testLegacyStatusDoesNotInventPresentation", "testKnownPresentationRoundTripsWithoutChangingExistingFields",
                       "testFuturePresentationFallsBackWithoutGuessingRunningOrOff", "testPresentationDoesNotRelaxRequiredIdentityFields"):
            self.assertIn(marker, tests)


if __name__ == "__main__":
    unittest.main(verbosity=2)
