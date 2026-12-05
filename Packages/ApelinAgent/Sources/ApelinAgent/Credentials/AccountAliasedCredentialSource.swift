import Foundation
import KWWKAI

/// 把一个附加账号映射为 kwwk 认识的服务商 ID；凭据仍由原账号的管理器实时提供。
struct AccountAliasedCredentialSource: OAuthCredentialSource {
    let manager: OAuthManager
    let alias: String
    let target: String

    func providerIds() async -> [String] {
        [alias]
    }

    func credentials(for providerId: String) async throws -> OAuthCredentials? {
        guard providerId == alias else { return nil }
        return try await manager.credentials(for: target)
    }

    /// 拒绝回调也映射回原账号，让宿主续期、退出和重新登录的代次检查继续生效。
    func credentialsAfterRejection(of access: String, for providerId: String) async throws -> OAuthCredentials? {
        guard providerId == alias else { return nil }
        _ = try await manager.reportRejected(access, for: target)
        return try await manager.credentials(for: target)
    }
}
