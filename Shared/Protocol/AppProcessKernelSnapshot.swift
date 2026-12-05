import CAppProcessIdentity
import Darwin
import Foundation

/// 本值只能从生产 C 读取器建立；模型身份、路径或磁盘 PID 文件都不能伪造它。
/// C 结构仅含值与固定大小数组，不含跨线程指针；创建后不再修改。
struct AppProcessKernelSnapshot: @unchecked Sendable {
    let identity: AppProcessIdentity
    let executable: String
    let arguments: [String]
    private let native: APProcessSnapshot

    private init?(_ value: APProcessSnapshot) {
        var value = value
        guard let pathBytes = APProcessExecutable(&value),
              let executable = String(validatingUTF8: pathBytes), !executable.isEmpty,
              value.arguments.count > 0, value.arguments.count <= UInt32(AP_PROCESS_MAX_ARGUMENTS)
        else { return nil }
        var arguments: [String] = []
        for index in 0 ..< value.arguments.count {
            guard let bytes = APProcessArgument(&value, index),
                  let argument = String(validatingUTF8: bytes)
            else { return nil }
            arguments.append(argument)
        }
        let role = AppProcessRole.resolve(arguments: arguments)
        guard let identity = AppProcessIdentity(
            pid: value.pid,
            startedAtSeconds: value.startedAtSeconds,
            startedAtMicroseconds: value.startedAtMicroseconds,
            role: role
        ) else { return nil }
        self.identity = identity
        self.executable = executable
        self.arguments = arguments
        native = value
    }

    /// 只读一个明确 PID；不按进程名枚举，也不把插件宿主或 HUD 当作主应用。
    static func read(pid: Int32) -> AppProcessKernelSnapshot? {
        var value = APProcessSnapshot()
        guard APProcessSnapshotRead(pid, &value) else { return nil }
        return AppProcessKernelSnapshot(value)
    }

    /// 仅接收调用方从 XPC 内核接口拿到的 token，不能从 JSON 解码此字段。
    static func read(auditToken: audit_token_t) -> AppProcessKernelSnapshot? {
        var token = auditToken
        var value = APProcessSnapshot()
        guard withUnsafePointer(to: &token, {
            APProcessSnapshotReadForAuditToken($0, MemoryLayout<audit_token_t>.size, &value)
        }) else { return nil }
        return AppProcessKernelSnapshot(value)
    }

    /// 对端 PID、审计 token 与 pidversion 均由内核取得，必须先于任何报文读取。
    static func peer(on socketFD: Int32) -> AppProcessKernelSnapshot? {
        var value = APProcessSnapshot()
        guard APProcessPeerRead(socketFD, &value) else { return nil }
        return AppProcessKernelSnapshot(value)
    }

    var isMobile: Bool { withUnsafePointer(to: native) { APProcessSnapshotIsMobile($0) } }
    var hasExited: Bool { withUnsafePointer(to: native) { APProcessSnapshotHasExited($0) } }

    /// 原生传输只借用本快照，不能从控制报文构造或覆盖内核证据。
    func withNativeSnapshot<Result>(_ body: (UnsafePointer<APProcessSnapshot>) -> Result) -> Result {
        withUnsafePointer(to: native, body)
    }
    var hasTrustedExecutable: Bool { withUnsafePointer(to: native) { APProcessSnapshotHasTrustedExecutable($0) } }

    func isSameProcess(as other: AppProcessKernelSnapshot) -> Bool {
        withUnsafePointer(to: native) { left in
            withUnsafePointer(to: other.native) { right in APProcessSnapshotEqual(left, right) }
        }
    }

    /// 每次命令都重新读同一个 socket 的内核对端，不沿用可被 PID 重用的数字缓存。
    func stillOwnsPeer(on socketFD: Int32) -> Bool {
        withUnsafePointer(to: native) { APProcessPeerMatches(socketFD, $0) }
    }

    func isTrustedApplicationExecutable(_ expected: String) -> Bool {
        guard !expected.utf8.contains(0), expected.hasPrefix("/"),
              let path = realpath(expected, nil)
        else { return false }
        defer { free(path) }
        return hasTrustedExecutable && executable == String(cString: path)
    }
}

/// 这是身份验证，不是权限授予。绑定只允许桌宠控制协议，不接受 agentApprove、
/// root、构建或任意命令；这些请求仍只能走既有会话服务及主应用的设备所有者验证。
struct PetHUDPeerBinding: Sendable {
    let hud: AppProcessKernelSnapshot
    let application: AppProcessKernelSnapshot

    init?(hud: AppProcessKernelSnapshot, application: AppProcessKernelSnapshot, expectedExecutable: String) {
        guard case .petHUD = hud.identity.role, application.identity.role == .application,
              hud.isMobile, application.isMobile,
              hud.isTrustedApplicationExecutable(expectedExecutable),
              application.isTrustedApplicationExecutable(expectedExecutable),
              hud.executable == application.executable,
              hud.identity.pid != application.identity.pid
        else { return nil }
        self.hud = hud
        self.application = application
    }

    /// 主应用客户端：对端必须是这一次期望的桌宠完整身份，不能只认 socket 的文件名。
    func authenticateHUD(on socketFD: Int32) -> Bool {
        guard let peer = AppProcessKernelSnapshot.peer(on: socketFD),
              peer.isSameProcess(as: hud), peer.identity == hud.identity
        else { return false }
        return hud.stillOwnsPeer(on: socketFD)
    }

    /// 桌宠服务端：报文解码前核对绑定的主应用；同 UID 的插件宿主不在允许范围内。
    func authenticateApplication(on socketFD: Int32) -> Bool {
        guard let peer = AppProcessKernelSnapshot.peer(on: socketFD),
              peer.identity.role == .application, peer.isSameProcess(as: application)
        else { return false }
        return application.stillOwnsPeer(on: socketFD)
    }
}
