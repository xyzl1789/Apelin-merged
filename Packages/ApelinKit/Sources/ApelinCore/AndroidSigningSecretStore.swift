import Foundation
import Security

/// 仅 Android 密钥库的密码材料；不包含路径，不进入项目清单、注册表或任务记录。
public struct AndroidSigningSecret: Codable, Sendable, Equatable {
    public var alias: String
    public var storePassword: String
    public var keyPassword: String

    public init(alias: String, storePassword: String, keyPassword: String) {
        self.alias = alias
        self.storePassword = storePassword
        self.keyPassword = keyPassword
    }

    public var isValid: Bool {
        !alias.isEmpty && alias.utf8.count <= 256
            && storePassword.count >= 6 && storePassword.utf8.count <= 4096
            && keyPassword.count >= 6 && keyPassword.utf8.count <= 4096
            && ![alias, storePassword, keyPassword].contains(where: CanonicalPath.containsNUL)
    }

    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128
            && id.utf8.allSatisfy { byte in
                (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
                    || (48 ... 57).contains(byte) || byte == 45 || byte == 95
            }
    }
}

public protocol AndroidSigningSecretStore: Sendable {
    func load(id: String) throws -> AndroidSigningSecret?
    func save(_ secret: AndroidSigningSecret, id: String) throws
    func remove(id: String) throws
}

/// 环境与构建 worker 共用的独立组；不扩大 Git、账号或插件的凭据访问权限。
/// 首次解锁后可用于后台构建，仅本机保存，不通过 iCloud 同步。
public struct KeychainAndroidSigningSecretStore: AndroidSigningSecretStore {
    public static let service = "wiki.qaq.apelin.android-signing"
    public static let accessGroup = "wiki.qaq.apelin.android-signing"

    public init() {}

    public func load(id: String) throws -> AndroidSigningSecret? {
        var query = try itemQuery(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = result as? Data else { throw Failure(status: status) }
        // 密码项损坏时保留原项并报告错误，不能用空值覆盖。
        let secret = try JSONDecoder().decode(AndroidSigningSecret.self, from: bytes)
        guard secret.isValid else { throw Failure(status: errSecDecode) }
        return secret
    }

    public func save(_ secret: AndroidSigningSecret, id: String) throws {
        guard secret.isValid else { throw Failure(status: errSecParam) }
        let query = try itemQuery(id)
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(secret),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Failure(status: status) }
        var item = query
        item.merge(values) { _, new in new }
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw Failure(status: added) }
    }

    public func remove(id: String) throws {
        let status = SecItemDelete(try itemQuery(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }

    private func itemQuery(_ id: String) throws -> [String: Any] {
        guard AndroidSigningSecret.isValidID(id) else { throw Failure(status: errSecParam) }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccessGroup as String: Self.accessGroup,
            kSecAttrAccount as String: id,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    private struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "无法访问 Android 签名钥匙串（错误 \(status)）。请解锁设备后重试。" }
    }
}
