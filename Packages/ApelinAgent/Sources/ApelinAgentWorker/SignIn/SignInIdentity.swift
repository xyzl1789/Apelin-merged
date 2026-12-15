import ApelinAgent
import ApelinProtocol
import CryptoKit
import Foundation
import KWWKAI

/// 只使用服务端稳定身份或完全相同的授权凭据；昵称、邮箱展示名不作为去重依据。
enum SignInIdentity {
    private struct Identity: Equatable {
        let user: String
        let domain: String
        let tenant: String
    }

    static func matches(_ lhs: OAuthCredentials, _ rhs: OAuthCredentials, provider: AgentProvider) -> Bool {
        if let left = identity(lhs, provider: provider), let right = identity(rhs, provider: provider) {
            return left == right
        }
        // 其他服务商未提供可靠身份时，只拒绝完全相同的授权，不猜测不同令牌是否属于同一人。
        return (!lhs.refresh.isEmpty && lhs.refresh == rhs.refresh)
            || (!lhs.access.isEmpty && lhs.access == rhs.access)
    }

    /// 缓存只保存身份摘要。稳定服务端身份优先；没有身份时保守绑定当前授权，
    /// 令牌变化最多重问服务端，不能把另一个账号的今日结果沿用过来。
    static func cacheIdentity(_ credentials: OAuthCredentials, provider: AgentProvider) -> String {
        var parts: [String]
        if let identity = identity(credentials, provider: provider) {
            parts = [provider.rawValue, "identity", identity.user, identity.domain, identity.tenant]
        } else if !credentials.refresh.isEmpty {
            parts = [provider.rawValue, "refresh", credentials.refresh]
        } else {
            parts = [provider.rawValue, "access", credentials.access]
        }
        if provider == .trae {
            parts.append(TraeCNCheckInDeviceID.stored(in: credentials) ?? "")
        } else if provider == .raccoon {
            // 组织标识不能单独代表用户，同一授权换组织也必须重新查询。
            parts.append(text(credentials, RaccoonOAuth.officeIdentityExtra) ?? "")
        }
        let data = (try? JSONEncoder().encode(parts)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func identity(_ credentials: OAuthCredentials, provider: AgentProvider) -> Identity? {
        switch provider {
        case .workBuddy, .workBuddyAI:
            guard let uid = text(credentials, "uid"), let site = WorkBuddySite.site(id: provider.storeID) else { return nil }
            let headers = WorkBuddyOAuth.accountHeaders(credentials, site: site)
            return Identity(user: uid, domain: (headers["X-Domain"] ?? "").lowercased(), tenant: headers["X-Enterprise-Id"] ?? "")
        case .qoder, .qoderCN:
            guard let uid = text(credentials, "uid") else { return nil }
            return Identity(user: uid, domain: provider.storeID, tenant: "")
        case .trae, .traeIntl:
            guard let uid = text(credentials, TraeOAuth.userIDExtra) else { return nil }
            return Identity(user: uid, domain: provider.storeID, tenant: "")
        default:
            return nil
        }
    }

    private static func text(_ credentials: OAuthCredentials, _ key: String) -> String? {
        guard case let .string(value)? = credentials.extras[key] else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
