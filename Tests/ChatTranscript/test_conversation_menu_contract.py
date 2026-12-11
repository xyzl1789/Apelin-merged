#!/usr/bin/env python3
"""会话删除和更多菜单的源码接线检查，不代替 UIKit 真机验收。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text()


class ConversationMenuContract(unittest.TestCase):
    def test_every_origin_requires_confirmation(self):
        policy = read("Apelin/Interface/Chats/ChatDeletion.swift")
        body = policy.split("static func confirmation(", 1)[1]
        self.assertIn("-> Confirmation {", body)
        self.assertNotIn("-> Confirmation?", body)
        self.assertNotIn("return nil", body)
        self.assertIn("chat.isWorking ? .stopAndDelete : .delete", body)

    def test_sidebar_swipe_and_long_press_share_the_confirmation(self):
        sidebar = read("Apelin/Interface/Root/SidebarSessionsController.swift")
        self.assertEqual(sidebar.count("delete(id, from: .sidebarRow, presenter: self)"), 2)
        deletion = sidebar.split("from origin: ChatDeletion.Origin,", 1)[1].split("private func delete(", 1)[0]
        self.assertIn("let confirmation = ChatDeletion.confirmation(for: chat, from: origin)", deletion)
        self.assertNotIn("guard let confirmation", deletion)
        self.assertIn('title: "Delete Conversation?"', deletion)
        self.assertIn('confirmTitle: "Stop and Delete"', deletion)
        self.assertEqual(deletion.count("self?.delete(id, onDeleted: onDeleted)"), 2)
        # 滑动动作不预先让 UIKit 删除行，取消后仍保留原会话。
        swipe = sidebar.split("private func swipeAction(", 1)[1].split("/// A swipe", 1)[0]
        self.assertIn("completion(false)", swipe)

    def test_cancel_does_not_run_the_delete_callback(self):
        alert = read("Apelin/Interface/Components/Presentation/UIViewController+Alert.swift")
        cancel = alert.split("context.addAction(title: cancelTitle)", 1)[1].split("context.addAction(title: confirmTitle", 1)[0]
        self.assertNotIn("onConfirm", cancel)
        self.assertIn("context.dispose { onConfirm() }", alert)

    def test_both_chat_types_end_with_team_then_delete(self):
        actions = read("Apelin/Interface/Chats/ChatActions.swift")
        self.assertIn("let ending: [UIMenuElement] = [team, deleteAction(", actions)
        self.assertIn("assistant + chatActions + [git] + folders + ending", actions)
        self.assertIn("assistant + ungrouped(projectActions.children) + ending", actions)
        self.assertIn(") { _ in onShowTeam() }", actions)
        controller = read("Apelin/Interface/Chats/ChatController.swift")
        menu = controller.split("ChatActions.menu(", 1)[1].split("more.accessibilityLabel", 1)[0]
        self.assertIn("onShowTeam: { [weak self] in self?.showTeam() }", menu)
        self.assertNotIn("items.append(UIAction(", menu)
        self.assertIn('slot: "chat.more", to: items', menu)

    def test_inline_groups_are_flattened_but_submenus_are_preserved(self):
        actions = read("Apelin/Interface/Chats/ChatActions.swift")
        flatten = actions.split("private static func ungrouped(", 1)[1].split("private static func assistantActions(", 1)[0]
        self.assertIn("menu.options.contains(.displayInline)", flatten)
        self.assertIn("return [element]", flatten)
        self.assertIn("return ungrouped(menu.children)", flatten)
        self.assertNotIn("UIMenu(options: .displayInline", actions)
        assistant = read("Apelin/Interface/Chats/AutoAssistantMenu.swift").split("final class AutoAssistantSheet", 1)[0]
        self.assertIn("return [entry]", assistant)
        self.assertNotIn("options: .displayInline", assistant)

    def test_swift_behavior_regression_is_still_wired(self):
        regression = read("Tests/ChatTranscript/ChatDeletionCheck.swift")
        self.assertIn("for origin in [ChatDeletion.Origin.sidebarRow, .moreMenu]", regression)
        self.assertIn("for chat in [untitled, pinnedUntitled, named.summary, adopted]", regression)
        self.assertIn("checkChatDeletion()", read("Tests/ChatTranscript/main.swift"))
        self.assertIn("ChatDeletionCheck.swift", read("Scripts/test-chat-transcript.sh"))


if __name__ == "__main__":
    unittest.main()
