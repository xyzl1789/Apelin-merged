import Darwin
import Foundation
import os
import ApelinCore
import ApelinProtocol
import CAppXPC

/// 仅 HUD 角色可进入；不初始化主应用的网络、通知、后台或实时活动发布器。
/// 控制端点只处理认证的查询/退出；会话状态与审批仍不授予 HUD 直接执行权限。
@MainActor
enum PetHUDHost {
    private static let startupLog = Logger(subsystem: "wiki.qaq.apelin", category: "PetHUD")

    static func run(interactive: Bool, instance: UUID) -> Int32 {
        guard let own = AppProcessKernelSnapshot.read(pid: getpid()) else {
            startupLog.error("HUD startup rejected: kernel identity unavailable")
            return EX_NOPERM
        }
        guard own.isMobile else {
            startupLog.error("HUD startup rejected: process credentials are not mobile")
            return EX_NOPERM
        }
        guard let executable = Bundle.main.executablePath else {
            startupLog.error("HUD startup rejected: application executable unavailable")
            return EX_NOPERM
        }
        guard own.isTrustedApplicationExecutable(executable) else {
            startupLog.error("HUD startup rejected: application executable is not trusted")
            return EX_NOPERM
        }
        guard own.identity.role == .petHUD(interactive: interactive, instance: instance) else {
            startupLog.error("HUD startup rejected: process role does not match requested HUD")
            return EX_NOPERM
        }
        if LPLoadInteractive() != interactive && !LPSaveInteractive(interactive) {
            startupLog.error("HUD startup failed: interaction preference could not be synchronized")
            return EX_TEMPFAIL
        }
        // 必须是用户显式打开的桌宠总开关；任意参数或任务数不能隐式开启。
        guard LPLoadEnabled() else {
            startupLog.info("HUD startup blocked: desktop pet switch is off")
            return PetHUDChildExit.preferencesDisabledCode
        }
        // HUD 从自身已认证的规范化安装路径取得后台根位置，不向通用服务索要权限。
        // 随主应用退出的绑定由唯一后台监督器持有；root 父进程不能冒充主应用。
        let mode = LPLoadLifecycle()
        let suffix = "/Applications/Apelin.app/Apelin"
        guard own.executable.hasSuffix(suffix) else {
            startupLog.error("桌宠启动被拒绝：无法确定本端可信安装位置")
            return EX_NOPERM
        }
        let prefix = String(own.executable.dropLast(suffix.count))
        let installRoot = prefix.isEmpty ? "/" : prefix
        let mirror = LPStateMirror()
        guard let control = LPPetControlServer(daemonInstallRoot: installRoot, mirror: mirror) else {
            startupLog.error("HUD startup failed: control server initialization returned nil")
            return EX_TEMPFAIL
        }
        guard control.start() else {
            startupLog.error("HUD startup failed: authenticated control endpoint could not start")
            return EX_TEMPFAIL
        }
        defer { control.finish() }
        LPPetHUDRegisterLifecycleCallbacks({ ready in
            control.setWindowReady(ready)
        }, {
            guard control.shouldKeepRunning(), LPLoadEnabled(),
                  LPLoadInteractive() == interactive, LPLoadLifecycle() == mode else { return false }
            return true
        })
        LPPetHUDRegisterCallbacks(
            { DataFolder.app.root.path },
            { pinned, focus in mirror.snapshot(pinned: pinned, focus: focus) },
            { sessionID in
                if mirror.containsSession(sessionID) { openSession(sessionID) }
            },
            { availableAvatarIDs() },
            { key in localized(key) }
        )
        LPPetHUDRegisterOpenSessionCallback { sessionID in
            if mirror.containsSession(sessionID) { openSession(sessionID) }
        }
        // 不返回决定或选项；点击时再次校验原 ID 仍属于未过期、认证的当前镜像。
        // 根命令的设备所有者验证仅在原会话执行，不存在 HUD 的 ownerVerified 快捷路径。
        LPPetHUDRegisterReviewApprovalCallback { sessionID, approvalID in
            if mirror.containsApproval(approvalID, session: sessionID) { openSession(sessionID) }
        }
        LPPetHUDRegisterApprovalCallback { actionID, decision, optionMask in
            if mirror.queueApproval(actionID, decision: decision, optionMask: optionMask) {
                notify_post(PetPluginRequest.clickNotification)
            }
        }
        // HUD只排入当前已认证镜像中的不透明actionID；不会回传task命令或审批正文。
        LPPetHUDRegisterActionCallback { actionID in
            if mirror.queueAction(actionID) {
                // 无正文的唤醒提示。后台只能领取当前认证镜像中排队的一次点击。
                notify_post(PetPluginRequest.clickNotification)
            }
        }
        return LPPetHUDRun(interactive)
    }

    nonisolated private static func availableAvatarIDs() -> [String] {
        // 仅在用户点快捷切换时读取并复核，不在心跳中反复扫描图像目录。
        LPPetHUDAvailableAvatarIDs(DataFolder.app.root.path)
    }

    nonisolated private static func openSession(_ id: String) {
        guard UUID(uuidString: id) != nil else { return }
        LPOpenDeepLink("apelin://conversation/\(id)")
    }

    nonisolated private static func localized(_ key: String) -> String {
        [
            "Open Apelin": "打开 Apelin", "Pinned": "已固定", "Focus": "关注",
            "Stop": "在会话中停止", "Pop Out": "移出边缘", "Dock to Edge": "贴靠边缘",
            "Switch Pet": "切换角色", "Pass-Through": "切换为触摸穿透",
            "Pet Settings": "打开主应用", "Close Pet HUD": "关闭桌宠",
            "Allow": "允许", "Always": "始终允许", "Deny": "拒绝",
            "Verify in Apelin": "前往 Apelin 验证", "Submit": "提交",
            "Skip": "跳过", "Other in Apelin": "在 Apelin 填写其他回答",
            "Question": "问题", "Multi-Select": "可多选", "Approval Required": "等待审批",
            "Root Approval": "需要设备所有者确认",
        ][key] ?? "桌宠操作"
    }
}
