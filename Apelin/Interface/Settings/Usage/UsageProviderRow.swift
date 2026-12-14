import UIKit

/// 两个用量页共用。名称和数字各用一行，长域名和末尾的实例标记都能换行显示。
@MainActor
enum UsageProviderRow {
    static func make(name: String, count: Int, total: String, totalColor: UIColor) -> UIStackView {
        let title = UILabel()
        title.text = name
        title.font = .preferredFont(forTextStyle: .callout)
        title.textColor = .label
        title.lineBreakMode = .byCharWrapping

        let requests = UILabel()
        requests.text = String(localized: "\(count) 次请求")
        requests.font = .preferredFont(forTextStyle: .caption1)
        requests.textColor = .secondaryLabel
        requests.lineBreakMode = .byWordWrapping

        let amount = UILabel()
        amount.text = total
        amount.font = UIFontMetrics(forTextStyle: .callout).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        )
        amount.textColor = totalColor
        amount.lineBreakMode = .byCharWrapping
        amount.setContentHuggingPriority(.required, for: .horizontal)
        amount.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        for label in [title, requests, amount] {
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        requests.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let figures = UIStackView(arrangedSubviews: [requests, amount])
        figures.alignment = .firstBaseline
        figures.spacing = 8
        // 特大字号下给请求次数留出宽度，两个数字都能随内容向下扩展。
        amount.widthAnchor.constraint(lessThanOrEqualTo: figures.widthAnchor, multiplier: 0.6).isActive = true

        let row = UIStackView(arrangedSubviews: [title, figures])
        row.axis = .vertical
        row.spacing = 2
        row.isAccessibilityElement = true
        row.accessibilityLabel = name
        row.accessibilityValue = "\(requests.text ?? "")，\(total)"
        return row
    }
}
