import ApelinCore
import ApelinProtocol
import Foundation

/// 两个统计入口统一从本机读取最新备注，备注不进入 worker 的凭据或请求。
enum UsageProviderPresentation {
    static var note: String {
        String(localized: "When adding multiple model providers with the same API address, give each a different note to distinguish their usage.")
    }

    static func summaries(_ records: [UsageRecord], includingCache: Bool = false) -> [UsageProviderSummary] {
        summaries(records.map { UsageRollup(record: $0) }, includingCache: includingCache)
    }

    static func summaries(_ rollups: [UsageRollup], includingCache: Bool = false) -> [UsageProviderSummary] {
        var titles: [String: String] = [:]
        for identity in Set(rollups.compactMap(\.record.providerIdentity)) {
            if let provider = AgentProvider(rawValue: identity.accountID) {
                // 统计里只有兼容类显示备注；账号登录类只显示自己的名字。
                if provider.kind == .openAICompatible {
                    if let note = Preferences.ProviderNotes.note(for: provider, storeID: identity.accountID),
                       !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        titles[identity.accountID] = note
                    }
                } else {
                    titles[identity.accountID] = provider.displayName
                }
            }
            // 自定义端点无备注时交给共享汇总显示域名，不显示通用协议名称。
        }
        return UsageProviderSummary.summarize(
            rollups,
            titles: titles,
            unknown: String(localized: "未知供应商"),
            includingCache: includingCache,
        )
    }
}
