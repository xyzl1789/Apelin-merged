#!/usr/bin/env python3
"""持久化读取检查器的正反例：坏条目不能变成下次保存的空值。"""
import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("persisted_reads", ROOT / "Scripts/check-persisted-reads.py")
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)


class PersistedReadTests(unittest.TestCase):
    def findings(self, source):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "Store.swift"
            path.write_text(source, encoding="utf-8")
            return checker.check(path, "Store.swift")

    def test_multiline_guard_rejects_empty_returns(self):
        for empty in ("[]", "[:]", ".init()", "Stored()"):
            with self.subTest(empty=empty):
                source = """func load() -> Stored {
    guard let data = try? Data(contentsOf: file),
          let saved = try? JSONDecoder().decode(Stored.self, from: data)
    else { return EMPTY }
    return saved
}
""".replace("EMPTY", empty)
                self.assertEqual([line for _, line, _ in self.findings(source)], [2])

    def test_silent_decoder_is_rejected(self):
        for parameter in ("decoder: Decoder", "input: any Decoder"):
            with self.subTest(parameter=parameter):
                self.assertTrue(self.findings(
                    f"struct Saved: Decodable {{\n    init(from {parameter}) {{ entry = try? Entry(from: decoder) }}\n}}\n"
                ))

    def test_throwing_decoder_and_preservation_pass(self):
        self.assertEqual(self.findings("""func load() -> [Entry] {
    guard let data = try? Data(contentsOf: file) else { return [] }
    do { list = try JSONDecoder().decode(PreservedList<Entry>.self, from: data) }
    catch { UnreadableFile.setAside(file) }
    return list.items
}
init(from decoder: Decoder) throws { self = try .raw(decoder.singleValueContainer().decode(JSONValue.self)) }
"""), [])

    def test_read_only_explanation_passes(self):
        self.assertEqual(self.findings("""// persisted-read: 只读回复，不写回保存文件。
guard let answer = try? decoder.decode(Reply.self, from: data) else { return [] }
"""), [])

    def test_explanation_inside_multiline_guard_passes(self):
        self.assertEqual(self.findings("""guard let data = try? read(),
      // persisted-read: 缓存仅供展示，不写回。
      let saved = try? decoder.decode(Cache.self, from: data)
else { return [:] }
"""), [])

    def test_missing_file_guard_does_not_capture_later_decode(self):
        self.assertEqual(self.findings("""guard let data = try? Data(contentsOf: file) else { return [] }
let result = try decoder.decode(PreservedList<Entry>.self, from: data)
"""), [])

    def test_comments_and_string_literals_do_not_trigger_new_rules(self):
        text = '''/* guard let saved = try? decode(Stored.self) else { return [] } */
let hint = #"init(from decoder: Decoder) { }"#
let example = """
guard let saved = try? decode(Stored.self) else { return [] }
"""
'''
        self.assertEqual(self.findings(text), [])

    def test_old_walk_rule_still_rejects_bare_reads(self):
        self.assertTrue(self.findings("let entries = files.map { file in\n    try JSONFile.read(file)\n}\n"))
        self.assertEqual(self.findings("let entries = files.compactMap { file in\n    try? JSONFile.read(file)\n}\n"), [])

    def test_old_empty_fallback_rule_still_rejects_decode(self):
        self.assertTrue(self.findings("let saved = (try? decoder.decode([Entry].self, from: data)) ?? []\n"))


if __name__ == "__main__":
    unittest.main()
