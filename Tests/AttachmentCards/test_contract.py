"""附件卡片源码约束；不代替 UIKit 类型检查、布局或真机验收。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
CHAT = ROOT / "Apelin/Interface/Chats"


class AttachmentCardContract(unittest.TestCase):
    def setUp(self):
        self.cards = (CHAT / "Messages/MessageAttachmentsView.swift").read_text()
        self.rows = (CHAT / "Messages/ChatMessageRow.swift").read_text()
        self.draft = (CHAT / "Composer/Sections/ComposerAttachmentsBar.swift").read_text()
        self.previews = (CHAT / "Messages/MessageAttachmentPreviews.swift").read_text()

    def test_width_does_not_follow_short_body(self):
        self.assertEqual(self.rows.count("documentWidthLimit: attachmentCardWidth"), 2)
        self.assertEqual(self.rows.count("let attachmentCardWidth = min(350, attachmentWidth)"), 2)
        self.assertIn("if userAttachment { return max(1, min(350, maximum)) }", self.cards)

    def test_measurement_and_display_agree(self):
        self.assertIn("userAttachment: isUser", self.rows)
        self.assertIn("userAttachment: user,", self.rows)
        self.assertIn("width: width, userAttachment: trailing)", self.cards)
        self.assertIn("width: cardWidth, userAttachment: userAttachment)", self.cards)
        self.assertIn("Self.files(in: attachments, userAttachment: trailing)", self.cards)
        self.assertIn("files(in: attachments, userAttachment: userAttachment)", self.cards)

    def test_draft_reuse_and_accessibility(self):
        self.assertIn("self.currentID == item.id", self.draft)
        self.assertIn("currentID = nil", self.draft)
        self.assertIn("accessibilityValue = UserAttachmentCardStyle.metadata(for: item)", self.draft)
        self.assertIn("accessibilityCustomActions", self.draft)
        self.assertIn("isAccessibilityElement = true", self.draft)

    def test_duration_is_async_bounded_and_independent(self):
        self.assertIn("await AVURLAsset(url: url).load(.duration)", self.previews)
        self.assertIn("durations.countLimit = 128", self.previews)
        self.assertIn("seconds.isFinite && seconds >= 0", self.previews)
        self.assertIn("pendingDurations.removeValue(forKey: attachment.id)", self.previews)
        self.assertIn("durationText(for: item)", self.cards)

    def test_share_cleanup_and_user_only_menu(self):
        self.assertIn("if userAttachment { addInteraction(UIContextMenuInteraction(delegate: self)) }", self.cards)
        self.assertIn("guard userAttachment else { return nil }", self.cards)
        share = self.previews.split("enum UserAttachmentSharing", 1)[1].split("final class MessageAttachmentPreviews", 1)[0]
        self.assertIn('name == ".."', share)
        self.assertIn("activity.completionWithItemsHandler", share)
        self.assertIn("removeItem(at: directory)", share)
        self.assertIn("popover.sourceView = sourceView", share)

    def test_uses_shared_style_without_persisted_metadata(self):
        self.assertIn("@MainActor\nenum UserAttachmentCardStyle", self.cards)
        self.assertIn("UserAttachmentCardStyle.surfaceColor", self.draft)
        self.assertIn("UserAttachmentCardStyle.height", self.draft)
        self.assertIn("UIAction(title: \"分享\"", self.draft)
        self.assertIn("UIAction(title: \"分享\"", self.cards)


if __name__ == "__main__":
    unittest.main()
