#!/usr/bin/env python3
"""实时活动与保活桥接的源码约束检查；不替代 Swift 类型检查或真机验收。"""

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]


def source(path):
    return (ROOT / path).read_text(encoding="utf-8")


def block(text, marker):
    """提取标记后的 Swift 代码块；忽略字符串和行注释内的花括号。"""
    start = text.index("{", text.index(marker))
    tokens = re.compile(r'//[^\n]*|"(?:\\.|[^"\\])*"|[{}]', re.MULTILINE)
    depth = 0
    for match in tokens.finditer(text, start):
        token = match.group()
        if token == "{":
            depth += 1
        elif token == "}":
            depth -= 1
            if depth == 0:
                return text[start + 1:match.start()]
    raise AssertionError("代码块没有闭合：" + marker)


class ActivityContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.widget = source("Widgets/Extension/ChatsActivityWidget.swift")
        cls.row = block(cls.widget, "private struct ChatActivitySessionRow")

    def test_finished_identity_is_not_gated_at_entry(self):
        self.assertNotIn("if let chat = state.mostUrgent, state.finishedBadge == nil", self.widget)
        self.assertEqual(self.widget.count("ChatActivitySessionRow(chat: chat, state: state)"), 2)

    def test_identity_and_status_remain_outside_flow(self):
        flow = self.row.index("if state.detailsEnabled && !details.isEmpty")
        self.assertLess(self.row.index("Text(verbatim: chat.title)"), flow)
        self.assertLess(self.row.index('Text(verbatim: "📌")'), flow)

    def test_pinned_activity_marker_is_smaller_than_title_and_completion_clear(self):
        activity = source("Widgets/Extension/ChatsActivityWidget.swift")
        publisher = source("Apelin/Widgets/ChatWidgetPublisher.swift")
        pinned = block(block(activity, "private struct ChatActivitySessionRow"), "if chat.isPinned")
        self.assertIn('Text(verbatim: "📌")', pinned)
        self.assertIn(".font(.caption)", pinned)
        self.assertIn('String(localized: "Pinned", table: "LiveActivityPin")', pinned)
        clear = block(source("Widgets/Shared/ChatWidgetSnapshot.swift"), "static func clearPinIfNotRunning")
        self.assertIn("!runningIDs.contains(id.uuidString)", clear)
        self.assertIn("ChatActivityPinStore.clearPinIfNotRunning(runningIDs: runningIDs)", publisher)
        self.assertIn("hiddenPinnedCompletions.insert(completedPin.uuidString)", publisher)
        self.assertIn("!hiddenPinnedCompletions.contains($0.chat.id)", publisher)

    def test_pin_button_is_vertical_running_only_and_swapped_with_search(self):
        controller = source("Apelin/Interface/Chats/ChatController.swift")
        root = source("Apelin/Interface/Root/RootInterfaceController.swift")
        pin_image = block(controller, "private static func liveActivityPinImage")
        self.assertIn('systemName: isPinned ? "pin.fill" : "pin"', pin_image)
        self.assertNotIn("rotate", pin_image)
        pin_update = block(controller, "private func updateLiveActivityPinButton")
        self.assertIn("let isRunning = chat?.isWorking == true", pin_update)
        self.assertIn("liveActivityPinButton.isHidden = !isRunning", pin_update)
        self.assertIn("guard let chat, chat.isWorking else { return }", block(controller, "@objc private func toggleLiveActivityPin"))
        self.assertIn("trailing.insert(searchItem, at: pinIndex)", block(root, "@objc private dynamic func syncBarItems(on controller"))

    def test_drawer_keeps_toolbar_items_during_pan_and_settle(self):
        root = source("Apelin/Interface/Root/RootInterfaceController.swift")
        pan = block(root, "func panDrawer(")
        settle = block(root, "func setDrawerOpen(")
        self.assertIn("setDrawerOpen(", pan)
        for phase in (pan, settle):
            self.assertNotIn("syncBarItems(", phase)
            self.assertNotRegex(phase, r"(?:left|right)BarButtonItems?\s*=")
        self.assertIn("menu.accessibilityLabel = sidebarButtonLabel", settle)
        self.assertIn("animateLayout(velocity: velocity)", settle)
        # 切换会话时抽屉可能已经打开，不能等收起时再补装搜索按钮。
        sync = block(root, "func syncBarItems(on controller")
        search = block(sync, "if isRoot, isDrawer || isSidebarHidden")
        self.assertIn("presentMessageSearch()", search)
        self.assertIn("trailing.insert(searchItem, at: pinIndex)", search)

    def test_details_and_tools_are_gated_together(self):
        flow = block(self.row, "if state.detailsEnabled && !details.isEmpty")
        self.assertIn("ChatActivityDetailLayout", flow)
        self.assertIn("flowRows(limit: 3, lines: 1)", flow)
        self.assertIn(".truncationMode(.tail)", block(self.row, "private func flowRows"))
        self.assertIn("height: 16", block(self.row, "private func flowRows"))
        self.assertIn("transaction.animation = nil", block(self.row, "private func flowRows"))
        self.assertNotIn(".id(", flow)
        self.assertNotIn("ViewThatFits", self.row)
        self.assertIn(".clipped()", flow)
        self.assertIn(".layoutPriority(-1)", flow)
        details = block(self.row, "private var details:")
        self.assertIn("if let detail = phase.detail", details)
        self.assertIn("for tool in state.recentTools", block(details, "if state.finishedBadge == nil"))
        self.assertIn(".privacySensitive()", block(self.row, "private func flowRows"))

    def test_empty_details_leave_no_flexible_frame(self):
        self.assertIn("if state.detailsEnabled && !details.isEmpty", self.row)
        self.assertNotIn(".frame(maxHeight:", self.row)
        layout = block(self.widget, "private struct ChatActivityDetailLayout")
        measure = block(layout, "func sizeThatFits")
        self.assertIn("guard let content = subviews.first else { return .zero }", measure)
        self.assertIn("content.sizeThatFits", measure)
        self.assertIn("height: min(size.height, height)", measure)
        self.assertIn("proposal.height ?? maximumHeight", measure)
        self.assertIn("maximumHeight: CGFloat = 76", layout)
        self.assertNotIn("cache =", layout)
        self.assertIn("ProposedViewSize(width: proposal.width, height: nil)", measure)
        self.assertIn("height: nil", block(layout, "func placeSubviews"))
        self.assertNotIn("height: bounds.height", block(layout, "func placeSubviews"))

    def test_card_and_header_refit_together(self):
        card = block(self.widget, "private struct ChatLockScreenView")
        self.assertNotIn(".id(state)", card)
        self.assertIn(
            ".fixedSize(horizontal: false, vertical: true)",
            card,
        )
        self.assertIn(".activityBackgroundTint(ChatWidgetAppearance.backgroundTint(for: colorScheme))", card)
        self.assertIn(".layoutPriority(2)", card)
        self.assertIn(".layoutPriority(10)", card)
        island = block(self.widget, "DynamicIslandExpandedRegion(.bottom)")
        self.assertNotIn(".id(state)", island)
        fixture = source("Tests/BackgroundKeepAlive/ActivityLayoutCheck.swift")
        self.assertIn("NSHostingView", fixture)
        self.assertIn("host.fittingSize", fixture)
        self.assertIn("model.titleTop.map", fixture)
        self.assertIn("host.frame.height - 140", fixture)
        self.assertNotIn("host.setFrameSize(NSSize(width: 240, height: size.height))", fixture)
        self.assertIn("(3, 18), (2, 18), (1, 18), (0, 18)", fixture)

    def test_finished_preview_remains_available(self):
        phase = block(self.widget, "if let badge = finishedBadge")
        self.assertIn("detailsEnabled && batchOutcome == .succeeded ? answerPreview : nil", phase)
        self.assertIn("if let detail = phase.detail", block(self.row, "private var details:"))

    def test_swift_measurement_rule_on_xcode_host(self):
        # 执行生产测量函数体；模拟子视图返回的尺寸，不冒充 SwiftUI 真机布局测试。
        import shutil
        import subprocess
        import tempfile
        if not shutil.which("xcrun"):
            self.skipTest("本机缺少 Xcode；详情高度计算执行需在 macOS harness 补验")
        layout = block(self.widget, "private struct ChatActivityDetailLayout")
        measure = block(layout, "func sizeThatFits")
        program = '''
import Foundation
struct ProposedViewSize { let width: CGFloat?; let height: CGFloat? }
struct Content {
    let naturalHeight: CGFloat
    func sizeThatFits(_ proposal: ProposedViewSize) -> CGSize {
        // 旧实现向子树传有界高度时返回预算：让回归确实能发现旧缺口。
        precondition(proposal.height == nil)
        return CGSize(width: proposal.width ?? 120, height: naturalHeight)
    }
}
typealias Subviews = [Content]
func measure(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let maximumHeight: CGFloat = 76
''' + measure + '''
}
var cache: () = ()
for proposed: CGFloat? in [nil, 0, 12, 76, 400, .infinity] {
    let proposal = ProposedViewSize(width: 180, height: proposed)
    precondition(measure(proposal: proposal, subviews: [], cache: &cache) == .zero)
    // 同一布局从多行缩到零、一行、再展开；不能沿用上次的高度。
    for natural: CGFloat in [64, 0, 18, 0, 100] {
        let measured = measure(proposal: proposal, subviews: [Content(naturalHeight: natural)], cache: &cache)
        let expected = min(natural, max(0, min(proposed ?? 76, 76)))
        precondition(measured == CGSize(width: 180, height: expected))
    }
}
print("通过：空内容、内容缩短、剩余高度及上限的生产高度计算")
'''
        scratch = ROOT / ".build"
        scratch.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="activity-height-", dir=scratch) as temp:
            path = Path(temp)
            (path / "main.swift").write_text(program, encoding="utf-8")
            subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5", str(path / "main.swift"), "-o", str(path / "check")], check=True)
            subprocess.run([str(path / "check")], check=True)

    def test_swiftui_host_shrinks_across_updates(self):
        import shutil
        import subprocess
        import tempfile
        if not shutil.which("xcrun"):
            self.skipTest("本机缺少 Xcode；真实 SwiftUI 连续布局需在 macOS harness 补验")
        layout = block(self.widget, "private struct ChatActivityDetailLayout")
        fixture = source("Tests/BackgroundKeepAlive/ActivityLayoutCheck.swift")
        program = ("import SwiftUI\n@available(macOS 13.0, *)\n"
                   "private struct ChatActivityDetailLayout: Layout {\n" + layout + "\n}\n" + fixture)
        scratch = ROOT / ".build"
        scratch.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="activity-layout-", dir=scratch) as temp:
            path = Path(temp)
            (path / "main.swift").write_text(program, encoding="utf-8")
            subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5", str(path / "main.swift"), "-o", str(path / "check")], check=True)
            subprocess.run([str(path / "check")], check=True)

    def test_finished_phase_uses_result_not_last_tool(self):
        phase = block(self.widget, "if let badge = finishedBadge")
        self.assertIn("batchOutcome == .stopped ? badge.label : chat.statusLine", phase)
        self.assertIn("return (badge.symbol, badge.color", phase)
        self.assertNotIn("currentTool", phase)
        self.assertNotIn("recentTools", phase)


class KeepAliveContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = source("Background/ApelinForeground.m")
        cls.app = source("Apelin/Application/ForegroundBackground.swift")

    def test_old_assertion_is_removed(self):
        self.assertFalse((ROOT / "Apelin/Widgets/BackgroundKeepAlive.swift").exists())
        self.assertNotIn("BackgroundKeepAlive", source("Apelin/Widgets/ChatWidgetPublisher.swift"))
        self.assertNotIn("BKSProcessAssertion", self.module + self.app)

    def test_only_springboard_is_injected(self):
        import plistlib
        plist = plistlib.loads((ROOT / "Background/ApelinForeground.plist").read_bytes())
        self.assertEqual(plist, {"Filter": {"Bundles": ["com.apple.springboard"]}})
        self.assertIn('APFBundle = @"wiki.qaq.apelin"', self.module)
        self.assertNotIn('hook(objc_getClass("UIMutableApplicationSceneSettings")', self.module)

    def test_scene_calls_original_without_losing_callbacks(self):
        self.assertIn("APFOriginalScene(self, cmd, replacement ?: settings, transition, completion)", self.module)
        self.assertIn("if (!APFTarget(self))", self.module)
        self.assertIn("configured && APFHolding()", self.module)
        self.assertIn("[settings mutableCopy]", self.module)

    def test_disabled_restores_last_system_settings(self):
        self.assertIn("APFRestoreScenes();", self.module)
        self.assertIn("setObject:[settings copy] forKey:self", self.module)
        self.assertIn("replacement ?: settings, nil, nil", self.module)
        self.assertIn("APFLiveRequest()", self.module)

    def test_foreground_notification_uses_both_halves(self):
        self.assertIn("_didChangeApplicationState:forBundleIdentifier:", self.module)
        self.assertIn("APFNotificationState(self, !visible)", self.module)
        self.assertIn("BOOL visible = APFVisible()", self.module)
        self.assertIn("APFOriginalNotice(self, cmd, notification, bundle, completion)", self.module)
        delegate = source("Apelin/Application/ConversationNotices.swift")
        self.assertIn("ForegroundBackground.foregroundNotifications ||", delegate)
        self.assertIn("[.banner, .list, .sound]", delegate)

    def test_independent_switches_and_conservative_status(self):
        self.assertIn('bool(forKey: "foregroundBackground.enabled")', self.app)
        self.assertIn('as? Bool ?? true', self.app)
        self.assertIn("hasFreshStatus", self.app)
        self.assertIn("持续运行仍需实测", self.app)
        self.assertIn("ForegroundBackground.isActuallyVisible", source("Apelin/Interface/Chats/ChatController.swift"))

    def test_only_actually_visible_current_conversation_is_suppressed(self):
        delegate = source("Apelin/Application/ConversationNotices.swift")
        rule = block(delegate, "nonisolated static func suppressesViewedConversation")
        self.assertIn("guard actuallyVisible, let visibleSession, !visibleSession.isEmpty", rule)
        self.assertIn("notificationSession == visibleSession", rule)
        callback = block(delegate, "willPresent notification:")
        self.assertIn("notification.request.content.threadIdentifier", delegate)
        for value in ("self.visibleChat?.notificationSessionID", "ForegroundBackground.isActuallyVisible", "completionHandler([])"):
            self.assertIn(value, callback)
        self.assertLess(callback.index("suppressesViewedConversation"), callback.index("let show ="))
        chat = source("Apelin/Interface/Chats/ChatController.swift")
        self.assertIn("ConversationNotices.shared.visibleChat = self", block(chat, "override func viewDidAppear"))
        self.assertIn("ConversationNotices.shared.visibleChat = nil", block(chat, "override func viewWillDisappear"))
        session = block(chat, "var notificationSessionID:")
        self.assertIn("presentedViewController == nil", session)
        self.assertIn("runtime.records[chat.id]?.sessionID", session)

    def test_sender_filters_before_system_delivery(self):
        poster = source("Apelind/Session/Notice/NoticePoster.swift")
        post = block(poster, "func post(_ notice:")
        self.assertLess(post.index("ViewedConversation.shouldSuppress"), post.index("UNMutableNotificationContent()"))
        self.assertIn("content.threadIdentifier = notice.sessionID", post)
        notices = source("Apelind/Session/Notice/AgentNotices.swift")
        relayed = block(notices, "func relayed(")
        self.assertLess(relayed.index("marks[session] = advanced"), relayed.index("post(notice)"))

    def test_viewed_session_lease_is_ephemeral_and_fails_open(self):
        viewed = source("Packages/ApelinKit/Sources/ApelinCore/ViewedConversation.swift")
        self.assertIn("foreground & 5 == 5", viewed)
        self.assertIn("foreground >> 32 == processID", viewed)
        self.assertIn("age >= 0 && age < Double(leaseSeconds)", viewed)
        self.assertIn("readState(name) == first", viewed)
        self.assertIn("kill(pid, 0) == 0", viewed)
        self.assertNotIn("UserDefaults", viewed)
        self.assertNotIn("write(to:", viewed)
        delegate = source("Apelin/Application/ConversationNotices.swift")
        self.assertIn("didSet { refreshViewedConversation() }", delegate)
        self.assertIn("notify_set_state(viewedToken, 0)", delegate)
        self.assertIn("Timer(timeInterval: 1, repeats: true)", delegate)
        chat = source("Apelin/Interface/Chats/ChatController.swift")
        self.assertIn("refreshViewedConversation()", block(chat, "func use(_ chat:"))
        self.assertIn("refreshViewedConversation()", block(chat, "func refreshRuntime()"))

    def test_app_fallback_reads_current_bridge_state(self):
        visible = block(self.app, "static var currentBridgeVisibility:")
        self.assertIn("guard isBridgeConnected, statusToken >= 0 else { return nil }", visible)
        self.assertIn("notify_get_state(statusToken, &current)", visible)
        self.assertIn("current >> 32 == UInt64(UInt32(ProcessInfo.processInfo.processIdentifier))", visible)
        self.assertIn("current & 1 != 0", visible)
        self.assertIn("return current & 4 != 0", visible)
        connected = block(self.app, "private static var isBridgeConnected:")
        self.assertIn("hasFreshStatus && status & 1 != 0", connected)
        self.assertIn("systemUptime - receivedAt < 12", block(self.app, "private static var hasFreshStatus:"))
        notice = block(self.app, "static var isActuallyVisible:")
        self.assertIn("if isBridgeConnected { return currentBridgeVisibility ?? false }", notice)
        self.assertIn("!enabled && UIApplication.shared.applicationState == .active", notice)
        self.assertIn("let wasVisible = hasFreshStatus && status & 5 == 5", self.app)

    def test_pet_hud_visibility_uses_frontmost_feedback_without_heartbeat_resubmits(self):
        delegate = source("Apelin/Application/AppDelegate.swift")
        for event in ("ForegroundBackground.changed", "ForegroundBackground.enabledChanged",
                      "UIApplication.willEnterForegroundNotification", "UIApplication.didEnterBackgroundNotification",
                      "UIApplication.didBecomeActiveNotification"):
            self.assertIn(event, delegate)
        self.assertIn("ForegroundBackground.enabled ? ForegroundBackground.currentBridgeVisibility : nil", delegate)
        self.assertIn("petVisibility.update(uiKitForeground: petUIKitForeground, bridge: bridge)", delegate)
        self.assertIn("handleAppForegroundChanged(change.foreground, revision: change.revision)", delegate)
        rule = block(source("Apelin/Service/PetHUDSupervisor.swift"), "struct PetHUDVisibility {")
        self.assertIn("let foreground = uiKitForeground && (bridge ?? true)", rule)
        self.assertIn("guard lastForeground != foreground else { return nil }", rule)
        self.assertIn("Tests/PetHUDLifecycle/PetVisibilityCheck.swift", source("Scripts/test-chat-transcript.sh"))
        self.assertNotIn("handleAppForegroundChanged", source("Apelin/Interface/Root/RootInterfaceController.swift"))

    def test_pet_hud_visibility_updates_are_ordered_and_survive_initial_configure(self):
        supervisor = source("Apelin/Service/PetHUDSupervisor.swift")
        visibility = block(supervisor, "func handleAppForegroundChanged(")
        self.assertIn("guard revision > visibilityRevision else { return }", visibility)
        self.assertIn("guard applicationInForeground != inForeground else { return }", visibility)
        self.assertIn("guard value.enabled, !value.showInApp else { return }", visibility)
        self.assertIn("configuringEpoch ?? hostEpoch", visibility)
        self.assertIn("intentSequence == failedSequence", visibility)
        self.assertIn("guard latest.enabled, !latest.showInApp else { return }", visibility)
        self.assertIn("await submit(value, manual: nil, epoch: epoch)", visibility)
        self.assertNotIn("setManualActivation(", visibility)
        self.assertNotIn("while ", visibility)
        submit = block(supervisor, "private func submit(")
        self.assertIn("configuringEpoch = epoch", submit)
        self.assertIn("if submitted == intentSequence { configuringEpoch = nil }", submit)

    def test_pet_hud_visibility_recovery_only_retries_outstanding_changes(self):
        delegate = block(source("Apelin/Application/AppDelegate.swift"), "func syncPetVisibility(")
        self.assertIn("else if name == ForegroundBackground.changed", delegate)
        self.assertIn("let revision = petVisibility.revision", delegate)
        self.assertIn("retryPendingVisibility(revision: revision)", delegate)
        supervisor = source("Apelin/Service/PetHUDSupervisor.swift")
        retry = block(supervisor, "func retryPendingVisibility(")
        for guard in ("revision == visibilityRevision", "let pending = pendingVisibility", "now >= pending.retryAfter",
                      "hostEpoch == nil", "configuringEpoch == nil", "!refreshing", "value.enabled, !value.showInApp"):
            self.assertIn(guard, retry)
        self.assertIn("await refreshVisibility(now: now)", retry)
        self.assertNotIn("submit(", retry)
        self.assertNotIn("manualActivation", retry)
        refresh = block(supervisor, "private func refreshVisibility(")
        self.assertLess(refresh.index("pendingVisibility?.retryAfter = now + 5"), refresh.index("await refresh()"))
        self.assertIn("await refreshVisibility()", block(supervisor, "func start()"))
        self.assertIn("await refreshVisibility()", block(supervisor, "func handleAppForegroundChanged("))
        self.assertIn("pendingVisibility = nil", block(supervisor, "private func accept("))

    def test_same_state_revision_keeps_the_outstanding_visibility_change(self):
        supervisor = source("Apelin/Service/PetHUDSupervisor.swift")
        change = block(supervisor, "func handleAppForegroundChanged(")
        same = change.index("guard applicationInForeground != inForeground")
        pending = change.index("pendingVisibility = PendingVisibility(revision: revision)")
        self.assertLess(change.index("visibilityRevision = revision"), same)
        self.assertLess(same, pending)
        self.assertLess(pending, change.index("await submit("))
        self.assertNotIn("visibilityRevision == revision", change)
        self.assertGreaterEqual(change.count("pendingVisibility?.revision == revision"), 3)
        self.assertNotIn("pendingVisibility = nil", block(supervisor, "private func markDisconnected("))

    def test_status_poll_and_mismatched_reply_cannot_acknowledge_visibility(self):
        supervisor = source("Apelin/Service/PetHUDSupervisor.swift")
        refresh = block(supervisor, "func refresh()")
        self.assertLess(refresh.index("guard !refreshing, configuringEpoch == nil"), refresh.index("petHUDStatus()"))
        submit = block(supervisor, "private func submit(")
        self.assertLess(submit.index("guard submitted == intentSequence"), submit.index("guard state.epoch == epoch"))
        self.assertIn("markDisconnected(", block(submit, "guard state.epoch == epoch"))
        self.assertLess(submit.index("guard state.epoch == epoch"), submit.index("accept(state)"))
        fixture = source("Tests/PetHUDLifecycle/PetVisibilityCheck.swift")
        for scenario in ("sameStateThenFailure", "staleFailure", "wrongEpoch", "pollDuringSubmit", "manualThenRestart"):
            self.assertIn("await service.interleave(." + scenario + ")", fixture)

    def test_cold_start_preferences_supersede_the_unconfirmed_configure_without_clicks(self):
        client = source("Apelin/Service/PetHUDSupervisor.swift")
        preferences = block(client, "func preferencesChanged(")
        first = block(preferences, "if let epoch = configuringEpoch")
        self.assertIn("await submit(value, manual: nil, epoch: epoch)", first)
        self.assertNotIn("manual: resetManualActivation", first)
        refresh = block(client, "func refresh()")
        revoke = block(refresh, "if hostEpoch != nil, hostEpoch != state.epoch")
        self.assertIn("markDisconnected(", revoke)
        self.assertLess(refresh.index("if hostEpoch != nil, hostEpoch != state.epoch"), refresh.index("await submit("))
        manual = block(client, "func setManualActivation(")
        self.assertIn("guard let epoch = hostEpoch", manual)
        self.assertNotIn("configuringEpoch ?? hostEpoch", manual)
        harness = source("Scripts/test-chat-transcript.sh")
        self.assertIn('"$work/pet-visibility" --toggle-in-flight\n', harness)
        self.assertIn('"$work/pet-visibility" --toggle-in-flight --show-in-app', harness)
        fixture = source("Tests/PetHUDLifecycle/PetVisibilityCheck.swift")
        self.assertIn("await service.interleave(.toggleDuringRestart)", fixture)
        self.assertIn("rejectedAfter == rejectedBefore", fixture)

    def test_swift_matching_rule_on_xcode_host(self):
        import shutil
        import subprocess
        import tempfile
        if not shutil.which("xcrun"):
            self.skipTest("本机缺少 Xcode；Swift 规则执行需在 macOS harness 补验")
        delegate = source("Apelin/Application/ConversationNotices.swift")
        rule = block(delegate, "nonisolated static func suppressesViewedConversation")
        program = '''
func suppressesViewedConversation(notificationSession: String, visibleSession: String?, actuallyVisible: Bool) -> Bool {
''' + rule + '''
}
for visible in [false, true] {
    for current: String? in [nil, "", "current", "other"] {
        for notice in ["", "current", "other"] {
            let expected = visible && current != nil && current != "" && notice == current
            precondition(suppressesViewedConversation(notificationSession: notice, visibleSession: current, actuallyVisible: visible) == expected)
        }
    }
}
print("通过：24组当前会话、其他会话、不可见、未知会话的生产 Swift 规则")
'''
        scratch = ROOT / ".build"
        scratch.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="notice-rule-", dir=scratch) as temp:
            path = Path(temp)
            (path / "main.swift").write_text(program, encoding="utf-8")
            subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5", str(path / "main.swift"), "-o", str(path / "check")], check=True)
            subprocess.run([str(path / "check")], check=True)

    def test_background_sync_depends_on_running_chats(self):
        runtime = source("Apelin/Interface/Chats/ChatRuntime.swift")
        watcher = block(runtime, "private func watchHostRuns()")
        self.assertIn("self.records.values.contains(where: { $0.summary.isWorking })", watcher)

    def test_both_flavors_and_corresponding_source_are_packaged(self):
        build = source("Background/build.sh")
        self.assertIn("roothide) arch=arm64e", build)
        self.assertIn("rootless) arch=arm64", build)
        packager = source("Scripts/package-deb.sh")
        self.assertIn("ForegroundSource", packager)
        self.assertIn("ApelinForeground.m ForegroundFocusServer.h ApelinForeground.plist build.sh README.md LICENSE", packager)
        self.assertIn("usr/share/apelin/ForegroundSource/ForegroundFocusServer.h", packager)
        self.assertIn('ldid -S -Cadhoc "$foreground_dir/ApelinForeground.dylib"', packager)
        self.assertIn('lipo -archs "$foreground_dir/ApelinForeground.dylib"', packager)
        self.assertIn("Background/build.sh", source("Makefile"))
        self.assertIn("ApelinForeground-LICENSE.txt", packager)
        self.assertIn("SceneCheck.m", source("Makefile"))

    def test_settings_entry_and_independent_options(self):
        settings = source("Apelin/Interface/Settings/SettingsViewController.swift")
        # 入口可以随设置分组整理移动；独立行、唯一出现及独立控制器才是行为约束。
        rows = block(settings, "private func rows(in section: Section)")
        groups = re.findall(r"case \.\w+: \[([^\]]*)\]", rows)
        background = [members for members in groups if ".foregroundBackground" in members]
        self.assertEqual(len(background), 1, "后台运行入口只能出现于一个设置分组")
        self.assertEqual([member.strip() for member in background[0].split(",")].count(".foregroundBackground"), 1)
        self.assertIn("case .foregroundBackground: page = ForegroundBackgroundController()", settings)
        self.assertIn("case .petHUD: page = PetHUDSettingsController()", settings)
        self.assertNotIn("[.foregroundBackground, .weChat]", settings)
        page = source("Apelin/Interface/Settings/ForegroundBackgroundController.swift")
        self.assertNotIn("case .license", page)
        for option in ("locked", "indicators", "lockIndicator"):
            self.assertIn("ForegroundBackground." + option, page)
            self.assertIn('forKey: "foregroundBackground.' + option + '"', self.app)
        self.assertIn("APFRefreshContainers();", self.module)
        self.assertIn("APFRefreshMarks();", self.module)

    def test_background_cards_and_matching_footers(self):
        page = source("Apelin/Interface/Settings/ForegroundBackgroundController.swift")
        self.assertIn("numberOfSections(in _: UITableView) -> Int { Row.allCases.count }", page)
        self.assertIn("numberOfRowsInSection _: Int) -> Int { 1 }", page)
        self.assertIn("Row(rawValue: indexPath.section)", page)
        self.assertIn("IndexPath(row: 0, section: $0.rawValue)", page)
        footer = block(page, "titleForFooterInSection section:")
        for row in ("enabled", "notifications", "locked", "indicators", "lockIndicator", "status", "protectionStatus"):
            self.assertIn("case ." + row + ":", footer)
        self.assertIn("未开启后台保活", footer)
        self.assertIn("任务进度实时活动与灵动岛实时显示", footer)
        self.assertNotIn("开源许可见设置", page)

    def test_provider_note_has_own_trailing_label_and_reserved_menu(self):
        page = source("Apelin/Interface/Settings/Accounts/ModelProvidersController.swift")
        self.assertNotIn("func providerTitle", page)
        self.assertIn("cell.accessoryView = menuButton(account)", page)
        self.assertIn("width: 32, height: 44", block(page, "private func menuButton"))
        row = block(page, "private final class ProviderAccountCell")
        for requirement in ("heading.alignment = .firstBaseline", "heading.addArrangedSubview(noteLabel)",
                            "title.setContentHuggingPriority(.defaultLow", "noteLabel.setContentHuggingPriority(.defaultHigh",
                            "multiplier: 0.45", "noteLabel.lineBreakMode = .byTruncatingTail",
                            "contentView.layoutMarginsGuide", "row.trailingAnchor.constraint(equalTo: margins.trailingAnchor)"):
            self.assertIn(requirement, row)
        self.assertNotIn("accessoryView =", row)
        self.assertEqual(row.count("adjustsFontForContentSizeCategory = true"), 3)

    def test_lock_mark_is_only_icon(self):
        name = block(self.module, "static id APFDisplayName")
        self.assertIn('stringByAppendingString:@" 🔒"', name)
        self.assertNotIn("已锁定", name)

    def test_unified_license_is_reviewed_and_gpl_gate_stays_closed(self):
        import copy
        import importlib.util
        import json
        spec = importlib.util.spec_from_file_location("license_collector", ROOT / "Scripts/collect-licenses.py")
        collector = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(collector)
        entries = collector.standalone_entries(str(ROOT))
        review = json.loads(source("Licenses/review.json"))
        review["binaryRevisions"] = {}
        review["notices"] = {item["id"]: review["notices"][item["id"]] for item in entries}
        review["gplExceptions"] = {item["id"]: review["gplExceptions"][item["id"]] for item in entries}
        collector.validate_review(review, [], entries)
        self.assertIn("Version 3", entries[0]["text"])
        self.assertIn("Serge Alagon", entries[0]["name"])
        changed = copy.deepcopy(entries)
        changed[0]["text"] += "changed"
        with self.assertRaises(SystemExit):
            collector.validate_review(review, [], changed)
        unknown = copy.deepcopy(entries)
        unknown[0]["id"] = "linked/unreviewed"
        review["notices"]["linked/unreviewed"] = review["notices"].pop(entries[0]["id"])
        review["gplExceptions"] = {}
        with self.assertRaises(SystemExit):
            collector.validate_review(review, [], unknown)

    def test_license_is_preserved_without_linking_into_app(self):
        self.assertIn("SPDX-License-Identifier: GPL-3.0-or-later", self.module)
        self.assertIn("Serge Alagon", self.module)
        self.assertIn("Version 3", source("Background/LICENSE"))
        project = source("Apelin.xcodeproj/project.pbxproj")
        self.assertNotIn("ApelinForeground.m", project)
        self.assertNotIn("Background/", project)


if __name__ == "__main__":
    unittest.main()
