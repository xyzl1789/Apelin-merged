import Darwin
import XPC

/// Decides before the first request is decoded: the audit token's euid (root
/// or mobile), the entitlements, then the executable on disk, which must be a
/// client this package installed and still root-owned and not writable by
/// anyone else. Require `platform-application` only while the app carries it.
struct PeerAuthenticator {
    private static let requiredEntitlements = [
        AppProtocol.clientEntitlement,
        "com.apple.private.security.no-sandbox",
        "platform-application",
    ]

    let installRoot: String

    func authenticate(_ connection: xpc_connection_t) -> Bool {
        var token = audit_token_t()
        daemonConnectionAuditToken(connection, &token)
        let euid = token.val.1
        let pid = Int32(bitPattern: token.val.5)
        guard pid > 1, euid == 0 || euid == SpawnIdentity.mobile.uid,
              Self.requiredEntitlements.allSatisfy({ hasEntitlement($0, token: &token) }),
              let path = executablePath(pid: pid) else { return false }
        guard AppProtocol.clientPaths.contains(where: {
            canonicalPath((installRoot == "/" ? "" : installRoot) + $0) == path
        }), isRootOwnedExecutable(path),
            let process = AppProcessKernelSnapshot.read(auditToken: token),
            process.identity.role == .application,
            process.isTrustedApplicationExecutable(path)
        else { return false }
        // HUD 与插件宿主虽然来自同一 Mach-O 并携带相同 entitlement，也不能借此
        // 进入主应用的审批、root、文件或任意命令接口。角色在解码首个请求之前核对。
        return true
    }

    private func hasEntitlement(_ name: String, token: inout audit_token_t) -> Bool {
        guard let value = name.withCString({ daemonCopyEntitlement($0, &token) }) else { return false }
        return xpc_get_type(value) == AppXPC.typeBool && xpc_bool_get_value(value)
    }
}
