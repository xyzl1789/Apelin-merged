import UIKit

/// 按视图所在窗口的像素密度计算细线，不假定所有窗口等同于主屏幕。
enum Hairline {
    static var standard: CGFloat { 1 / scale(from: UITraitCollection.current.displayScale) }

    static func length(for view: UIView) -> CGFloat { 1 / scale(from: view.traitCollection.displayScale) }

    private static func scale(from candidate: CGFloat) -> CGFloat {
        if candidate > 0 { return candidate }
        let current = UITraitCollection.current.displayScale
        return current > 0 ? current : 2
    }
}
