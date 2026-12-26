import UIKit

/// 项目活动只用两个固定槽位。定时器只在确有可轮换成员且行可见时运行。
final class WorkspaceActivityStrip: UIView {
    private let slots = [ChatActivityIcon(), ChatActivityIcon()]
    private let more = UILabel()
    private var items: [ChatActivity] = []
    private var cycle: Task<Void, Never>?
    @objc dynamic private var step = 0

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        more.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        more.textColor = .secondaryLabel
        slots.forEach { addSubview($0) }
        addSubview(more)
        ChatBarMotion.watch(self, update: #selector(updateRotation), stop: #selector(halt))
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func set(_ next: [ChatActivity]) {
        if items.map(\.id) != next.map(\.id) { step = 0 }
        items = next
        more.text = next.count > 2 ? "+\(next.count - 2)" : nil
        more.sizeToFit()
        let extra: CGFloat = next.count > 2 ? ceil(more.bounds.width) + 4 : 0
        frame.size = CGSize(width: CGFloat(min(2, next.count)) * 21 + extra, height: 22)
        setNeedsLayout()
        updateRotation()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        for (i, slot) in slots.enumerated() {
            let x = CGFloat(i) * 21 + 10
            slot.center = CGPoint(x: rtl ? bounds.width - x : x, y: 11)
        }
        more.center = CGPoint(x: rtl ? more.bounds.midX : bounds.width - more.bounds.midX, y: 11)
    }
    override func didMoveToWindow() { super.didMoveToWindow(); updateRotation() }
    @objc dynamic private func halt() {
        cycle?.cancel(); cycle = nil
        for slot in slots { slot.show(nil) }
    }
    @objc dynamic private func updateRotation() {
        guard WorkspaceBadge.visible(self), ChatMotion.enabled(.workspaceIcons) else { halt(); return }
        let rotate = items.count > 2 && !items[1].phase.needsInput && ChatMotion.allows(.workspaceCycle)
            && !UIAccessibility.isVoiceOverRunning
        if !rotate { cycle?.cancel(); cycle = nil; step = 0 }
        let pair = ChatActivity.pair(items, step: step)
        for (i, slot) in slots.enumerated() { slot.show(i < pair.count ? pair[i] : nil) }
        guard rotate, cycle == nil else { return }
        cycle = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.cycle = nil
            self.step += 1
            self.updateRotation()
        }
    }
}

/// 只在播放反馈时接管原项目图片。所有反馈均不拦截点击、滑动或长按。
final class WorkspaceBadge: UIView {
    private let mark = UIImageView()
    private let halo = CALayer()
    private let smoke = CALayer()
    private var delay: Task<Void, Never>?
    private var entries: [ChatActivity] = []
    @objc dynamic private var scheduled: Date?
    @objc dynamic private var lastStyle = -1
    @objc dynamic var onRest: (() -> Void)?
    @objc dynamic private(set) var bouncing = false
    @objc dynamic private var generation = 0

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false; accessibilityElementsHidden = true
        halo.shadowColor = UIColor.systemGreen.cgColor
        halo.shadowRadius = 4; halo.shadowOffset = .zero; halo.shadowOpacity = 0.75
        halo.cornerRadius = 7; halo.backgroundColor = UIColor.systemGreen.withAlphaComponent(0.4).cgColor
        halo.opacity = 0
        layer.addSublayer(halo)
        mark.layer.cornerRadius = 7; mark.clipsToBounds = true; mark.contentMode = .scaleAspectFit
        addSubview(mark)
        layer.addSublayer(smoke)
        ChatBarMotion.watch(self, update: #selector(redraw), stop: #selector(stopEffects))
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    @objc dynamic static func visible(_ view: UIView) -> Bool {
        guard view.window != nil, ChatBarMotion.visible else { return false }
        var parent: UIView? = view
        while let current = parent {
            if current.isHidden || current.alpha < 0.01 { return false }
            parent = current.superview
        }
        return true
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        mark.frame = bounds; halo.frame = bounds.insetBy(dx: -1, dy: -1)
        smoke.position = CGPoint(x: bounds.midX, y: 0)
    }
    override func didMoveToWindow() { super.didMoveToWindow(); redraw() }

    func show(_ image: UIImage?, tint: UIColor?, entries: [ChatActivity], completed: Bool) {
        self.entries = entries
        mark.image = image ?? UIImage(systemName: "folder.fill")
        mark.tintColor = tint ?? .systemBlue
        redraw()
        guard completed, ChatMotion.allows(.folderBounce), Self.visible(self) else { return }
        generation += 1
        let token = generation
        bouncing = true
        let bounce = CAKeyframeAnimation(keyPath: "transform.translation.y")
        bounce.values = [0, -4, 1.6, -1, 0]
        bounce.duration = 0.45 / Double(ChatMotion.strength)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.generation == token else { return }
            self.bouncing = false; self.onRest?()
        }
        mark.layer.add(bounce, forKey: "complete")
        CATransaction.commit()
    }
    @objc dynamic private func stopEffects() {
        generation += 1; bouncing = false
        delay?.cancel(); delay = nil; scheduled = nil
        halo.removeAllAnimations(); mark.layer.removeAllAnimations()
        smoke.sublayers?.forEach { $0.removeFromSuperlayer() }
    }
    @objc dynamic private func redraw() {
        guard Self.visible(self) else { stopEffects(); return }
        if lastStyle != ChatMotion.style { stopEffects(); lastStyle = ChatMotion.style }
        if !entries.isEmpty || !ChatMotion.allows(.folderBounce) {
            generation += 1; bouncing = false; mark.layer.removeAnimation(forKey: "complete")
        }
        let waiting = entries.first(where: { $0.phase.needsInput })?.since
        if !entries.isEmpty && waiting == nil && ChatMotion.allows(.folderGlow) {
            if halo.animation(forKey: "echo") == nil { ChatBarMotion.pulse(halo, at: CACurrentMediaTime(), period: 2.6 / Double(ChatMotion.strength)) }
        } else { halo.removeAllAnimations() }
        if waiting != nil && ChatMotion.allows(.folderNudge) {
            if mark.layer.animation(forKey: "ask") == nil {
                let move = CAKeyframeAnimation(keyPath: "transform.rotation.z")
                move.values = [0, -0.09, 0.1, -0.08, 0.04, 0, 0]
                move.keyTimes = [0, 0.04, 0.08, 0.12, 0.16, 0.2, 1]
                move.duration = 3.2 / Double(ChatMotion.strength); move.repeatCount = .infinity
                mark.layer.add(move, forKey: "ask")
            }
        } else { mark.layer.removeAnimation(forKey: "ask") }
        let next = ChatMotion.allows(.folderSmoke) ? waiting?.addingTimeInterval(60) : nil
        if scheduled != next {
            delay?.cancel(); delay = nil; scheduled = next
            smoke.sublayers?.forEach { $0.removeFromSuperlayer() }
        }
        guard let next else { return }
        let remaining = next.timeIntervalSinceNow
        if remaining <= 0 {
            if smoke.sublayers?.isEmpty != false { TaskWaitingMood.plume(in: smoke, at: .zero, sparks: false) }
        } else if delay == nil {
            delay = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: UInt64(min(60, remaining + 0.02) * 1_000_000_000)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.delay = nil; self.redraw()
            }
        }
    }
}
