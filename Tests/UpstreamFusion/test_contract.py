#!/usr/bin/env python3
"""融合源码与合成本地化检查；不是 Swift 执行或真机交互验收。"""
from pathlib import Path
import json
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]

def read(path):
    return (ROOT / path).read_text(encoding="utf-8")

class FusionContract(unittest.TestCase):
    def test_skill_pick_only_fills_draft(self):
        source = read("Apelin/Interface/Chats/Composer/ComposerView.swift")
        picked = source.split("case .skill, .plugin:", 1)[1].split("@objc(apelin_refreshComposerPluginCommands)", 1)[0]
        for forbidden in ("resetValues()", "sendPrompt", "onRunSkill", "substituteArguments"):
            self.assertNotIn(forbidden, picked)
        for marker in ("ComposerCommandParser.applying", "currentDraft.text = updated", "beginEditing()"):
            self.assertIn(marker, picked)

    def test_command_table_is_conversation_local(self):
        source = read("Apelin/Interface/Chats/Composer/Commands/ComposerCommand.swift")
        self.assertNotIn("static let shared", source)
        self.assertIn("ComposerCommandParser.leading", source)
        self.assertIn("ComposerCommandStyle", source)
        self.assertIn(".systemBlue", source)
        self.assertLess(source.index("for action in actions"), source.index("for skill in skills"))
        self.assertLess(source.index("for skill in skills"), source.index("for plugin in PluginUISlotManager"))

    def test_input_does_not_replace_composition_or_undo_text(self):
        source = read("Apelin/Interface/Chats/Composer/Input/ComposerInputView+TextView.swift").split("func refreshCommandStyle()", 1)[1]
        self.assertIn("textView.markedTextRange == nil", source)
        self.assertIn("storage.setAttributes", source)
        self.assertNotIn("textView.attributedText =", source)
        self.assertIn("textView.typingAttributes = base", source)

    def test_display_and_measure_use_same_command_attributes(self):
        row = read("Apelin/Interface/Chats/Messages/ChatMessageRow.swift")
        self.assertIn("shownCommandRange != commandNameRange", row)
        self.assertIn("attributedText(text, commandNameRange: commandNameRange)", row)
        self.assertIn("ComposerCommandStyle.attributes(font: font)", row)
        controller = read("Apelin/Interface/Chats/ChatController.swift")
        self.assertGreaterEqual(controller.count("self?.composer.commands.leading(in: message.text)?.nameRange"), 2)

    def test_plugin_command_binding_is_rechecked(self):
        source = read("Apelin/Interface/Plugins/PluginUISlotManager.swift")
        for marker in ("current(command.binding)", "current.revision == command.revision", "current.slots.contains(command.item)",
                       "latest.revision == result.instance.revision", "$0.count == 1", 'surface: "command"'):
            self.assertIn(marker, source)
        command = source.split("func performCommand(", 1)[1].split("func perform(_ instance", 1)[0]
        self.assertIn('["args": arguments]', command)
        for forbidden in ('"chatID"', '"sessionID"', '"project"', '"ownerVerified"', '"root"'):
            self.assertNotIn(forbidden, command)

    def test_native_command_uses_closed_inputs_and_outputs(self):
        runtime = read("Apelin/Plugins/Runtime/APPluginRuntime.m")
        client = read("Apelin/Plugins/Host/APPluginHostClient.m")
        self.assertIn("APPluginUIInput(input, surface)", runtime)
        self.assertIn("APPluginUIInput(input, surface)", client)
        validation = read("Apelin/Plugins/Runtime/APPluginValidation.m")
        self.assertIn('APPluginOnlyKeys(v, @[@"args"]) && v.count == 1', validation)
        self.assertIn('APPluginText(v[@"args"], 4096, YES)', validation)
        self.assertIn('APPluginOnlyKeys(v, @[@"title", @"message", @"openPanel"])', validation)

    def test_plugin_native_regressions_exercise_production_commands(self):
        probe = read("Tests/PluginRuntime/ui_core.m")
        for marker in ("ctx.ui.commands.register", "旧命令修订不能重放", "命令返回不能执行提示或审批指令", "命令参数最多4096字节"):
            self.assertIn(marker, probe)

    def test_grill_me_is_registered_with_read_and_collision_regressions(self):
        root = "Packages/ApelinAgent/"
        self.assertEqual(read(root + "Sources/ApelinAgent/Skills/BuiltInSkills.swift").count("        grillMe,"), 1)
        skill = read(root + "Sources/ApelinAgent/Skills/BuiltIn/GrillMe.swift")
        for marker in ("一次只问一个问题", "推荐不是决定", "$ARGUMENTS", "独立授权"):
            self.assertIn(marker, skill)
        for path in ("SkillAndPromptTests.swift", "SkillListingTests.swift"):
            self.assertIn("grill-me", read(root + "Tests/ApelinAgentTests/" + path))

    def test_streaming_reuses_sections_and_defers_panel_replacement(self):
        row = read("Apelin/Interface/Chats/Messages/ChatToolCallRow.swift")
        self.assertNotIn("rebuildBody", row)
        self.assertIn("nextOrder.difference(from: sectionOrder).inferringMoves()", row)
        self.assertIn("BlockID(call: step.id, section: id)", row)
        self.assertIn("if !measuring", row)
        self.assertIn("entry.detail == step.detail", row)
        self.assertIn("entry.tool == step.tool", row)
        section = read("Apelin/Interface/Chats/Messages/TraceBody.swift")
        self.assertIn("if !measuring, panelScroll.isDragging || panelScroll.isDecelerating", section)
        self.assertIn("pendingSection = section", section)
        self.assertIn("panelScroll.onInteractionEnded", section)
        self.assertIn("let section = pendingSection ?? shownSection", section)
        self.assertIn("ToolCallDetail.sizingText(text, lines: lines)", section)
        self.assertIn("accessibilityValue = section.value", section)
        self.assertIn("copyText = copies ? section.value : nil", section)

    def test_streaming_measurements_keep_snapshot_and_font_identity(self):
        row = read("Apelin/Interface/Chats/Messages/ChatMessageRow.swift")
        self.assertNotIn(".setMarkdown(", row)
        for marker in ("markdownView.content === requestedMarkdown", "measurement.size.width == width",
                       "measurement.textSize == UIApplication.shared.preferredContentSizeCategory",
                       "estimatedDocumentHeight = nil", "discardEstimatedHeight()",
                       "sizingMarkdown.document(id: message.id, text: message.text)",
                       "markdownView.document(id: message.id, text: message.text)",
                       "sizingMarkdown.usesFileLinkColors = message.isGeneratedFiles"):
            self.assertIn(marker, row)
        cache = read("Apelin/Interface/Chats/Messages/ChatMarkdownView.swift")
        self.assertIn("cached.text == text, cached.theme == theme", cache)
        self.assertIn("documentOrder.count == 12", cache)
        heights = read("Apelin/Interface/Chats/Messages/ChatRowHeights.swift")
        self.assertIn("entry.textSize == textSize", heights)
        self.assertIn("entry.text == text", heights)
        self.assertIn("height >= 0, width.isFinite, width > 0", heights)

    def test_streaming_batch_and_reading_guards(self):
        source = read("Apelin/Interface/Chats/ChatController.swift")
        for marker in ("private final class ChatMessageList", "guard !defersLayout else { return }",
                       "super.layoutContent()", "messageList.updateRows(visible, at: changed)",
                       "limit: visible.count", "messageList === list", "!isReadingPanel",
                       "panel.isDescendant(of: messageList)"):
            self.assertIn(marker, source)
        self.assertNotIn("updatedRowsLimit", source)
        trace = read("Apelin/Interface/Chats/Messages/ChatTraceSteps.swift")
        self.assertNotIn("private func rebuild", trace)
        self.assertIn("nextOrder.difference(from: order).inferringMoves()", trace)
        self.assertIn("ChatToolCallRow(step: step, measuring: true)", trace)
        self.assertIn("(view is ChatThoughtRow) != isThought", trace)

    def test_approval_replay_is_deduplicated_before_building_a_card(self):
        source = read("Apelin/Interface/Chats/ChatTranscript.swift")
        request = source.split('case "approvalRequested":', 1)[1].split('case "approvalResolved":', 1)[0]
        self.assertEqual(request.count("guard firstRows[rowID] == nil else { break }"), 1)
        self.assertLess(request.index("guard firstRows[rowID] == nil"), request.index("ApprovalCardText.title"))
        self.assertLess(request.index("guard firstRows[rowID] == nil"), request.index("add(request)"))
        regression = read("Tests/ChatTranscript/DuplicateApprovalCheck.swift")
        for marker in ("for end in 0 ... log.count", "for split in 0 ... prefix.count",
                       "folded.append(prefix.dropFirst(split))", "重放不能把拒绝恢复成等待",
                       "重放不能把同意恢复成等待", "expectedPending", "approvals.count == expectedCount"):
            self.assertIn(marker, regression)
        self.assertIn('"$root/Tests/ChatTranscript/DuplicateApprovalCheck.swift"', read("Scripts/test-chat-transcript.sh"))
        self.assertEqual(read("Tests/ChatTranscript/main.swift").count("checkDuplicateApprovals()"), 1)

    def plugin_command_notice_keys(self):
        source = read("Apelin/Interface/Chats/ChatController.swift")
        refusal = source.split("if !accepted {", 1)[1].split("completion()", 1)[0]
        notice = re.search(r'presentNotice\(title:\s*"([^"]+)",\s*message:\s*"([^"]+)"\)', refusal)
        self.assertIsNotNone(notice, "拒绝提示必须继续使用可提取的本地化字面量")
        return notice.groups()

    def test_plugin_command_notice_translations_cover_every_language(self):
        strings = json.loads(read("Apelin/Resources/Localizable.xcstrings"))["strings"]
        languages = {"en", "ar", "de", "es", "fr", "it", "ja", "ko", "pt-BR", "ru", "vi", "zh-Hans", "zh-Hant"}
        for key in self.plugin_command_notice_keys():
            with self.subTest(key=key):
                self.assertTrue(key in strings, f"目录缺少提示键：{key}")
                entry = strings[key]
                self.assertIsNot(entry.get("shouldTranslate"), False)
                self.assertNotEqual(entry.get("extractionState"), "stale")
                for language in languages:
                    unit = entry.get("localizations", {}).get(language, {}).get("stringUnit", {})
                    self.assertEqual(unit.get("state"), "translated", language)
                    self.assertTrue(unit.get("value"), language)
                self.assertEqual(entry["localizations"]["zh-Hans"]["stringUnit"]["value"], key)

    def run_plugin_notice_catalog_gate(self, catalog, fixture):
        return subprocess.run(
            [sys.executable, "-I", "-B", str(ROOT / "Scripts/check-catalog-keys.py"), str(catalog), str(fixture)],
            cwd=ROOT, text=True, capture_output=True, timeout=15,
        )

    def write_plugin_notice_fixture(self, directory):
        fixture = directory / "extracted"
        fixture.mkdir()
        # 合成编译器输出，但由生产检查器读取，来源必须是仍存在的真实源码。
        payload = {"source": str(ROOT / "Apelin/Interface/Chats/ChatController.swift"),
                   "tables": {"Localizable": [{"key": key, "location": {"startingLine": 1}}
                                              for key in self.plugin_command_notice_keys()]}}
        (fixture / "ChatController.stringsdata").write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        return fixture

    def test_plugin_command_notice_passes_production_catalog_gate(self):
        scratch = ROOT / ".build"
        scratch.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="plugin-notice-catalog-", dir=scratch) as directory:
            fixture = self.write_plugin_notice_fixture(Path(directory))
            result = self.run_plugin_notice_catalog_gate(ROOT / "Apelin/Resources/Localizable.xcstrings", fixture)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_production_catalog_gate_rejects_each_missing_plugin_notice(self):
        scratch = ROOT / ".build"
        scratch.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="plugin-notice-missing-", dir=scratch) as directory:
            directory = Path(directory)
            fixture = self.write_plugin_notice_fixture(directory)
            strings = json.loads(read("Apelin/Resources/Localizable.xcstrings"))["strings"]
            keys = self.plugin_command_notice_keys()
            for missing in keys:
                with self.subTest(missing=missing):
                    reduced = {"sourceLanguage": "en", "version": "1.0",
                               "strings": {key: strings.get(key, {}) for key in keys if key != missing}}
                    catalog = directory / "Localizable.xcstrings"
                    catalog.write_text(json.dumps(reduced, ensure_ascii=False), encoding="utf-8")
                    result = self.run_plugin_notice_catalog_gate(catalog, fixture)
                    self.assertEqual(result.returncode, 65, result.stderr)
                    self.assertIn(missing, result.stderr)

if __name__ == "__main__":
    unittest.main()
