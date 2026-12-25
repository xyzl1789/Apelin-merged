import unittest
from pathlib import Path

CHATS = Path(__file__).resolve().parents[2] / 'Apelin/Interface/Chats'


class RulerStars(unittest.TestCase):
    def test_only_structured_outcomes(self):
        source = (CHATS / 'ChatTranscriptCache.swift').read_text()
        classifier = source.split('func recordStar', 1)[1].split('mutating func extend', 1)[0]
        self.assertIn('AgentToolName.projectBuild.rawValue', classifier)
        self.assertIn('result["succeeded"] as? Bool', classifier)
        self.assertIn('"recoveryContinues"', classifier)
        self.assertIn('activePrompt >= position', source)
        self.assertNotIn('["text"]', classifier)

    def test_sampling_does_not_change_navigation(self):
        view = (CHATS / 'ChatMessageRuler.swift').read_text()
        self.assertIn('let intervals = min(last,', view)
        self.assertIn('add(currentIndex, selected: true)', view)
        self.assertIn('isScrubbing && ChatMotion.allows(.stars)', view)
        self.assertIn('onSelect?(currentIndex, true)', view)
        self.assertIn('ChatMotion.enabled(.stars)', view)
        self.assertNotIn('CADisplayLink', view)
        self.assertNotIn('Timer(', view)
        for count in (2, 3, 57, 999, 100000):
            last = count - 1
            for height in (0, 1, 160, 900):
                intervals = min(last, max(1, height // 8))
                indices = [i * last // intervals for i in range(intervals + 1)]
                self.assertEqual((indices[0], indices[-1]), (0, last))
                self.assertEqual(indices, sorted(set(indices)))
                self.assertLessEqual(len(indices), 2 + height // 8)


if __name__ == '__main__':
    unittest.main()
