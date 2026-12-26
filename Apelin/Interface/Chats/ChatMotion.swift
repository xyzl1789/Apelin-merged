import UIKit

/// 只管理聊天的装饰层，不改变任务、统计和桌宠的生命周期。分项值独立保存。
@MainActor enum ChatMotion {
    enum Effect: String, CaseIterable {
        case master, ink, comet, code, plane, pet, stars, radar, tools, finish, flip, ring, crown, pin, lens, pulse, galaxy, transfer, factory, achievements, power

        case galaxyFit, galaxyIcons, radarIcons, historyIcons, sessionIcons, workspaceIcons, workspaceCycle
        case folderGlow, folderNudge, folderSmoke, folderBounce
        case waitMood, waitResponse, waitQueue, waitApproval, waitRoot, waitQuestion, waitNetwork

        var title: String {
            switch self {
            case .galaxyFit: return String(localized: "Fit Galaxy to Screen")
            case .galaxyIcons: return String(localized: "Galaxy Activity Icons")
            case .radarIcons: return String(localized: "Radar List Activity Icons")
            case .historyIcons: return String(localized: "History Activity Icons")
            case .sessionIcons: return String(localized: "Sidebar Chat Activity Icons")
            case .workspaceIcons: return String(localized: "Workspace Activity Groups")
            case .workspaceCycle: return String(localized: "Rotate Workspace Icons")
            case .folderGlow: return String(localized: "Workspace Glow While Working")
            case .folderNudge: return String(localized: "Workspace Shake for Input")
            case .folderSmoke: return String(localized: "Workspace Smoke After a Long Wait")
            case .folderBounce: return String(localized: "Workspace Bounce on Completion")
            case .waitMood: return String(localized: "Waiting Moods")
            case .waitResponse: return String(localized: "Waiting for a Response: Clock")
            case .waitQueue: return String(localized: "Queued: Hourglass")
            case .waitApproval: return String(localized: "Approval: Waving Hand")
            case .waitRoot: return String(localized: "Root Approval: Lock")
            case .waitQuestion: return String(localized: "Question: Speech Bubble")
            case .waitNetwork: return String(localized: "Network Wait: Signal")
            case .master: return String(localized: "Motion Effects")
            case .ink: return String(localized: "Ink Reveal")
            case .comet: return String(localized: "Comet Cursor")
            case .code: return String(localized: "Code Block Glow")
            case .plane: return String(localized: "Paper Plane")
            case .pet: return String(localized: "Pet Interactions")
            case .stars: return String(localized: "Star Navigator")
            case .radar: return String(localized: "Chat Radar")
            case .tools: return String(localized: "Tool Animations")
            case .finish: return String(localized: "Reply Finish")
            case .flip: return String(localized: "Statistics Flip")
            case .ring: return String(localized: "Context Glow")
            case .crown: return String(localized: "100-Call Crown")
            case .pin: return String(localized: "Pin Spring")
            case .lens: return String(localized: "Search Lens")
            case .pulse: return String(localized: "Title Pulse")
            case .galaxy: return String(localized: "Galaxy Orbits")
            case .transfer: return String(localized: "Chat Signals")
            case .factory: return String(localized: "Build Factory")
            case .achievements: return String(localized: "Hidden Achievements")
            case .power: return String(localized: "Pause in Low Power Mode")
            }
        }
    }

    static let changed = Notification.Name("ChatMotion.changed")
    static let styles = [String(localized: "Subtle"), String(localized: "Lively"), String(localized: "Playful")]
    private static let prefix = "chat.motion."
    private static var disabled = Set(Effect.allCases.filter {
        (UserDefaults.standard.object(forKey: prefix + $0.rawValue) as? Bool) == false
    })
    private(set) static var style: Int = {
        let index = UserDefaults.standard.object(forKey: prefix + "style") as? Int ?? 1
        return styles.indices.contains(index) ? index : 1
    }()

    static var strength: CGFloat { [0.65, 1, 1.25][style] }
    static var summary: String { enabled(.master) ? styles[style] : String(localized: "Off") }
    static func selected(_ effect: Effect) -> Bool { !disabled.contains(effect) }
    static func enabled(_ effect: Effect) -> Bool { selected(.master) && selected(effect) }
    static func allows(_ effect: Effect) -> Bool {
        enabled(effect) && !UIAccessibility.isReduceMotionEnabled
            && !(selected(.power) && ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    static func set(_ effect: Effect, to on: Bool) {
        if on { disabled.remove(effect) } else { disabled.insert(effect) }
        UserDefaults.standard.set(on, forKey: prefix + effect.rawValue)
        NotificationCenter.default.post(name: changed, object: nil)
    }

    private static let powerObserver = NotificationCenter.default.addObserver(
        forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
    ) { _ in
        MainActor.assumeIsolated { NotificationCenter.default.post(name: changed, object: nil) }
    }

    static func observePower() { _ = powerObserver }

    static func chooseStyle(_ index: Int) {
        guard styles.indices.contains(index) else { return }
        style = index
        UserDefaults.standard.set(index, forKey: prefix + "style")
        NotificationCenter.default.post(name: changed, object: nil)
    }
}
