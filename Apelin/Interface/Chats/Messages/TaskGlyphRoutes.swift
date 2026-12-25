import UIKit

extension TaskGlyphCanvas {
    func branch(_ kind: TaskGlyph.Branch) {
        let trunk = line([(4, 14), (4, 2)], alpha: 0.66)
        circle(4, 13, 1.75)
        let branchPath: [XY] = [(4, 11), (4, 10), (11.5, 7), (11.5, 3)]
        switch kind {
        case .push, .pull:
            let up = kind == .push
            circle(4, 2.5, 1.7, ring: true)
            travel(circle(4, up ? 12 : 3, 1.9), dy: up ? -9 : 9)
            let end: CGFloat = up ? 3 : 13
            let sign: CGFloat = up ? 1 : -1
            draw(line([(11, 16 - end), (11, end), (8.5, end + 2.5 * sign), (11, end), (13.5, end + 2.5 * sign)]))
        case .merge, .request, .abort:
            let route: [XY] = [(11.5, 13), (11.5, 10), (4, 6), (4, 3)]
            circle(11.5, 13, 1.7, ring: true)
            line(route, alpha: 0.28)
            let abort = kind == .abort
            let joined = line(abort ? Array(route.reversed()) : route, width: 1.7)
            draw(joined)
            if kind == .request {
                draw(line([(8, 3), (12, 3), (10.5, 1.5), (12, 3), (10.5, 4.5)]), 0.2)
            } else if abort {
                brighten(line([(9, 2), (13, 6), (11, 4), (13, 2), (9, 6)]), 0.3)
            } else { brighten(circle(4, 3, 2), 0.4) }
        case .commit, .start, .log, .squash:
            if kind == .start { draw(trunk) }
            for i in 0 ..< 3 {
                let y = CGFloat(3 + 4 * i)
                let node = circle(4, y, 1.6)
                switch kind {
                case .log:
                    let shift = 0.2 * Double(i)
                    brighten(node, shift)
                    brighten(line([(8, y), (i == 0 ? 14 : 12, y)]), shift)
                case .squash:
                    frames(node, "transform.translation.y", [0, 7 - Double(y), 7 - Double(y), 0])
                case .start:
                    frames(node, "opacity", [0, 1, 1, 0, 0], shift: Double(2 - i) * 0.1)
                default:
                    if i == 0 {
                        pivot(node, 4, y)
                        frames(node, "transform.scale", [0.01, 1.22, 1, 1, 0.01])
                    }
                }
            }
            if kind == .commit || kind == .start {
                let y: CGFloat = kind == .commit ? 4 : 9
                draw(line([(8, y), (14, y)]))
                draw(line([(11, y - 3), (11, y + 3)]), 0.08)
            } else if kind == .squash {
                line([(8, 3), (11, 6), (14, 3)])
                line([(8, 11), (11, 8), (14, 11)])
            }
        case .checkout:
            line([(12, 2), (12, 14)], alpha: 0.6)
            circle(12, 3, 1.8)
            let arrow = line([(5, 8), (9.5, 8), (7.5, 6), (9.5, 8), (7.5, 10)])
            frames(arrow, "transform.translation.x", [0, 2, 2, 0, 0])
            brighten(circle(12, 13, 1.8), 0.35)
        case .status, .list, .fork, .delete, .rename, .clone:
            circle(4, 2.5, 1.7, ring: true)
            let arm = line(branchPath)
            let head = circle(11.5, 3, 1.7, ring: true)
            switch kind {
            case .fork, .clone:
                draw(arm)
                frames(head, "opacity", [0, 0, 1, 1, 0, 0], [0, 0.35, 0.44, 0.58, 0.68, 1])
                if kind == .clone { draw(line([(8.5, 10), (8.5, 13), (13, 13)]), 0.15) }
            case .delete:
                frames(arm, "strokeEnd", [1, 0, 0, 1])
                frames(head, "opacity", [1, 0, 0, 0, 1])
                draw(line([(9, 11), (14, 11)]), 0.25)
            case .rename:
                draw(line([(8, 13), (10, 12.7), (14, 8.7)]))
            case .list:
                brighten(arm)
                brighten(head, 0.25)
                brighten(trunk, 0.5)
            default:
                brighten(head)
                brighten(circle(4, 8, 1.8), 0.32)
            }
        }
    }

    func flow(_ kind: TaskGlyph.Flow) {
        switch kind {
        case .stage, .unstage, .fetch:
            let up = kind == .unstage
            line([(1.5, 10), (1.5, 14), (14.5, 14), (14.5, 10)])
            if kind == .fetch {
                let cloud = UIBezierPath()
                cloud.move(to: CGPoint(x: 5, y: 7))
                cloud.addCurve(to: CGPoint(x: 6, y: 3.5), controlPoint1: CGPoint(x: 0, y: 7), controlPoint2: CGPoint(x: 1, y: 2))
                cloud.addCurve(to: CGPoint(x: 11, y: 7), controlPoint1: CGPoint(x: 10, y: -2), controlPoint2: CGPoint(x: 18, y: 6))
                shape(cloud)
            }
            let y: CGFloat = up ? 7 : (kind == .fetch ? 8 : 5)
            let s: CGFloat = up ? 1 : -1
            let transfer = line([(8, y + s * 4), (8, y), (5.5, y + s * 2.5), (8, y), (10.5, y + s * 2.5)])
            travel(transfer, dy: up ? -5 : (kind == .fetch ? 4 : 7))
        case .restore:
            line([(2, 6), (6, 2), (2, 6), (6, 10)])
            let curve = path([(5, 13), (10, 13)])
            curve.addCurve(to: CGPoint(x: 10, y: 6), controlPoint1: CGPoint(x: 15, y: 13), controlPoint2: CGPoint(x: 15, y: 6))
            curve.addLine(to: CGPoint(x: 2, y: 6))
            draw(shape(curve))
        case .compress:
            for side in [CGFloat(-1), 1] {
                let y = 8 + side * 5.5
                let arrow = line([(3, y), (8, y - side * 2.5), (13, y)])
                frames(arrow, "transform.translation.y", [0, -Double(side) * 2.2, -Double(side) * 2.2, 0])
            }
            brighten(line([(3, 8), (13, 8)], width: 1.6), 0.28)
        case .compile, .decode:
            box(5, 4, 6, 8, radius: 1.2)
            for i in 0 ..< 3 {
                let y = CGFloat(5 + i * 3)
                let inward = kind == .compile
                travel(circle(inward ? 1.5 : 7, y, 1), dx: inward ? 5.5 : 7, shift: Double(i) * 0.15)
                line([(inward ? 11 : 2, y), (inward ? 14 : 5, y)])
            }
        case .connect, .disconnect:
            for side in [CGFloat(-1), 1] {
                let rect = box(5 + side * 4.2, 5.5, 6, 5, radius: 2.4)
                let dx = -2.15 * Double(side)
                frames(rect, "transform.translation.x", kind == .connect ? [0, dx, dx, 0] : [dx, 0, 0, dx])
            }
            if kind == .disconnect { draw(line([(6.5, 12.5), (9.5, 3.5)])) }
        case .trace, .references:
            box(6, 1.5, 4, 3.5, radius: 0.8)
            for side in [CGFloat(-1), 1] {
                let x = 8 + side * 4.5
                box(x - 2, 11, 4, 3.5, radius: 0.8)
                let route: [XY] = [(8, 5), (8, 8), (x, 8), (x, 11)]
                draw(line(kind == .trace ? route : Array(route.reversed())), side < 0 ? 0 : 0.24)
            }
        }
    }

    func globe(_ kind: TaskGlyph.Globe) {
        circle(8, 8, 6.1, ring: true)
        shape(UIBezierPath(ovalIn: CGRect(x: 5.25, y: 2, width: 5.5, height: 12)), width: 1, alpha: 0.52)
        line([(2, 8), (14, 8)], width: 1, alpha: 0.52)
        let arc = path([(1.2, 11)])
        arc.addCurve(to: CGPoint(x: 14.8, y: 5), controlPoint1: CGPoint(x: 3, y: 15), controlPoint2: CGPoint(x: 14, y: 10))
        if kind == .reset { arc.apply(CGAffineTransform(translationX: 16, y: 0).scaledBy(x: -1, y: 1)) }
        shape(arc, alpha: 0.45)
        let packet = circle(8, 8, 1.25)
        let route = CAKeyframeAnimation(keyPath: "position")
        route.path = arc.cgPath
        route.calculationMode = .paced
        route.duration = period
        route.repeatCount = .infinity
        route.beginTime = Double.ulpOfOne
        route.timeOffset = offset
        packet.add(route, forKey: "route")
        frames(packet, "opacity", [0, 1, 1, 0], [0, 0.12, 0.86, 1])
        switch kind {
        case .search: lens()
        case .fetch: draw(line([(11, 11), (13, 14), (15, 11)]), 0.45)
        case .remotes: brighten(circle(5, 4, 1.5)); brighten(circle(12, 12, 1.5), 0.45)
        case .reset: draw(line([(1, 8), (1, 4), (5, 4)]))
        }
    }
}
