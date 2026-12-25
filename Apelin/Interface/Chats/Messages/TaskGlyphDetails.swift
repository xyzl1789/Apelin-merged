import UIKit

extension TaskGlyphCanvas {
    /// 对于小尺寸下必须保留原符号的工具，指示带固定在底部，不遮挡主体。
    func mark(_ kind: TaskGlyph.Mark) {
        switch kind {
        case .scan:
            line([(2, 15), (14, 15)], width: 1, alpha: 0.28)
            frames(line([(2, 15), (6, 15)], width: 1.8), "transform.translation.x", [0, 8, 0])
        case .steps, .dots, .signal:
            for i in 0 ..< 3 {
                let x = CGFloat(4 + 4 * i)
                let shift = Double(i) * 0.18
                if kind == .steps { brighten(line([(x - 1, 15), (x + 1, 15)], width: 1.6), shift) }
                else if kind == .dots { brighten(circle(x, 15, 1.1), shift) }
                else { brighten(line([(x, 16.5), (x, 15.5 - CGFloat(i))], width: 1.8), shift) }
            }
        case .alert: brighten(line([(4, 15), (12, 15)], width: 1.9))
        case .tick: draw(line([(5, 15), (7.5, 17), (11, 13.5)], width: 1.5))
        case .add:
            draw(line([(5.5, 15), (10.5, 15)]))
            draw(line([(8, 13), (8, 17)]), 0.12)
        case .erase:
            let bar = line([(2.5, 15), (13.5, 15)], width: 1.7)
            frames(bar, "strokeEnd", [1, 1, 0, 0, 1])
            frames(bar, "opacity", [1, 1, 1, 0, 1])
        case .save, .lift:
            let save = kind == .save
            line([(3, 16.8), (13, 16.8)], alpha: 0.48)
            let payload = line([(6, save ? 13 : 15), (10, save ? 13 : 15)], width: 1.7)
            travel(payload, dy: save ? 2.5 : -2.5)
        case .pencil, .cursor:
            draw(line([(3, 15), (11, 15)]))
            let nib = kind == .cursor ? line([(4, 13.5), (4, 16.5)]) : line([(3, 15), (5, 13)], width: 1.8)
            frames(nib, "transform.translation.x", [0, 8, 8, 0, 0], [0, 0.42, 0.65, 0.86, 1])
            frames(nib, "opacity", [1, 1, 0, 0, 1], [0, 0.55, 0.65, 0.86, 1])
        case .shutter, .expand, .join:
            for side in [CGFloat(-1), 1] {
                let x = 8 + side * 5.8
                let part = line([(x, 15), (x - side * 2.5, 15)], width: 1.65)
                let dx = -Double(side) * 3.3
                switch kind {
                case .shutter: frames(part, "transform.translation.x", [0, dx, 0, 0], [0, 0.12, 0.24, 1])
                case .expand: frames(part, "transform.translation.x", [dx, 0, 0, dx])
                default: frames(part, "transform.translation.x", [0, dx, dx, 0])
                }
            }
        case .tap, .stamp:
            let tip = kind == .tap ? circle(8, 15, 1.25) : box(5.5, 13.5, 5, 2, radius: 0.5, fill: true)
            frames(tip, "transform.translation.y", [-0.8, 0.8, -0.8, -0.8])
            brighten(line([(4, 17), (12, 17)], width: 1), 0.18)
        case .pulse:
            let signal: [XY] = [(1.5, 15), (5, 15), (7, 13), (9, 17), (11, 15), (14.5, 15)]
            line(signal, width: 1, alpha: 0.3)
            draw(line(signal))
        case .sync:
            line([(3, 15), (13, 15)], alpha: 0.5)
            frames(circle(4, 15, 1.45), "transform.translation.x", [0, 8, 8, 0, 0])
        case .cancel:
            draw(line([(6, 13), (10, 17)]))
            draw(line([(10, 13), (6, 17)]), 0.1)
        case .tree:
            for x in [CGFloat(4), 12] {
                draw(line([(8, 13), (8, 14.5), (x, 14.5), (x, 16.5)]), x < 8 ? 0 : 0.16)
            }
        case .layers:
            brighten(line([(3, 13), (8, 15), (13, 13)]))
            brighten(line([(3, 15), (8, 17), (13, 15)]), 0.24)
        case .book:
            draw(line([(2, 14), (5, 14), (8, 16)]))
            draw(line([(8, 16), (11, 14), (14, 14)]), 0.25)
        case .delta:
            brighten(line([(2, 15), (6, 15)]))
            brighten(line([(10, 15), (14, 15)]), 0.34)
            brighten(line([(12, 13), (12, 17)]), 0.34)
        case .settings:
            for i in 0 ..< 2 {
                let y = CGFloat(14 + i * 2)
                line([(3, y), (13, y)], width: 0.85, alpha: 0.48)
                brighten(circle(i == 0 ? 6 : 10, y, 1.25), 0.32 * Double(i))
            }
        case .function:
            draw(line([(5, 13), (3, 15), (5, 17)]))
            draw(line([(11, 13), (13, 15), (11, 17)]), 0.12)
            brighten(circle(8, 15, 1), 0.24)
        case .tag:
            line([(2, 15), (14, 15)], alpha: 0.4)
            pivotAndStamp(circle(8, 15, 1.8), at: 8)
        case .verify:
            draw(line([(2, 15), (4, 17), (7, 13.5)]))
            draw(line([(8, 15), (10, 17), (13, 13.5)]), 0.18)
        case .blocks, .shelf, .tools, .index:
            for i in 0 ..< 3 {
                let x = CGFloat(4 + i * 4)
                let shift = Double(i) * 0.17
                switch kind {
                case .blocks: brighten(box(x - 1.5, 14, 3, 2.5, radius: 0.5, fill: true), shift)
                case .shelf: brighten(line([(x, 16.5), (x, i == 1 ? 13 : 14)], width: 2), shift)
                case .tools: draw(line([(x - 1, 16.5), (x + 1, 13.5)], width: 1.6), shift)
                default: brighten(line([(x - 1, 14), (x + 1, 14), (x, 16.5)]), shift)
                }
            }
        case .pipeline:
            line([(3, 15), (13, 15)], alpha: 0.38)
            for x in [CGFloat(3), 8, 13] { circle(x, 15, 1.35, alpha: 0.45) }
            travel(circle(3, 15, 1.6), dx: 10)
        case .test:
            draw(line([(2, 15), (5, 15), (7, 13), (9, 17), (13, 13)]))
        case .bookmark, .unpin:
            let ribbon = shape(path([(6, 13), (10, 13), (10, 17), (8, 15.5), (6, 17)]), fill: true)
            pivot(ribbon, 8, 13)
            frames(ribbon, "transform.scale.y", kind == .bookmark ? [0.05, 1, 1, 0.05] : [1, 0.05, 0.05, 1])
        case .secure, .revoke:
            let latch = line([(6.5, 15), (6.5, 13), (9.5, 13), (9.5, 15)])
            box(5.5, 15, 5, 2, radius: 0.6, fill: true)
            frames(latch, "transform.translation.x", kind == .secure ? [-2, 0, 0, -2] : [0, -2, -2, 0])
        case .discard:
            travel(box(6, 13, 4, 2, radius: 0.5, fill: true), dy: 3)
            line([(4, 15), (4, 17), (12, 17), (12, 15)])
        case .sweep:
            let dust = line([(3, 16), (13, 16)])
            frames(dust, "strokeStart", [0, 1, 1, 0])
            frames(line([(3, 16), (5, 13)]), "transform.translation.x", [0, 10, 10, 0])
        case .signature:
            draw(line([(2, 16), (5, 13), (5, 16), (8, 14), (9, 16), (14, 15)]))
        }
    }

    private func pivotAndStamp(_ node: CAShapeLayer, at x: CGFloat) {
        pivot(node, x, 15)
        frames(node, "transform.scale", [0.1, 1.15, 1, 1, 0.1])
    }

    func grid(_ kind: TaskGlyph.Grid) {
        switch kind {
        case .tasks, .check, .plan:
            for i in 0 ..< 3 {
                let y = CGFloat(3 + i * 5)
                let shift = Double(i) * 0.18
                let item = line([(7, y), (14, y)], alpha: 0.78)
                if kind == .check { draw(line([(1.5, y), (3, y + 1), (5, y - 1.5)]), shift) }
                else {
                    circle(3, y, 1.2)
                    if kind == .tasks { brighten(item, shift) } else { draw(item, shift) }
                }
            }
        case .catalog, .parallel:
            for i in 0 ..< 3 {
                let y = CGFloat(3 + 4 * i)
                let row = box(2, y, 12, 2.4, radius: 1.2, fill: true)
                if kind == .catalog { brighten(row, 0.2 * Double(i)) }
                else {
                    pivot(row, 2, y)
                    frames(row, "transform.scale.x", [0.25, 1, 0.25], shift: 0.19 * Double(i))
                }
            }
        case .projects, .templates, .add:
            for i in 0 ..< 4 {
                let x = CGFloat(2 + i % 2 * 7)
                let y = CGFloat(2 + i / 2 * 7)
                if i == 3 && kind == .add {
                    draw(line([(9, 11.5), (14, 11.5)]))
                    draw(line([(11.5, 9), (11.5, 14)]), 0.12)
                } else {
                    let tile = box(x, y, 5, 5, radius: 1, fill: kind == .projects)
                    if kind != .add { brighten(tile, 0.17 * Double(i)) }
                }
            }
        }
    }

    func chat(_ kind: TaskGlyph.Chat) {
        let border = path([(3.5, 2.5), (12.5, 2.5)])
        border.addQuadCurve(to: CGPoint(x: 15, y: 5), controlPoint: CGPoint(x: 15, y: 2.5))
        border.addLine(to: CGPoint(x: 15, y: 9.5))
        border.addQuadCurve(to: CGPoint(x: 12.5, y: 12), controlPoint: CGPoint(x: 15, y: 12))
        let tail: [XY] = [(6.5, 12), (3, 14.5), (3, 12)]
        for p in tail { border.addLine(to: CGPoint(x: p.0, y: p.1)) }
        border.addQuadCurve(to: CGPoint(x: 1, y: 9.5), controlPoint: CGPoint(x: 1, y: 12))
        border.addLine(to: CGPoint(x: 1, y: 5))
        border.addQuadCurve(to: CGPoint(x: 3.5, y: 2.5), controlPoint: CGPoint(x: 1, y: 2.5))
        let bubble = shape(border)
        switch kind {
        case .ask:
            let question = UIBezierPath()
            question.move(to: CGPoint(x: 6.2, y: 6))
            question.addCurve(to: CGPoint(x: 8, y: 8.2), controlPoint1: CGPoint(x: 6.2, y: 2), controlPoint2: CGPoint(x: 13, y: 5.5))
            shape(question)
            brighten(circle(8, 10, 0.8))
        case .issue, .create:
            if kind == .create { draw(bubble) }
            draw(line([(5, 7), (11, 7)]), 0.14)
            draw(line([(8, 4.5), (8, 9.5)]), 0.25)
        case .send, .report:
            if kind == .report {
                line([(5, 5), (5, 7)])
                circle(5, 9.5, 0.75)
            }
            let arrow = line([(3, 7), (7, 7), (5, 5), (7, 7), (5, 9)])
            if kind == .report { arrow.position.x += 3 }
            travel(arrow, dx: kind == .report ? 3 : 6)
        case .edit: pen(x: 4, y: 9, length: 5, start: 0.15)
        case .comment, .open:
            for i in 0 ..< 3 {
                let dot = circle(CGFloat(4 + i * 4), 7.5, 1.15)
                if kind == .open { brighten(dot, Double(i) * 0.2) }
                else { frames(dot, "transform.translation.y", [0, -1.8, 0, 0, 0], shift: 0.14 * Double(i)) }
            }
        case .reply, .read, .list:
            for i in 0 ..< 2 {
                let y = CGFloat(5.8 + 3 * Double(i))
                if kind == .list { circle(4, y, 0.8) }
                let row = line([(kind == .list ? 6 : 4, y), (i == 0 ? 12 : 10, y)])
                if kind == .reply { draw(row, Double(i) * 0.23) }
                else { brighten(row, Double(i) * 0.3) }
            }
        }
    }
}
