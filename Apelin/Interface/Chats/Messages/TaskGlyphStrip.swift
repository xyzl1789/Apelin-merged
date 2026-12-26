import UIKit

/// 任务行的槽位按调用匹配。空闲提示只调节明暗，不再把整个图标挪走。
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
    private var drawnMood: TaskWaitingMood?

    func moodChanged(_ value: ChatTaskDisplay.Snapshot, now: Date) -> Bool {
        drawnMood != TaskWaitingMood.resolve(value.phase, since: value.waitingSince ?? value.latest, now: now)
    }
    private let overflow = UILabel()
    @objc dynamic private var moving = false
    @objc dynamic private var drawnStyle = -1
    @objc dynamic private var retiring: [UIImageView] = []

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

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) else { return }
        for slot in slots { TaskGlyphMotion.recolor(slot.icon) }
    }

    @objc dynamic private func clearRetiring() {
        for icon in retiring {
            TaskGlyphMotion.stop(icon)
            icon.removeFromSuperview()
        }
        retiring.removeAll()
    }

    @objc dynamic var needsStyleRefresh: Bool { drawnStyle != ChatMotion.style }

    @objc dynamic func stop() {
        guard moving || !retiring.isEmpty else { return }
        clearRetiring()
        moving = false
        drawnMood = nil
        for slot in slots { TaskGlyphMotion.still(slot.member.glyph, on: slot.icon) }
    }

    @objc dynamic func nudgeBuildFailure() {
        for slot in slots where slot.member.glyph.motion == .gears {
            let shake = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            shake.values = [0, -0.16, 0.18, -0.09, 0.04, 0]
            shake.duration = TaskBuildGears.coast
            slot.icon.layer.add(shake, forKey: "factoryJam")
        }
    }

    @objc dynamic func playIdle(_ beat: Int) {
        guard moving, !slots.isEmpty else { return }
        let slot = slots[beat % slots.count]
        guard slot.member.glyph.motion != .gears else { return }
        let peek = CAKeyframeAnimation(keyPath: "opacity")
        peek.values = [1, 0.78, 1]
        peek.duration = 0.48
        slot.icon.layer.add(peek, forKey: "idleBeat")
    }

    /// 只有相同位置有新成员接替时才交叉淡入。收窄或重排不能压到文字和幸存成员。
    @objc dynamic private func coast(_ old: UIImageView, into replacement: UIImageView) -> Bool {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let braking = TaskBuildGears.brake(old)
        CATransaction.commit()
        guard braking else { return false }
        retiring.append(old)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.0
        fade.toValue = 1.0
        fade.duration = TaskBuildGears.coast
        replacement.layer.add(fade, forKey: "taskChange")
        UIView.animate(withDuration: TaskBuildGears.coast, delay: 0, options: [.curveEaseIn, .allowUserInteraction]) {
            old.alpha = 0
        } completion: { [weak self, weak old] _ in
            guard let self, let old else { return }
            TaskGlyphMotion.stop(old)
            old.removeFromSuperview()
            self.retiring.removeAll { $0 === old }
        }
        return true
    }

    /// 给总用时和状态文字预留空间后再排图标。总数始终由状态文字和 VoiceOver 提供。
    func render(_ value: ChatTaskDisplay.Snapshot, fitting width: CGFloat, rtl: Bool,
                quiet: Bool, animated: Bool, finishBuild: Bool) -> CGFloat {
        let tint: UIColor = quiet ? .systemOrange : value.phase.presentation.color
        let mood = animated ? TaskWaitingMood.resolve(value.phase, since: value.waitingSince ?? value.latest, now: Date()) : nil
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
        if !retiring.isEmpty, members != slots.map(\.member) || length != bounds.width { clearRetiring() }
        overflow.isHidden = extra == 0
        overflow.textColor = tint
        overflow.frame = CGRect(x: rtl ? 0 : span + 3, y: 0, width: max(0, extra - 3), height: 20)
        var available = slots
        var updated: [Slot] = []
        var arrivals: [UIImageView] = []
        for (index, member) in members.enumerated() {
            let match = available.firstIndex { $0.member == member }
            let icon = match.map { available.remove(at: $0).icon } ?? makeIcon()
            let x = CGFloat(index * 19)
            icon.frame = CGRect(x: rtl ? length - x - 15 : x, y: 0, width: 15, height: 20)
            let changed = icon.tintColor != tint
            icon.tintColor = tint
            if match == nil || animated != moving || drawnStyle != ChatMotion.style || mood != drawnMood {
                if let mood { mood.play(on: icon) }
                else { TaskGlyphMotion.play(member.glyph, on: icon, animated: animated, transition: moving && animated, slot: index) }
            } else if changed { TaskGlyphMotion.recolor(icon) }
            if match == nil { arrivals.append(icon) }
            updated.append(Slot(member: member, icon: icon))
        }
        for slot in available {
            if moving, animated || finishBuild, slot.member.glyph.motion == .gears,
               let replacement = arrivals.first(where: { $0.frame == slot.icon.frame }),
               coast(slot.icon, into: replacement) { continue }
            TaskGlyphMotion.stop(slot.icon)
            slot.icon.removeFromSuperview()
        }
        slots = updated
        drawnMood = mood
        drawnStyle = ChatMotion.style
        moving = animated
        return length
    }
}
