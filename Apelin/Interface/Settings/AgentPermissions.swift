import ApelinProtocol
import Foundation

extension Notification.Name {
    static let agentPermissionsChanged = Notification.Name("wiki.qaq.apelin.agentPermissionsChanged")
}

/// 三项设备级选择：权限模式、逐次屏幕询问和独立解锁许可。
enum AgentPermissions {
    static var mode: ApprovalMode {
        get {
            UserDefaults.standard.string(forKey: "agent.permissionMode")
                .flatMap(ApprovalMode.init(rawValue:)) ?? .relaxed
        }
        set {
            guard newValue != mode else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: "agent.permissionMode")
            NotificationCenter.default.post(name: .agentPermissionsChanged, object: nil)
        }
    }

    /// Ask Before Using the Screen (owner, 2026-10-30): on unless the reader
    /// turned it off. While on, the agent asks before every UI tree read,
    /// UI action and icli command, in every mode, and the host holds it to
    /// that (`ScreenConsent`).
    static var asksBeforeScreen: Bool {
        get { UserDefaults.standard.object(forKey: "agent.asksBeforeScreen") as? Bool ?? true }
        set {
            guard newValue != asksBeforeScreen else { return }
            UserDefaults.standard.set(newValue, forKey: "agent.asksBeforeScreen")
            NotificationCenter.default.post(name: .agentPermissionsChanged, object: nil)
        }
    }

    /// 关闭逐次屏幕询问时，只有显式开启此项才允许智能体解锁；旧设置默认关闭。
    static var allowsUnlock: Bool {
        get { UserDefaults.standard.object(forKey: "agent.allowsUnlock") as? Bool ?? false }
        set {
            guard newValue != allowsUnlock else { return }
            UserDefaults.standard.set(newValue, forKey: "agent.allowsUnlock")
            NotificationCenter.default.post(name: .agentPermissionsChanged, object: nil)
        }
    }

    static func title(for mode: ApprovalMode) -> String {
        switch mode {
        case .confirm: String(localized: "Strict")
        case .relaxed: String(localized: "Relaxed")
        case .full: String(localized: "Full")
        }
    }

    static var explanation: String {
        "严格：执行命令和敏感操作前询问。\n\n宽松：在应用权限范围内直接执行这些操作；以 root 身份运行的命令仍会询问。\n\n完全：以 root 身份运行命令也无需询问。"
    }
}
