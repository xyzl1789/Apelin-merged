import Foundation
import KWWKAI

/// Trae CN 签到只接受用户从该账号的官方客户端取得并明确绑定的 DID。
enum TraeCNCheckInDeviceID {
    static let credentialKey = "checkinDeviceId"
    private static let storageKeyPrefix = "iCubeAuthInfo://icube-dc:"

    static func stored(in credentials: OAuthCredentials) -> String? {
        guard case let .string(value)? = credentials.extras[credentialKey] else { return nil }
        return parse(value)
    }

    /// 仅解析完整数字、完整官方 storage key，或仅含一个对应键的 JSON 片段。
    /// 格式检查不能证明 DID 的服务端归属；这里绝不截断、重排或补造数字。
    static func parse(_ input: String?) -> String? {
        guard let input else { return nil }
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 4_096 else { return nil }
        if valid(value) { return value }
        if let deviceID = fromStorageKey(value) { return deviceID }
        guard let data = value.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        if let key = object as? String { return fromStorageKey(key) }
        guard let dictionary = object as? [String: Any] else { return nil }
        let keys = dictionary.keys.filter { $0.hasPrefix(storageKeyPrefix) }
        guard keys.count == 1, let key = keys.first else { return nil }
        return fromStorageKey(key)
    }

    /// 普通续期、同用户重登只沿用当前存储的绑定；清除后不复活旧快照里的 DID。
    /// 换成另一个用户时也不继承原绑定。
    static func preservingBinding(in incoming: OAuthCredentials, current: OAuthCredentials?) -> OAuthCredentials {
        var saved = incoming
        saved.extras.removeValue(forKey: credentialKey)
        if let current, SignInIdentity.matches(current, incoming, provider: .trae),
           let deviceID = stored(in: current) {
            saved.extras[credentialKey] = .string(deviceID)
        }
        return saved
    }

    private static func fromStorageKey(_ value: String) -> String? {
        guard value.hasPrefix(storageKeyPrefix) else { return nil }
        let candidate = String(value.dropFirst(storageKeyPrefix.count))
        return valid(candidate) ? candidate : nil
    }

    private static func valid(_ value: String) -> Bool {
        // 64 位是本地输入上限，不是假定官方 DID 长度；前导零也原样保留。
        guard !value.isEmpty, value.count <= 64 else { return false }
        return value.allSatisfy { $0.isASCII && $0.isNumber }
    }
}
