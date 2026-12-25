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

    /// 给总用时和状态文字预留空间后再排图标。总数始终由状态文字和 VoiceOver 提供。
    func render(_ value: ChatTaskDisplay.Snapshot, fitting width: CGFloat, rtl: Bool,
                quiet: Bool, animated: Bool) -> CGFloat {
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
        var available = slots
        var updated: [Slot] = []
        for (index, member) in members.enumerated() {
            let match = available.firstIndex { $0.member == member }
            let icon = match.map { available.remove(at: $0).icon } ?? makeIcon()
            let x = CGFloat(index * 19)
            icon.frame = CGRect(x: rtl ? length - x - 15 : x, y: 0, width: 15, height: 20)
            icon.tintColor = tint
            if match == nil || animated != moving {
                TaskGlyphMotion.play(member.glyph, on: icon, animated: animated, transition: moving && animated, slot: index)
            }
            updated.append(Slot(member: member, icon: icon))
        }
        for slot in available {
            TaskGlyphMotion.stop(slot.icon)
            slot.icon.removeFromSuperview()
        }
        slots = updated
        moving = animated
        return length
    }
}
