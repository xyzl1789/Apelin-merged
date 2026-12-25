import UIKit

/// 图标只占状态文字前面的空间。槽位按调用匹配，补位和收拢都不重启幸存成员的动画。
final class TaskGlyphStrip: UIView {
    private struct Member: Equatable {
        let glyph: TaskGlyph
        let offset: Int?
    }

    private struct Slot {
        let member: Member
        let icon: UIImageView
    }

    private var slots: [Slot] = []
    private let overflow = UILabel()
    // 历史行及减少动态效果模式无需创建交接图层。
    private var trails: [CAShapeLayer] = []
    @objc dynamic private var moving = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        overflow.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        overflow.isHidden = true
        addSubview(overflow)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    @objc dynamic private func makeIcon() -> UIImageView {
        let icon = UIImageView()
        icon.contentMode = .scaleAspectFit
        icon.preferredSymbolConfiguration = .init(pointSize: 12, weight: .medium)
        addSubview(icon)
        return icon
    }

    @objc dynamic func stop() {
        moving = false
        for slot in slots {
            TaskGlyphMotion.stop(slot.icon)
            if slot.member.glyph.motion == .dots { slot.icon.image = UIImage(systemName: slot.member.glyph.symbol) }
        }
        clearTrails()
    }

    // 中途只点缀一个成员：先探头，再轻跳。叠加位移不覆盖工具自己的旋转和缩放。
    @objc dynamic func playIdle(_ beat: Int) {
        guard moving, !slots.isEmpty else { return }
        let slot = slots[beat % slots.count]
        let direction: CGFloat = slot.member.glyph.motion.rawValue.isMultiple(of: 2) ? 1 : -1
        let offsets: [(CGFloat, CGFloat)] = beat == 0
            ? [(0, 0), (1.8, -1), (1.8, -1), (-1.6, 0), (-1.6, 0), (0, 0)]
            : [(0, 0), (0, 1), (0, -2.4), (0, 0), (0, -1.2), (0, 0)]
        let peek = CAKeyframeAnimation(keyPath: "position")
        peek.isAdditive = true
        peek.values = offsets.map { NSValue(cgPoint: CGPoint(x: $0.0 * direction, y: $0.1)) }
        peek.duration = beat == 0 ? 0.68 : 0.5
        peek.calculationMode = .cubic
        slot.icon.layer.add(peek, forKey: "idleBeat")
    }

    @objc dynamic private func clearTrails() {
        for line in trails where line.superlayer != nil {
            line.removeAllAnimations()
            line.removeFromSuperlayer()
        }
    }

    /// 给总用时和状态文字预留空间后再排图标。总数始终由状态文字和 VoiceOver 提供。
    func render(_ value: ChatTaskDisplay.Snapshot, fitting width: CGFloat, rtl: Bool,
                quiet: Bool, animated: Bool, handoff: Bool) -> CGFloat {
        let tint: UIColor = quiet ? .systemOrange : value.phase.presentation.color
        var members = value.squad.map { Member(glyph: .tool($0.name), offset: $0.offset) }
        if members.isEmpty { members = [Member(glyph: TaskGlyphMotion.glyph(for: value.phase), offset: nil)] }
        let total: Int
        if case let .parallel(count) = value.phase { total = count } else { total = 1 }
        var extra: CGFloat = 0
        var span = CGFloat(members.count * 19 - 4)
        while true {
            if total > members.count {
                overflow.text = "+\(total - members.count)"
                extra = ceil(overflow.intrinsicContentSize.width) + 4
            }
            if span + extra <= width { break }
            if members.count == 1 { extra = 0; break }
            members.removeLast()
            span -= 19
        }
        let length = span + extra
        overflow.isHidden = extra == 0
        overflow.textColor = tint
        overflow.frame = CGRect(x: rtl ? 0 : span + 3, y: 0, width: max(0, extra - 3), height: 20)
        let changed = members != slots.map(\.member)
        let transfer = handoff && changed && animated && moving && !slots.isEmpty
        if changed || moving != animated { clearTrails() }
        let oldCount = slots.count
        // 以行首为原点，反向布局时也不会把流光画进文字。
        func center(_ index: Int) -> CGFloat {
            let x = 7.5 + CGFloat(index * 19)
            return rtl ? length - x : x
        }
        var available = slots
        var updated: [Slot] = []
        for (index, member) in members.enumerated() {
            let match = available.firstIndex { $0.member == member }
            let icon = match.map { available.remove(at: $0).icon } ?? makeIcon()
            icon.frame = CGRect(x: center(index) - 7.5, y: 0, width: 15, height: 20)
            icon.tintColor = tint
            if match == nil || animated != moving {
                TaskGlyphMotion.play(member.glyph, on: icon, animated: animated, transition: transfer, slot: index)
            }
            if transfer, match == nil || index >= oldCount {
                trace(index, from: center(0), to: center(index), rtl: rtl)
            }
            updated.append(Slot(member: member, icon: icon))
        }
        for slot in available {
            TaskGlyphMotion.stop(slot.icon)
            slot.icon.removeFromSuperview()
        }
        if transfer, oldCount > members.count {
            for index in members.count ..< oldCount {
                let reach = (span - 8) * CGFloat(index) / CGFloat(oldCount - 1)
                trace(index, from: center(0) + (rtl ? -reach : reach), to: center(0), rtl: rtl)
            }
        }
        slots = updated
        moving = animated
        return length
    }

    /// 同槽交接画短弧；并行调用在首槽分流、汇合。只驱动描边，不改变排版或滚动位置。
    @objc dynamic private func trace(_ index: Int, from start: CGFloat, to end: CGFloat, rtl: Bool) {
        guard (0 ..< 4).contains(index) else { return }
        while trails.count <= index { trails.append(CAShapeLayer()) }
        let line = trails[index]
        line.frame = CGRect(x: 0, y: 0, width: max(start, end) + 8, height: 20)
        let path = UIBezierPath()
        if start == end {
            let reach: CGFloat = rtl ? -7 : 7
            path.move(to: CGPoint(x: start - reach, y: 13))
            path.addQuadCurve(to: CGPoint(x: end + reach, y: 6), controlPoint: CGPoint(x: end, y: 2))
        } else {
            path.move(to: CGPoint(x: start, y: 14))
            path.addQuadCurve(to: CGPoint(x: end, y: 12), controlPoint: CGPoint(x: (start + end) / 2, y: 23))
        }
        line.path = path.cgPath
        line.fillColor = nil
        line.strokeColor = UIColor.systemTeal.resolvedColor(with: traitCollection).cgColor
        line.lineCap = .round
        line.lineWidth = 1.7
        line.opacity = 0
        layer.addSublayer(line)
        let head = CABasicAnimation(keyPath: "strokeEnd")
        head.fromValue = 0
        head.toValue = 1
        head.duration = 0.22
        let tail = CABasicAnimation(keyPath: "strokeStart")
        tail.fromValue = 0
        tail.toValue = 1
        tail.beginTime = 0.09
        tail.duration = 0.22
        let glow = CAKeyframeAnimation(keyPath: "opacity")
        glow.values = [0, 1, 0.85, 0]
        glow.duration = 0.31
        let group = CAAnimationGroup()
        group.duration = glow.duration
        group.animations = [head, tail, glow]
        group.beginTime = line.convertTime(CACurrentMediaTime(), from: nil) + Double(index) * 0.025
        line.add(group, forKey: "handoff")
    }
}
