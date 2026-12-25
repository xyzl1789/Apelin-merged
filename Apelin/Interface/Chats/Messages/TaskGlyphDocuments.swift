import UIKit

extension TaskGlyphCanvas {
    func page(_ kind: TaskGlyph.Page) {
        switch kind {
        case .list, .find:
            line([(1, 6), (1, 3), (6, 3), (7.5, 4.5), (14, 4.5), (14, 12), (1, 12), (1, 6)])
            if kind == .find { lens(); return }
            for i in 0 ..< 3 {
                let x = CGFloat(3 + 3 * i)
                let sheet = box(x, 6.5, 3.5, 5, radius: 0.6, fill: true)
                let shift = Double(i) * 0.1
                frames(sheet, "transform.translation.y", [0, -3, -3, 0, 0], shift: shift)
                frames(sheet, "opacity", [0, 0.75, 0.75, 0, 0], shift: shift)
            }
            let flap = line([(1, 12), (2, 6.5), (15, 6.5), (14, 12)])
            pivot(flap, 8, 12)
            frames(flap, "transform.scale.y", [1, 0.45, 0.45, 1, 1], [0, 0.15, 0.65, 0.9, 1])
        case .extract:
            box(2.5, 1.5, 11, 13)
            for side in [CGFloat(-1), 1] {
                let rail = line([(8 + side * 3.5, 2), (8 + side * 0.5, 10), (8 + side * 0.5, 14)], width: 1.4)
                rail.lineDashPattern = [1, 1.5]
                let closed = path([(8 + side * 0.5, 2), (8 + side * 0.5, 3), (8 + side * 0.5, 14)]).cgPath
                let open = path([(8 + side * 3.5, 2), (8 + side * 0.5, 10), (8 + side * 0.5, 14)]).cgPath
                let unzip = CAKeyframeAnimation(keyPath: "path")
                unzip.values = [closed, open, open, closed]
                unzip.duration = period
                unzip.repeatCount = .infinity
                unzip.keyTimes = [0, 0.55, 0.72, 1]
                unzip.beginTime = Double.ulpOfOne
                unzip.timeOffset = offset
                rail.add(unzip, forKey: "zip")
            }
            frames(box(6.5, 2, 3, 3.5, radius: 0.7, fill: true), "transform.translation.y", [0, 7, 7, 0], [0, 0.55, 0.72, 1], linear: true)
        case .copy:
            box(2, 1, 9, 10, alpha: 0.5)
            let copy = box(5, 5, 9, 10)
            frames(copy, "transform.translation.x", [-3, 0, 0, -3])
            frames(copy, "transform.translation.y", [-4, 0, 0, -4])
            draw(line([(7, 9), (12, 9)]), 0.18)
        default:
            let edge = line([(13.5, 5), (13.5, 14.5), (2.5, 14.5), (2.5, 1.5), (10, 1.5), (13.5, 5)])
            let fold = line([(10, 1.5), (10, 5), (13.5, 5)], width: 1.1)
            switch kind {
            case .create:
                pivot(edge, 2.5, 8)
                frames(edge, "transform.scale.x", [0.12, 1, 1, 0.12], [0, 0.35, 0.8, 1])
                frames(fold, "strokeEnd", [0, 0, 1, 1, 0, 0], [0, 0.35, 0.52, 0.66, 0.8, 1])
                for plus in [line([(5.5, 9.5), (10.5, 9.5)]), line([(8, 7), (8, 12)])] {
                    frames(plus, "opacity", [0, 0, 1, 1, 0, 0], [0, 0.38, 0.51, 0.7, 0.8, 1])
                }
            case .write, .edit:
                line([(5, 6), (8, 6)], alpha: 0.6)
                let edit = kind == .edit
                if edit {
                    let old = line([(5, 9), (11, 9)], alpha: 0.7)
                    frames(old, "strokeEnd", [1, 0, 0, 1], [0, 0.26, 0.85, 1])
                }
                pen(x: 5, y: edit ? 9 : 11, length: 6, start: edit ? 0.29 : 0.08)
            case .grep:
                line([(4.5, 6), (9, 6)], alpha: 0.4)
                line([(4.5, 9), (11, 9)], alpha: 0.4)
                lens()
            case .diff:
                line([(5, 7), (8, 7)])
                let removed = line([(9.5, 7), (11.5, 7)])
                frames(removed, "opacity", [1, 0.2, 0.2, 1])
                line([(5, 11), (8, 11)])
                line([(6.5, 9.5), (6.5, 12.5)])
                draw(line([(9.5, 11), (11.5, 11)]), 0.22)
            case .inspect:
                draw(line([(7, 7), (4.5, 9.5), (7, 12)]))
                draw(line([(9, 7), (11.5, 9.5), (9, 12)]), 0.18)
            case .read, .log:
                for i in 0 ..< 3 {
                    let y = CGFloat(6.5 + Double(i) * 2.65)
                    let row = line([(5, y), (i == 2 ? 9 : 11, y)])
                    if kind == .read { brighten(row, Double(i) * 0.21) }
                    else { draw(row, Double(i) * 0.19) }
                }
            default: break
            }
        }
    }

    func pen(x: CGFloat, y: CGFloat, length: CGFloat, start: Double) {
        let stroke = line([(x, y), (x + length, y)])
        let nib = line([(x, y), (x + 0.3, y - 1.4), (x + 3, y - 4.1), (x + 4, y - 3.1), (x + 1.4, y - 0.5), (x, y)], width: 0.95)
        let times = [0, start, 0.68, 0.8, 0.86, 1]
        let progress = [0.0, 0, 1, 1, 1, 0]
        frames(stroke, "strokeEnd", progress, times)
        frames(nib, "transform.translation.x", progress.map { $0 * Double(length) }, times)
        for part in [stroke, nib] { frames(part, "opacity", [0, 1, 1, 1, 0, 0], times) }
    }

    func lens() {
        let glass = UIBezierPath(ovalIn: CGRect(x: 2, y: 5, width: 6.5, height: 6.5))
        glass.move(to: CGPoint(x: 7.6, y: 10.6))
        glass.addLine(to: CGPoint(x: 11, y: 14))
        frames(shape(glass, width: 1.6), "transform.translation.x", [0, 3.8, 3.8, 0, 0])
    }

    func terminal() {
        box(1, 2.5, 14, 11, radius: 2.3)
        line([(3.5, 6), (5.6, 8), (3.5, 10)])
        let text = line([(7.5, 8), (10.5, 8)])
        let cursor = line([(8, 10.5), (10, 10.5)], width: 1.4)
        let typing = [0.0, 0, 0.5, 0.5, 1, 1, 0]
        frames(text, "strokeEnd", typing)
        frames(cursor, "transform.translation.x", typing.map { $0 * 2.4 })
        frames(cursor, "opacity", [1, 0.2, 1, 0.2, 1, 0.2, 1])
    }

    func parcel(_ kind: TaskGlyph.Parcel) {
        let out = kind == .remove || kind == .publish
        line([(2.5, 8), (2.5, 14), (13.5, 14), (13.5, 8)])
        line([(2.5, 8), (13.5, 8)], alpha: 0.5)
        for side in [CGFloat(-1), 1] {
            let x = 8 + side * 5.5
            let lid = line([(x, 8), (8, 8)])
            pivot(lid, x, 8)
            let angle = Double(side) * 1.8
            frames(lid, "transform.rotation.z", [0, angle, angle, 0, 0], [0, 0.19, 0.74, 0.93, 1])
        }
        if kind == .list {
            for i in 0 ..< 3 { brighten(circle(5 + 3 * CGFloat(i), 11, 0.9), 0.15 * Double(i)) }
            return
        }
        let cargo: CAShapeLayer
        switch kind {
        case .stash: cargo = box(5.5, 1.7, 5, 3.7, radius: 0.5)
        case .importSDK: cargo = line([(8, 1), (10.5, 3), (8, 5), (5.5, 3), (8, 1)])
        case .publish: cargo = shape(path([(4.5, 12), (8, 8), (11.5, 12), (8, 11), (4.5, 12)]), fill: true)
        default:
            let y: CGFloat = out ? 9 : 5
            let dy: CGFloat = out ? 1 : -1
            cargo = line([(5.5, y + dy * 2.5), (8, y), (10.5, y + dy * 2.5), (8, y), (8, y + dy * 4)])
        }
        frames(cargo, "transform.translation.y", [0, 0, out ? -7 : 7, out ? -7 : 7, 0], [0, 0.22, 0.65, 0.8, 1])
        frames(cargo, "opacity", [0, 1, 1, 0, 0], [0, 0.22, 0.65, 0.78, 1])
    }
}
