"""手动压缩的界面与异步边界契约。真机另验动作和动画。"""
import unittest
from pathlib import Path

CHATS = Path(__file__).resolve().parents[2] / 'Apelin/Interface/Chats'


def read(name):
    return (CHATS / (name + '.swift')).read_text()


class ManualCompactionContract(unittest.TestCase):
    def test_confirmation_does_not_hold_the_page(self):
        actions = read('ChatActions').split('static func askToCompact', 1)[1]
        self.assertEqual(actions.count('presenter.presentConfirmation('), 2)
        self.assertEqual(actions.count('runtime?.startManualCompaction('), 2)
        self.assertNotIn('ProgressCard', actions)
        self.assertNotIn('ComposerCompactionBar', read('Composer/ComposerView'))

    def test_same_usage_can_change_indicator_and_open_details(self):
        bar = read('Composer/Sections/ComposerModelBar')
        button = read('Composer/Supplement/ContextUsageButton')
        self.assertIn('usageButton.compacting != compacting', bar)
        self.assertIn('ChatRowStatusView()', button)
        self.assertIn('ring.isHidden = usage == nil && !compacting', button)
        self.assertIn('working.center = CGPoint(x: bounds.midX, y: bounds.midY)', button)
        self.assertIn('usage == nil && !compacting && !failed', button)
        panel = read('Composer/Sections/ComposerContextPanel')
        self.assertIn('manual == .running ||', panel)
        self.assertIn('guard canPerformAction', panel)

    def test_usage_percent_updates_in_place(self):
        button = read('Composer/Supplement/ContextUsageButton')
        refresh = button.split('func set(_ usage:', 1)[1].split('\n    }', 1)[0]
        self.assertNotIn('CATransition', button)
        self.assertNotIn('label.layer.add(', button)
        self.assertIn('let next = usage?.percentText', refresh)
        self.assertRegex(refresh, r'UIView\.performWithoutAnimation\s*\{[^}]*label\.text = next')
        self.assertIn('label.baselineAdjustment = .alignCenters', button)

    def test_expansion_and_usage_updates_share_one_center(self):
        button = read('Composer/Supplement/ContextUsageButton')
        expand = button.split('func setExpanded(', 1)[1].split('private func', 1)[0]
        refresh = button.split('func set(_ usage:', 1)[1].split('\n    }', 1)[0]
        for change in (expand, refresh):
            self.assertIn('updateIndicator()', change)
        self.assertIn('UIImage(systemName: "chevron.down")', button)
        self.assertIn('addSubview(chevron)', button)
        self.assertIn('chevron.isHidden = !isExpanded', button)
        self.assertIn('let needsSpinner = compacting && usage == nil && canMove', button)
        self.assertIn('working.show(nil)', button)
        self.assertIn('UIApplication.willResignActiveNotification', button)
        self.assertIn('label.isHidden = isExpanded || needsSpinner', button)
        self.assertIn('working.show(needsSpinner && !isExpanded ? .working : nil)', button)
        self.assertIn('usage?.percentText', button)
        self.assertIn('ChatMotion.allows(.ring)', button)
        motion = read('ChatMotion')
        policy = motion.split('static func allows(', 1)[1].split('\n    }', 1)[0]
        self.assertIn('!UIAccessibility.isReduceMotionEnabled', policy)
        self.assertIn('ProcessInfo.processInfo.isLowPowerModeEnabled', policy)
        self.assertIn('UIAccessibility.reduceMotionStatusDidChangeNotification', button)
        self.assertIn('ring.show(', button)
        self.assertIn('modelBar.setContextExpanded(contextPanel.isExpanded)', read('Composer/ComposerView'))

    def test_actions_and_feedback_are_scoped(self):
        page = read('ChatController')
        for operation in ('cancelManualCompaction', 'retryManualCompaction'):
            self.assertIn(f'runtime.{operation}(chat.id)', page)
        self.assertIn('runtime.viewedChat == chat.id', page)
        job = read('ManualCompaction')
        self.assertIn('self.manualCompactions[id] === job', job)
        self.assertIn('job.accepted == opened', job)
        self.assertIn('self.records[id]?.task == opened.task', job)
        self.assertIn('self.records[id]?.sessionID == opened.sessionID', job)
        self.assertLess(job.index('await job.abort?.value'), job.index('job.task = nil'))

    def test_local_queue_orders_delivery_and_reads_final_model(self):
        submit = read('ChatRuntime').split('func submit(', 1)[1].split('private func recoverFromFailure', 1)[0]
        self.assertIn('delayedDeliveries[id]?.task ?? compaction', submit)
        self.assertIn('delayedDeliveries[id] = (draft.id, delivery)', submit)
        positions = [submit.index(token) for token in ('await predecessor?.value', 'guard !pending.isWithdrawn',
                     'let deliveryModel', 'try await send(draft')]
        self.assertEqual(positions, sorted(positions))

    def test_model_switch_requires_post_compaction_measurement(self):
        switch = read('ManualCompaction').split('private func applyAfterCompaction', 1)[1]
        positions = [switch.index(token) for token in ('dropFirst(job.eventStart)', '"compactionFinished"',
                     'suffix(from: end + 1)', '"contextUsage"', '== job.previous', 'used <= target.window',
                     'ComposerModelSelection.choose(', '== job.previousDefault', 'rememberSelection(')]
        self.assertEqual(positions, sorted(positions))
