#!/usr/bin/env python3
"""本轮融合的源码边界检查；不是 Swift 执行或真机交互验收。"""
from pathlib import Path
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

if __name__ == "__main__":
    unittest.main()
