#!/usr/bin/env python3
"""通知标题同步接线检查；真实 Swift/CAS 行为由独立和宿主 harness 验证。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text()


class NoticeTitleContract(unittest.TestCase):
    def test_protocol_and_app_only_dispatch_are_wired(self):
        ops = read('Packages/ApelinKit/Sources/ApelinProtocol/AppOperation.swift')
        self.assertIn('case agentSetTitle', ops)
        self.assertIn('AgentSetTitleRequest.self', ops)
        protocol = read('Packages/ApelinKit/Sources/ApelinProtocol/Operations/Agent.swift')
        self.assertIn('func agentSetTitle(_ request: AgentSetTitleRequest)', protocol)
        self.assertIn('public var expectedRevision: UUID?', protocol)
        handler = read('Apelind/Dispatch/AgentHandler.swift')
        case = handler.split('case .agentSetTitle:', 1)[1].split('case .agentConfigure:', 1)[0]
        self.assertIn('guard request.caller == .app', case)
        self.assertIn('synchronizeTitle(update, state: host.stateDirectory)', case)
        self.assertNotIn('forward(', case)
        console = read('Packages/ApelinKit/Sources/ApelinConsole/ConsoleRunner.swift')
        self.assertIn('guard operation != .agentSetTitle', console)

    def test_rename_reconcile_and_open_synchronize_without_reopening(self):
        runtime = read('Apelin/Interface/Chats/ChatRuntime.swift')
        rename = runtime.split('func rename(_ id: UUID, to name: String)', 1)[1].split('private func noticeTitleTargets()', 1)[0]
        self.assertIn('synchronizeNoticeTitles()', rename)
        sync = runtime.split('private func synchronizeNoticeTitles()', 1)[1].split('func delete(_ id:', 1)[0]
        self.assertIn('noticeTitleUpdates[id] == nil', sync)
        self.assertIn('noticeTitlesConfirmed[id] = nil', sync)
        self.assertIn('ChatNoticeTitleSync.synchronize', sync)
        self.assertIn('agentSetTitle($0)', sync)
        self.assertNotIn('agentOpen(', sync)
        self.assertNotIn('agentPrompt(', sync)
        self.assertGreaterEqual(runtime.count('synchronizeNoticeTitles()'), 5)

    def test_user_title_beats_auto_title_and_is_durable(self):
        table = read('Apelind/Session/Agent/AgentApprovals.swift')
        automatic = table.split('func setTitle(_ title:', 1)[1].split('func restoreDisplayTitle(', 1)[0]
        self.assertIn('guard displayTitles[session]?.title == nil', automatic)
        sync = table.split('func synchronizeTitle(', 1)[1].split('func reserveChild(', 1)[0]
        self.assertIn('guard expected == current.revision', sync)
        self.assertLess(sync.index('try next.save('), sync.index('displayTitles[request.sessionID] = next'))
        self.assertIn('entries[request.sessionID]?.title = title', sync)
        self.assertIn('options: .atomic', table)
        self.assertIn('UnreadableFile.setAside(file)', table)
        self.assertIn('var revision = UUID()', table)

    def test_same_title_still_establishes_cas_barrier(self):
        sync = read('Apelin/Interface/Chats/ChatNoticeTitleSync.swift')
        self.assertIn('for _ in 0 ..< 8', sync)
        self.assertIn('expectedRevision: state.revision', sync)
        self.assertIn('state.applied, desired() == title, state.title == title', sync)
        self.assertNotIn('if state.title == title { return', sync)
        tests = read('Tests/NoticeTitleSync/NoticeTitleSyncCheck.swift')
        self.assertIn('beforeFence != server.revision', tests)
        self.assertIn('catch Disconnected.lostReply', tests)

    def test_tests_are_in_real_harness(self):
        make = read('Makefile')
        self.assertIn('bash "$(ROOT_DIR)/Scripts/test-notice-title-sync.sh" "$$modules"', make)
        self.assertIn('ChatNoticeTitleSync.swift', read('Scripts/test-notice-title-sync.sh'))
        host = read('Tests/SessionHost/AgentNoticeChecks.swift')
        self.assertIn('await agentDisplayTitleChecks(scratch: folder)', host)
        self.assertIn('output.all == before', host)
        self.assertIn('recovered?.title == "连续改名终值"', host)


if __name__ == '__main__':
    unittest.main()
