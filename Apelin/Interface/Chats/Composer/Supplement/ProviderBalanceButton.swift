import ApelinProtocol
import UIKit

/// 输入框上下文圆环旁的余额徽章：保留柔和的圆角胶囊底，货币显示数字，
/// tokens紧凑显示，其他原始额度及窗口百分比保留单位标记，过期数字用橙色。
/// 当前连接不支持查询或还没查到时显示灰色「--」；刷新失败保留缓存，
/// 只有不在线布局时才隐藏。
final class ProviderBalanceButton: UIControl {
    /// 与上下文圆环同高，宽度按金额撑开。
    static let height: CGFloat = 24
    /// 数字两侧的内边距。
    private static let padding: CGFloat = 8

    private let background = UIView()
    private let label = UILabel()
    private(set) var balance: ProviderBalance?
    var tapAction: () -> Void = {}

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false

        background.isUserInteractionEnabled = false
        background.backgroundColor = UIColor.tertiarySystemFill
        background.layer.cornerRadius = Self.height / 2
        background.layer.cornerCurve = .continuous
        addSubview(background)

        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        label.textAlignment = .center
        label.textColor = .secondaryLabel
        label.isUserInteractionEnabled = false
        addSubview(label)

        addTarget(self, action: #selector(tapped), for: .primaryActionTriggered)
        addTarget(self, action: #selector(tapped), for: .touchUpInside)

        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = String(localized: "Provider Balances")
        accessibilityHint = String(localized: "Opens the provider balances.")
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: Self.minimumWidth, height: Self.height)
    }

    /// 一个数字位的最小宽度，与上下文圆环的视觉重量相近。
    static var minimumWidth: CGFloat { 30 }

    @objc private dynamic var figure = "--"

    func preferredWidth() -> CGFloat {
        let size = (figure as NSString).size(withAttributes: [.font: label.font as Any])
        return max(Self.minimumWidth, ceil(size.width) + Self.padding * 2)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        clipsToBounds = true
        background.frame = bounds.insetBy(dx: min(2, bounds.width / 2), dy: 0)
        let textWidth = preferredWidth() - Self.padding * 2
        let inset = min(Self.padding, max(0, (bounds.width - textWidth) / 2))
        label.frame = bounds.insetBy(dx: inset, dy: 0)
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.75
        // 极窄时提供可点的占位，避免截掉单位或负号造成误读。
        let display = textWidth * label.minimumScaleFactor <= label.bounds.width ? figure : "•••"
        if label.text != display { label.text = display }
    }

    func set(_ balance: ProviderBalance?) {
        self.balance = balance
        // 常显：只要控件在布局里就显示，查询不到时显示灰色的「--」，
        // 不再整块消失。
        isHidden = false
        figure = balance.map(Self.amountText) ?? "--"
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        guard let balance else {
            tintColor = .tertiaryLabel
            label.textColor = .tertiaryLabel
            accessibilityValue = String(localized: "Balance unavailable")
            return
        }
        let color: UIColor = balance.stale ? .systemOrange : .secondaryLabel
        label.textColor = color
        tintColor = color
        accessibilityValue = Self.spoken(balance)
    }

    /// 只缩写胶囊中的金额、积分，详情与辅助朗读保留原数值。
    static func amountText(_ balance: ProviderBalance) -> String {
        if balance.currency == "tokens" { return shortTokens(balance.amount) }
        if balance.currency == "%" { return balance.displayedAmount + "%" }
        let credit = isCreditUnit(balance.currency)
        guard credit || balance.isMonetary else { return balance.displayedAmount + " " + balance.currency }
        guard let value = QuotaDecimalCoding.parse(balance.amount) else { return balance.amount }
        let magnitude = abs(value)
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        if language.hasPrefix("zh") {
            let traditional = language.hasPrefix("zh-Hant")
            if magnitude >= 99_999_950 {
                return twoDecimalAmount(value / 100_000_000) + (traditional ? "億" : "亿")
            }
            if magnitude >= 10_000 {
                return twoDecimalAmount(value / 10_000) + (traditional ? "萬" : "万")
            }
        } else if magnitude >= 10_000 {
            if magnitude >= 1_000_000_000 { return twoDecimalAmount(value / 1_000_000_000) + "B" }
            if magnitude >= 1_000_000 { return twoDecimalAmount(value / 1_000_000) + "M" }
            return twoDecimalAmount(value / 1_000) + "K"
        }
        return twoDecimalAmount(value)
    }

    /// WorkBuddy、Trae、Qoder 等积分类余额的单位写法。
    private static func isCreditUnit(_ unit: String) -> Bool {
        let normalized = unit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.contains("积分") || ["point", "points", "credit", "credits", "pts"].contains(normalized)
    }

    private static func twoDecimalAmount(_ value: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        formatter.roundingMode = .halfUp
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? QuotaDecimalCoding.encode(value)
    }

    /// 把 token 数压成紧凑显示：1034 → 1.0K，80852458 → 80.9M，
    /// 12.3M → 12.3M，负值或非数字照原样返回，不让徽章画出假数字。
    private static func shortTokens(_ text: String) -> String {
        guard let value = Double(text), value.isFinite else { return text }
        let sign = value < 0 ? "-" : ""
        let magnitude = abs(value)
        let units: [(Double, String)] = [(1e9, "B"), (1e6, "M"), (1e3, "K")]
        for (scale, suffix) in units where magnitude >= scale {
            let scaled = magnitude / scale
            // 小于 100 留一位小数（80.9M、12.3M），再大就不拖小数（100M）。
            let digits = scaled < 100 ? 1 : 0
            return "\(sign)\(String(format: "%.\(digits)f", scaled))\(suffix)"
        }
        return "\(sign)\(Int(magnitude))"
    }

    private static func spoken(_ balance: ProviderBalance) -> String {
        let figure = balance.displayedAmount
        let value = balance.isMonetary ? figure : "\(figure) \(balance.currency)"
        return balance.stale ? "\(value)，\(balance.problem ?? String(localized: "Balance unavailable"))" : value
    }

    @objc private func tapped() {
        guard !isHidden, !isTrackingTap else { return }
        isTrackingTap = true
        DispatchQueue.main.async { [weak self] in self?.isTrackingTap = false }
        tapAction()
    }

    private var isTrackingTap = false

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.4 : 1 }
    }

    override func accessibilityActivate() -> Bool {
        guard !isHidden else { return false }
        tapAction()
        return true
    }
}
