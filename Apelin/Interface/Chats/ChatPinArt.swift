import UIKit

/// 顶栏专用，浅色空心帽表示可固定，实心蓝紫帽表示已固定。针尖朝左下。
@MainActor enum ChatPinArt {
    static func image(pinned: Bool, dark: Bool) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24))
        return renderer.image { output in
            let context = output.cgContext
            context.translateBy(x: 11.4, y: 12.2)
            context.rotate(by: .pi / 6)

            func color(_ hex: Int) -> UIColor {
                UIColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                        blue: CGFloat(hex & 255) / 255, alpha: 1)
            }
            let edge = color(dark ? 0xA8BEFF : 0x444CCA)
            let glass = pinned
                ? [color(dark ? 0x91EDFF : 0x61DFFF), color(dark ? 0x588CFF : 0x3274FF), color(dark ? 0x9465FF : 0x6936DC)]
                : [edge.withAlphaComponent(0.25), edge.withAlphaComponent(0.05), edge.withAlphaComponent(0.18)]
            let metal = [color(0x687991), color(0xF4FAFF), color(0x8A9CB6)]
            func finish(_ path: UIBezierPath, colors: [UIColor], outline: UIColor, width: CGFloat) {
                let rect = path.bounds
                context.saveGState()
                path.addClip()
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                             colors: colors.map(\.cgColor) as CFArray, locations: nil) {
                    context.drawLinearGradient(gradient, start: CGPoint(x: rect.minX, y: rect.midY),
                                               end: CGPoint(x: rect.maxX, y: rect.midY), options: [])
                }
                context.restoreGState()
                outline.setStroke()
                path.lineWidth = width
                path.lineJoinStyle = .round
                path.stroke()
            }

            let needle = UIBezierPath()
            needle.move(to: CGPoint(x: -0.95, y: 1))
            needle.addLine(to: CGPoint(x: -0.6, y: 8.5))
            needle.addLine(to: CGPoint(x: 0, y: 10.7))
            needle.addLine(to: CGPoint(x: 0.6, y: 8.5))
            needle.addLine(to: CGPoint(x: 0.95, y: 1))
            needle.close()
            finish(needle, colors: metal, outline: color(dark ? 0xC5D3E7 : 0x536481), width: 0.55)

            // 帽沿向两侧展开，留出窄腰和独立的金属针身。
            let skirt = UIBezierPath()
            skirt.move(to: CGPoint(x: -3.1, y: -6.1))
            skirt.addLine(to: CGPoint(x: -3.45, y: -2.5))
            skirt.addCurve(to: CGPoint(x: -6.85, y: 1.6), controlPoint1: CGPoint(x: -3.6, y: -1), controlPoint2: CGPoint(x: -6.85, y: -1))
            skirt.addQuadCurve(to: CGPoint(x: -5.85, y: 2.6), controlPoint: CGPoint(x: -6.85, y: 2.6))
            skirt.addLine(to: CGPoint(x: 5.85, y: 2.6))
            skirt.addQuadCurve(to: CGPoint(x: 6.85, y: 1.6), controlPoint: CGPoint(x: 6.85, y: 2.6))
            skirt.addCurve(to: CGPoint(x: 3.45, y: -2.5), controlPoint1: CGPoint(x: 6.85, y: -1), controlPoint2: CGPoint(x: 3.6, y: -1))
            skirt.addLine(to: CGPoint(x: 3.1, y: -6.1))
            skirt.close()
            let cap = UIBezierPath(roundedRect: CGRect(x: -5.35, y: -9.6, width: 10.7, height: 3.9), cornerRadius: 1.85)
            if pinned {
                context.saveGState()
                context.setShadow(offset: CGSize(width: 0, height: 1), blur: 1.5, color: color(0x24236F).withAlphaComponent(0.32).cgColor)
                edge.setFill()
                skirt.fill()
                cap.fill()
                context.restoreGState()
            }
            let rim: CGFloat = pinned ? 0.6 : 1.2
            finish(skirt, colors: glass, outline: edge, width: rim)
            finish(cap, colors: glass, outline: edge, width: rim)
            let glint = UIBezierPath()
            glint.move(to: CGPoint(x: -3.35, y: -8.4))
            glint.addLine(to: CGPoint(x: 0.7, y: -8.4))
            glint.move(to: CGPoint(x: -1.85, y: -4.25))
            glint.addQuadCurve(to: CGPoint(x: -3.75, y: 0.1), controlPoint: CGPoint(x: -1.85, y: -1.1))
            glint.lineCapStyle = .round
            glint.lineWidth = 0.95
            UIColor.white.withAlphaComponent(pinned ? 0.83 : 0.46).setStroke()
            glint.stroke()
        }.withRenderingMode(.alwaysOriginal)
    }
}
