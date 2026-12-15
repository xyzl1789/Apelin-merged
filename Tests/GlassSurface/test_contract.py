#!/usr/bin/env python3
"""玻璃缓存与辅助功能的源码约束；不替代 Swift 编译、帧模型执行或 Metal 真机验收。"""

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]


def source(path):
    return (ROOT / path).read_text(encoding="utf-8")


def block(text, marker):
    start = text.index("{", text.index(marker))
    depth = 0
    for token in re.finditer(r'//[^\n]*|"(?:\\.|[^"\\])*"|[{}]', text[start:]):
        value = token.group()
        if value == "{":
            depth += 1
        elif value == "}":
            depth -= 1
            if depth == 0:
                return text[start + 1:start + token.start()]
    raise AssertionError("代码块没有闭合：" + marker)


class GlassContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.renderer = source("Apelin/Interface/Root/GlassRenderer.swift")
        cls.surface = source("Apelin/Interface/Root/GlassSurfaceView.swift")
        cls.slots = source("Apelin/Interface/Root/GlassFrameSlots.swift")

    def test_surface_owns_cache(self):
        host = block(self.surface, "private final class GlassHost")
        self.assertIn("private let renderCache = GlassRenderer.SurfaceCache()", host)
        self.assertIn("cache: renderCache", host)
        self.assertNotIn("static let renderCache", self.renderer)

    def test_in_flight_slot_is_not_reused(self):
        acquire = block(self.slots, "mutating func acquire")
        self.assertIn("guard reservations[index] == nil", acquire)
        self.assertIn("return nil", acquire)
        release = block(self.slots, "mutating func release")
        self.assertIn("reservations[ticket.index] == ticket.id", release)
        reset = block(self.slots, "mutating func reset")
        self.assertNotIn("nextID =", reset)

    def test_completed_and_failed_frames_both_release(self):
        draw = block(self.renderer, "func draw(")
        failure = block(draw, "defer")
        self.assertIn("if !submitted { surfaceCache.complete(upload.ticket) }", failure)
        completion = block(draw, "command.addCompletedHandler")
        self.assertIn("surfaceCache.complete(upload.ticket)", completion)
        self.assertIn("withExtendedLifetime(upload.texture)", completion)
        self.assertLess(draw.index("command.addCompletedHandler"), draw.index("submitted = true"))
        self.assertLess(draw.index("submitted = true"), draw.index("command.commit()"))
        self.assertIn("encoder.setFragmentTexture(upload.texture", draw)

    def test_failed_capture_does_not_upload_stale_pixels(self):
        capture = block(self.renderer, "fileprivate func renderAndUpload")
        self.assertIn("context.clear", capture)
        failure = block(capture, "guard rendered else")
        self.assertIn("complete(ticket)", failure)
        self.assertIn("return nil", failure)
        self.assertLess(capture.index("guard rendered else"), capture.index("texture.replace("))

    def test_renderer_never_waits_for_gpu_on_main(self):
        self.assertNotIn("waitUntilCompleted", self.renderer)
        self.assertNotIn("DispatchSemaphore", self.renderer)
        complete = block(self.renderer, "fileprivate func complete")
        self.assertIn("lock.lock()", complete)
        self.assertIn("lock.unlock()", complete)

    def test_hidden_ancestors_and_background_skip_drawing(self):
        visibility = block(self.surface, "var effectivelyVisible")
        self.assertIn("view.isHidden || view.alpha <= 0.01", visibility)
        self.assertIn("current = view.superview", visibility)
        draw = block(self.surface, "func drawOnce")
        self.assertIn("guard effectivelyVisible", draw)
        self.assertIn("UIApplication.shared.applicationState != .background", draw)

    def test_motion_disables_polling_but_layout_can_draw_once(self):
        polling = block(self.surface, "func syncDisplayLink")
        self.assertIn("!UIAccessibility.isReduceMotionEnabled", polling)
        self.assertIn("!UIAccessibility.isReduceTransparencyEnabled", polling)
        self.assertIn("link.preferredFramesPerSecond = 30", polling)
        host = block(self.surface, "private final class GlassHost")
        self.assertIn("drawOnce()", block(host, "override func layoutSubviews"))

    def test_transparency_uses_opaque_fallback(self):
        appearance = block(self.surface, "func applyAccessibilityAppearance")
        self.assertIn("opaqueFallback.isHidden = !reduced", appearance)
        self.assertIn("effectView?.isHidden = reduced", appearance)
        self.assertIn("glassHost.isHidden = reduced || !GlassRenderer.shared.isReady", appearance)
        self.assertIn("glassHost.syncDisplayLink()", appearance)

    def test_sidebar_rows_share_upstream_selection_outline(self):
        sessions = source("Apelin/Interface/Root/SidebarSessionsController.swift")
        cell = source("Apelin/Interface/Root/SidebarTreeCell.swift")
        files = source("Apelin/Interface/Root/SidebarFilesController.swift")
        workspaces = source("Apelin/Interface/Root/SidebarWorkspacesController.swift")
        base = block(self.surface, "class SidebarGlassCell: UITableViewCell")
        glow = block(self.surface, "final class SidebarFocusGlow: UIView")
        self.assertIn("automaticallyUpdatesBackgroundConfiguration = false", base)
        self.assertIn("backgroundConfiguration = .clear()", base)
        self.assertIn("contentView.backgroundColor = .clear", base)
        self.assertIn("if isSelected || isHighlighted || isFocused", base)
        self.assertIn("addSubview(ring)", base)
        self.assertIn("bringSubviewToFront(ring)", base)
        self.assertIn("ring.frame = bounds", base)
        self.assertIn("glow?.removeFromSuperview()", base)
        self.assertIn("override func updateConfiguration", base)
        self.assertIn("ring.lineWidth = 2", glow)
        self.assertIn("bounds.insetBy(dx: 8, dy: 4)", glow)
        self.assertIn("Hairline.length(for: self)", glow)
        self.assertIn("ChatBackground.changed", glow)
        self.assertIn("ChatBackgroundView.pictureTint()", glow)
        self.assertIn("final class SidebarTreeCell: SidebarGlassCell", cell)
        self.assertIn("final class SidebarFileCell: SidebarGlassCell", files)
        self.assertIn("$0.register(SidebarGlassCell.self, forCellReuseIdentifier: \"workspace\")", workspaces)
        self.assertNotIn("useGlassSidebarRow()", files)
        self.assertNotIn("useGlassSidebarRow()", workspaces)
        self.assertNotIn("showsSelection", cell)
        self.assertNotIn("showsSelection", sessions)
        self.assertNotIn("syncSelectionOutline", sessions)
        self.assertNotIn("willDisplay cell: UITableViewCell", sessions)
        self.assertNotIn("selectedBackgroundView", self.surface)
        reuse = block(cell, "override func prepareForReuse")
        self.assertIn("accessibilityTraits.remove(.selected)", reuse)

    def test_working_indicator_moves_two_points_left(self):
        cell = source("Apelin/Interface/Root/SidebarTreeCell.swift")
        self.assertIn("statusView.frame = frame(width - 32", cell)

    def test_local_sidebar_and_first_frame_structure_remain(self):
        self.assertNotIn("useGlassSidebarRow", self.surface)
        blur = source("Apelin/Interface/Chats/ChatTopBlurView.swift")
        self.assertIn("private let backdrop = BackdropView()", blur)
        self.assertIn("layer.addSublayer(frost)", block(blur, "defer"))
        self.assertIn("installStandardBlur()", blur)
        self.assertIn("backdrop.layer.filters = reduced ? nil : variableBlurFilter", blur)


if __name__ == "__main__":
    unittest.main()
