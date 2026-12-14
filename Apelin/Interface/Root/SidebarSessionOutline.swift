import UIKit

/// 选中侧栏行的透明外框。反色细边沿同一条路径绘制，在明暗相间的壁纸上也能分辨。
final class SidebarSessionOutline: UIView {
    private let ring = CAShapeLayer()
    private let keyline = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = .clear
        ring.fillColor = nil
        ring.lineWidth = 2
        keyline.fillColor = nil
        layer.addSublayer(keyline)
        layer.addSublayer(ring)
        reloadColors()
        NotificationCenter.default.addObserver(
            self, selector: #selector(backgroundChanged(_:)), name: ChatBackground.changed, object: nil
        )
    }

    @objc private dynamic func backgroundChanged(_: Notification) {
        reloadColors()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用 init(frame:)") }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 给分组的圆角裁剪和行分隔线留出空间。
        let rect = bounds.insetBy(dx: 8, dy: 4)
        let radius = min(14, min(rect.width, rect.height) / 2)
        let edge = radius > 0 ? CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil) : nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        keyline.frame = bounds
        keyline.path = edge
        keyline.lineWidth = ring.lineWidth + 2 * Hairline.length(for: self)
        ring.frame = bounds
        ring.path = edge
        CATransaction.commit()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if traitCollection.userInterfaceStyle != previous?.userInterfaceStyle { reloadColors() }
        if traitCollection.displayScale != previous?.displayScale { setNeedsLayout() }
    }

    @objc private dynamic func reloadColors() {
        let traits = traitCollection
        let base = UIColor.systemBackground.resolvedColor(with: traits)
        let tint: UIColor
        let opacity: CGFloat
        switch ChatBackground.current {
        case .image:
            tint = ChatBackgroundView.pictureTint() ?? base
            opacity = CGFloat(ChatBackground.opacity)
        case let .paper(paper):
            tint = ChatBackgroundView.base(paper, traits: traits)
            opacity = 1
        case .none:
            tint = base
            opacity = 1
        }
        func rgb(_ color: UIColor) -> (CGFloat, CGFloat, CGFloat) {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
            return (r, g, b)
        }
        // 先叠加图片的不透明度，再按相对亮度选择对比度更高的黑色或白色。
        let (r, g, b) = rgb(tint), (br, bg, bb) = rgb(base)
        func linear(_ channel: CGFloat, over ground: CGFloat) -> CGFloat {
            let c = channel * opacity + ground * (1 - opacity)
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(r, over: br) + 0.7152 * linear(g, over: bg) + 0.0722 * linear(b, over: bb)
        let darkInk = (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05)
        keyline.strokeColor = (darkInk ? UIColor.white : UIColor.black).withAlphaComponent(0.85).cgColor
        ring.strokeColor = (darkInk ? UIColor.black : UIColor.white).cgColor
    }
}
