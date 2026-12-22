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
        self.assertLess(source.index("for skill in skills"), source.index("for plugin in LurosPluginUISlotManager"))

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
        source = read("Apelin/Interface/Plugins/LurosPluginUISlotManager.swift")
        for marker in ("func performSlotAction(", "PluginHostClient.shared.invokeUISlot", "surface: surface",
                       "targetID: targetID", "payload: payload"):
            self.assertIn(marker, source)
        self.assertNotIn("PluginSupervisor", source)
        self.assertNotIn("APPlugin", source)

    def test_plugin_runtime_exposes_typed_tool_hook_and_pet_operations(self):
        engine = read("Apelin/Plugins/Runtime/PluginRuntimeEngine.swift")
        context = read("Apelin/Plugins/Runtime/PluginJSContext.swift")
        host = read("Apelin/Plugins/Runtime/PluginHostServer.swift")
        for marker in ("func callTool(name:", "func runHook(event:", "func invokePetAction(pluginID:",
                       'case "callTool":', 'case "runHook":', 'case "runPetAction":',
                       'case "invokeUISlot":'):
            self.assertIn(marker, engine + context + host)
        self.assertIn("PluginUIActionResponse", context)
        self.assertIn("PluginToolCallOutcome", context)
        self.assertIn("PluginHookOutcome", context)
        for forbidden in ("APPluginRuntime", "APPluginHostClient", "APPluginValidation"):
            self.assertNotIn(forbidden, engine + context + host)

    def test_plugin_native_regressions_exercise_production_commands(self):
        engine = read("Apelin/Plugins/Runtime/PluginRuntimeEngine.swift")
        context = read("Apelin/Plugins/Runtime/PluginJSContext.swift")
        for marker in ("func callTool(name:", "func runHook(event:", "func invokePetAction(actionID:",
                       "PluginToolCallOutcome", "PluginHookOutcome", "PluginUIActionResponse"):
            self.assertIn(marker, engine + context)
        for forbidden in ("APPluginRuntime", "APPluginInternal", "APPluginValidation"):
            self.assertNotIn(forbidden, engine + context)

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

    def test_plugin_command_dispatch_uses_isolated_slot_payload(self):
        source = read("Apelin/Interface/Chats/ChatController.swift")
        block = source.split("case .plugin:", 1)[1].split("case .skill:", 1)[0] if "case .skill:" in source.split("case .plugin:", 1)[1] else source.split("case .plugin:", 1)[1].split("            }", 1)[0]
        for marker in ('"command": .string(item.name)', '"args": .string(named.arguments)', 'surface: "command"',
                       "targetID: item.name", "LurosPluginUISlotManager.shared.performSlotAction"):
            self.assertIn(marker, source)
        for forbidden in ("PluginSupervisor", "APPluginRuntime", "APPluginHostClient"):
            self.assertNotIn(forbidden, block)

    def test_history_search_opens_cross_project_chat_through_root(self):
        history = read("Apelin/Interface/Root/ChatHistorySheetController.swift")
        sidebar = read("Apelin/Interface/Root/SidebarSessionsController.swift")
        title = read("Apelin/Interface/Chats/ChatTitleView.swift")
        controller = read("Apelin/Interface/Chats/ChatController.swift")
        root = read("Apelin/Interface/Root/RootInterfaceController.swift")
        for marker in ("runtime.summaries", "runtime.searchPreview(for: summary.id)", "currentProjectName", "allChats"):
            self.assertIn(marker, history)
        self.assertIn("SidebarTree(all, matching: matches)", sidebar)
        self.assertIn("var onTap: (() -> Void)?", title)
        self.assertIn("presentConversationHistory()", controller)
        self.assertIn("page.onSelectHistoryChat", root)
        self.assertIn("self?.open(summary, picked: true)", root)

    def test_failed_turn_retry_and_empty_composer_arrow_recall(self):
        controller = read("Apelin/Interface/Chats/ChatController.swift")
        row = read("Apelin/Interface/Chats/Messages/ChatMessageRow.swift")
        input_view = read("Apelin/Interface/Chats/Composer/Input/ComposerInputView+TextView.swift")
        self.assertIn("messages[failureIndex].failure != nil", controller)
        self.assertIn("messages[..<failureIndex].last(where:", controller)
        self.assertIn("row.onRetry =", controller)
        self.assertIn("retryButton.isHidden = message.failure == nil", row)
        self.assertIn("UIKeyCommand(input: UIKeyCommand.inputUpArrow", input_view)
        self.assertIn("if text.isEmpty", input_view)
        self.assertIn("guard text.isEmpty else { return }", input_view)
        self.assertIn("setNeedsUpdateOfKeyCommands()", input_view)

    def test_permissions_update_live_descendants_and_stop_boundary_survives_late_events(self):
        permissions = read("Apelin/Interface/Settings/AgentPermissions.swift")
        runtime = read("Apelin/Interface/Chats/ChatRuntime.swift")
        handler = read("Apelind/Dispatch/AgentHandler.swift")
        transcript = read("Apelin/Interface/Chats/ChatTranscript.swift")
        controller = read("Apelin/Interface/Settings/PermissionModeController.swift")
        self.assertGreaterEqual(permissions.count("NotificationCenter.default.post(name: .agentPermissionsChanged"), 3)
        self.assertIn("forName: .agentPermissionsChanged", runtime)
        self.assertIn("agentUpdatePolicy(", runtime)
        self.assertIn("descendantSessionIDs(of:", handler)
        self.assertGreaterEqual(handler.count('kind: "turnStopAccepted"'), 2)
        self.assertIn("if isStopped {", transcript)
        self.assertIn("Ask before opening apps or links, reading or interacting with the screen.", controller)
        catalog = json.loads(read("Apelin/Resources/Localizable.xcstrings"))["strings"]
        screen_footer = catalog["Ask before opening apps or links, reading or interacting with the screen. Screenshots always require separate consent. When off, screen control is always allowed. Changes sync to open chats immediately."]
        self.assertIn("关闭后会始终允许屏幕控制", screen_footer["localizations"]["zh-Hans"]["stringUnit"]["value"])
        self.assertIn("allowsUnlock", controller)

if __name__ == "__main__":
    unittest.main()
