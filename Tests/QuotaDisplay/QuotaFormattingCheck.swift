import ApelinProtocol
import Foundation

/// 只用合成额度，避免为了展示回归读取真实账号。
@main
enum QuotaFormattingCheck {
    static func main() {
        let balance = AgentQuotaBalance(id: "codex-monthly-usage", unitLabel: "积分", used: Decimal(string: "19.75"), isUnlimited: true)
        let used = QuotaFormatting.balanceAmountText(balance, amount: balance.used, ignoringUnlimited: true)
        precondition(used.contains("19.75"), "无限套餐的已用数字不能被不限额替代")
        let primary = QuotaFormatting.balanceAmountText(balance, amount: nil)
        precondition(primary != used, "不限额状态与实际已用数字必须分开")
        let missing = QuotaFormatting.balanceAmountText(balance, amount: nil, ignoringUnlimited: true)
        precondition(!missing.contains("0"), "缺少数据不能显示为零")
        let workspace = AgentQuotaBalance(id: "codex-credits", unitLabel: "积分", remaining: 42)
        let amount = QuotaFormatting.balanceAmountText(workspace, amount: workspace.remaining)
        precondition(!amount.contains("$"), "工作区积分不能显示为美元")
        let snapshot = AgentQuotaSnapshot(poolID: "oauth:codex", provider: .openAICodex, kind: .balance, source: .activeAPI, status: .available,
            balances: [AgentQuotaBalance(id: "codex-spend-control", unitLabel: "积分", total: 1000)])
        precondition(QuotaFormatting.summaryText(for: snapshot) == nil, "未知剩余时月度总上限不能出现在余额摘要")
        print("通过：无限套餐实际用量、缺失数值和工作区积分单位")
    }
}
