import Foundation

/// 同一可执行文件的进程角色。只有应用角色可以进入 UIApplicationMain。
/// 此处只解析参数，不枚举进程、不启动 UIKit，也不把可执行路径相同当成角色相同。
enum AppProcessRole: Equatable, Sendable {
    case application
    case petHUD(interactive: Bool, instance: UUID)
    case pluginHost
    case invalid

    static func resolve(arguments: [String]) -> AppProcessRole {
        guard let executable = arguments.first, !executable.isEmpty,
              arguments.allSatisfy({ !$0.utf8.contains(0) })
        else { return .invalid }
        let values = Array(arguments.dropFirst())
        let reserved = values.filter {
            $0.hasPrefix("--pet-") || $0.hasPrefix("--plugin-host")
        }
        guard !reserved.isEmpty else { return .application }

        if values == ["--plugin-host"] { return .pluginHost }
        guard values.count == 3,
              values[0] == "--pet-hud" || values[0] == "--pet-hud-touch",
              values[1] == "--pet-instance",
              let instance = UUID(uuidString: values[2])
        else { return .invalid }
        return .petHUD(interactive: values[0] == "--pet-hud-touch", instance: instance)
    }

    var allowsUIApplicationMain: Bool { self == .application }
}

/// 调用方须从内核读取 PID 和启动时间，并读取真实参数后才能建立此身份。
/// 本模型不负责获取这些证据；只凭包名、可执行路径或 PID 不足以构造可信身份。
struct AppProcessIdentity: Equatable, Sendable {
    let pid: Int32
    let startedAtSeconds: UInt64
    let startedAtMicroseconds: UInt32
    let role: AppProcessRole

    init?(
        pid: Int32,
        startedAtSeconds: UInt64,
        startedAtMicroseconds: UInt32,
        role: AppProcessRole
    ) {
        guard pid > 1, startedAtSeconds > 0, startedAtMicroseconds < 1_000_000,
              role != .invalid
        else { return nil }
        self.pid = pid
        self.startedAtSeconds = startedAtSeconds
        self.startedAtMicroseconds = startedAtMicroseconds
        self.role = role
    }
}
