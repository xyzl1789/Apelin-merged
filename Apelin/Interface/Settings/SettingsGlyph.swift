import UIKit

/// 设置功能行的装饰图标；含义由既有标题和数值表达，不额外朗读图像名称。
/// 符号名保持为字面量，让现有的符号可用性检查能够逐项核对。
enum SettingsGlyph {
    // MARK: - 主设置入口

    case preferences, modelProviders, defaultModels, permissionMode, promptInjection
    case mcpServers, autoAssistant, usageStats, checkIn, memories, skills
    case toolchains, sdks, android, developmentTools, apps, templates, storage, background, petHUD, channel, plugins, git
    case version, licenses, logs

    // MARK: - 偏好与权限

    case appearance, launch, returnKey, compression, theme
    case modeConfirm, modeRelaxed, modeFull, screenAccess, unlock, passcode

    // MARK: - 模型、环境与功能动作

    case title, vision, imageGeneration, catalogEntry, parameter
    case runtimeStatus, pairWireless, connectDevice, createKeystore
    case signingTool, python, pluginHost, nativeCapability, reloadPlugins
    case prepareWithAgent, buildPlatform, debugBuild, releaseBuild, roothide, rootless
    case importFile, selfTest, code, folder, live, wipe, share

    // MARK: - 本地独有设置

    case info, measureModels, measureInterval, measurementHistory
    case excludedProviders, excludedModels
    case notifications, backgroundLock, runningIndicator, lockIndicator
    case repositoryCreate, repositoryLink, gitHubSignedIn, gitHubSignIn

    /// 会话侧栏与设置首页共用同一符号，尺寸由各自的行配置决定。
    static let pluginSymbol = "cube.transparent"

    /// 沿用上游最终版的小图标占位，不改变现有表格的行高或内边距。
    static let slot = CGSize(width: 22, height: 22)
    static let size = CGSize(width: 19, height: 19)

    var image: UIImage? {
        let configuration = UIImage.SymbolConfiguration(textStyle: .subheadline)
        let image: UIImage? = switch self {
        case .preferences, .parameter: UIImage(systemName: "slider.horizontal.3", withConfiguration: configuration)
        case .modelProviders: UIImage(systemName: "person.2", withConfiguration: configuration)
        case .defaultModels: UIImage(systemName: "star", withConfiguration: configuration)
        case .permissionMode: UIImage(systemName: "lock.shield", withConfiguration: configuration)
        case .promptInjection: UIImage(systemName: "text.quote", withConfiguration: configuration)
        case .mcpServers: UIImage(systemName: "network", withConfiguration: configuration)
        case .autoAssistant: UIImage(systemName: "bolt.circle", withConfiguration: configuration)
        case .usageStats: UIImage(systemName: "chart.bar", withConfiguration: configuration)
        case .checkIn: UIImage(systemName: "checkmark.circle", withConfiguration: configuration)
        case .memories: UIImage(systemName: "brain.head.profile", withConfiguration: configuration)
        case .skills: UIImage(systemName: "puzzlepiece.extension", withConfiguration: configuration)
        case .toolchains: UIImage(systemName: "hammer", withConfiguration: configuration)
        case .sdks: UIImage(systemName: "shippingbox", withConfiguration: configuration)
        case .android: UIImage(systemName: "cpu", withConfiguration: configuration)
        case .developmentTools: UIImage(systemName: "wrench.and.screwdriver", withConfiguration: configuration)
        case .apps: UIImage(systemName: "square.grid.2x2", withConfiguration: configuration)
        case .templates: UIImage(systemName: "rectangle.stack", withConfiguration: configuration)
        case .storage: UIImage(systemName: "internaldrive", withConfiguration: configuration)
        case .background: UIImage(systemName: "arrow.triangle.2.circlepath", withConfiguration: configuration)
        case .petHUD: UIImage(systemName: "pawprint", withConfiguration: configuration)
        case .plugins: UIImage(systemName: Self.pluginSymbol, withConfiguration: configuration)
        case .runtimeStatus: UIImage(systemName: "waveform.path.ecg", withConfiguration: configuration)
        case .pairWireless: UIImage(systemName: "wifi", withConfiguration: configuration)
        case .connectDevice: UIImage(systemName: "link", withConfiguration: configuration)
        case .createKeystore: UIImage(systemName: "key", withConfiguration: configuration)
        case .signingTool: UIImage(systemName: "signature", withConfiguration: configuration)
        case .python: UIImage(systemName: "terminal", withConfiguration: configuration)
        case .pluginHost: UIImage(systemName: "server.rack", withConfiguration: configuration)
        case .nativeCapability: UIImage(systemName: "cpu", withConfiguration: configuration)
        case .reloadPlugins: UIImage(systemName: "arrow.clockwise", withConfiguration: configuration)
        case .prepareWithAgent: UIImage(systemName: "sparkles", withConfiguration: configuration)
        case .buildPlatform: UIImage(systemName: "square.stack.3d.up", withConfiguration: configuration)
        case .debugBuild: UIImage(systemName: "ladybug", withConfiguration: configuration)
        case .releaseBuild: UIImage(systemName: "shippingbox", withConfiguration: configuration)
        case .roothide: UIImage(systemName: "eye.slash", withConfiguration: configuration)
        case .rootless: UIImage(systemName: "folder.badge.gearshape", withConfiguration: configuration)
        case .channel: UIImage(systemName: "bubble.left.and.bubble.right", withConfiguration: configuration)
        case .git: UIImage(systemName: "arrow.triangle.branch", withConfiguration: configuration)
        case .version, .code: UIImage(systemName: "number", withConfiguration: configuration)
        case .licenses: UIImage(systemName: "doc.text", withConfiguration: configuration)
        case .logs: UIImage(systemName: "doc.text.magnifyingglass", withConfiguration: configuration)
        case .appearance: UIImage(systemName: "circle.lefthalf.filled", withConfiguration: configuration)
        case .launch: UIImage(systemName: "play.circle", withConfiguration: configuration)
        case .returnKey: UIImage(systemName: "return", withConfiguration: configuration)
        case .compression: UIImage(systemName: "rectangle.compress.vertical", withConfiguration: configuration)
        case .theme: UIImage(systemName: "paintbrush", withConfiguration: configuration)
        case .modeConfirm: UIImage(systemName: "hand.raised", withConfiguration: configuration)
        case .modeRelaxed: UIImage(systemName: "bolt", withConfiguration: configuration)
        case .modeFull: UIImage(systemName: "exclamationmark.shield", withConfiguration: configuration)
        case .screenAccess: UIImage(systemName: "eye", withConfiguration: configuration)
        case .unlock: UIImage(systemName: "lock.open", withConfiguration: configuration)
        case .passcode: UIImage(systemName: "key", withConfiguration: configuration)
        case .title: UIImage(systemName: "textformat", withConfiguration: configuration)
        case .vision: UIImage(systemName: "photo", withConfiguration: configuration)
        case .imageGeneration: UIImage(systemName: "wand.and.stars", withConfiguration: configuration)
        case .catalogEntry: UIImage(systemName: "book", withConfiguration: configuration)
        case .importFile: UIImage(systemName: "square.and.arrow.down", withConfiguration: configuration)
        case .selfTest: UIImage(systemName: "checkmark.seal", withConfiguration: configuration)
        case .folder: UIImage(systemName: "folder", withConfiguration: configuration)
        case .repositoryCreate: UIImage(systemName: "folder.badge.plus", withConfiguration: configuration)
        case .repositoryLink: UIImage(systemName: "link", withConfiguration: configuration)
        case .gitHubSignedIn: UIImage(systemName: "checkmark.seal", withConfiguration: configuration)
        case .gitHubSignIn: UIImage(systemName: "person.crop.circle.badge.plus", withConfiguration: configuration)
        case .live: UIImage(systemName: "dot.radiowaves.left.and.right", withConfiguration: configuration)
        case .wipe: UIImage(systemName: "trash", withConfiguration: configuration)
        case .share: UIImage(systemName: "square.and.arrow.up", withConfiguration: configuration)
        case .info: UIImage(systemName: "info.circle", withConfiguration: configuration)
        case .measureModels: UIImage(systemName: "speedometer", withConfiguration: configuration)
        case .measureInterval: UIImage(systemName: "timer", withConfiguration: configuration)
        case .measurementHistory: UIImage(systemName: "clock.arrow.circlepath", withConfiguration: configuration)
        case .excludedProviders: UIImage(systemName: "person.2.slash", withConfiguration: configuration)
        case .excludedModels: UIImage(systemName: "line.3.horizontal.decrease.circle", withConfiguration: configuration)
        case .notifications: UIImage(systemName: "bell", withConfiguration: configuration)
        case .backgroundLock: UIImage(systemName: "lock", withConfiguration: configuration)
        case .runningIndicator: UIImage(systemName: "circle.dotted", withConfiguration: configuration)
        case .lockIndicator: UIImage(systemName: "lock.fill", withConfiguration: configuration)
        }
        // 系统符号也只作装饰，避免列表标题与图像名称重复进入辅助功能。
        image?.isAccessibilityElement = false
        image?.accessibilityLabel = ""
        return image
    }
}

extension UIListContentConfiguration {
    /// 仅增加标题前的图像；保留行原有字体、边距、触控区域及附属控件。
    mutating func leadingGlyph(_ glyph: SettingsGlyph, tint: UIColor? = nil) {
        image = glyph.image
        imageProperties.maximumSize = SettingsGlyph.size
        imageProperties.reservedLayoutSize = SettingsGlyph.slot
        if let tint {
            imageProperties.tintColor = tint
        }
    }
}
