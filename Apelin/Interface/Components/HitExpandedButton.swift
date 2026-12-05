import UIKit

/// 视觉尺寸不变，小图标按钮的点击区域至少为 44×44 点。
final class HitExpandedButton: UIButton {
    @objc dynamic var minimumHitSize = CGSize(width: 44, height: 44)

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard isEnabled, !isHidden, alpha > 0.01 else { return false }
        let dx = min(0, (bounds.width - minimumHitSize.width) / 2)
        let dy = min(0, (bounds.height - minimumHitSize.height) / 2)
        return bounds.insetBy(dx: dx, dy: dy).contains(point)
    }
}
