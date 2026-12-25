import Litext
import UIKit

/// 一个正在显示的回答最多两层装饰。不向富文本插入字符，不参与测高、选择和复制。
@MainActor final class ChatStreamAccent: NSObject {
    private let dot = CALayer()
    private let wrapTail = CALayer()
    private let ribbon = CAGradientLayer()
    @objc dynamic private var targetX: CGFloat = 0
    @objc dynamic private var live = false
    @objc dynamic private var hasFence = false
    @objc dynamic private var wrapTicket = 0
    @objc dynamic private var generation = 0

    override init() {
        super.init()
        dot.shadowRadius = 3
        dot.shadowOpacity = 0.48
        dot.shadowOffset = .zero
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(checkVisibility), name: ForegroundBackground.changed, object: nil)
        for name in [ChatMotion.changed, UIAccessibility.reduceMotionStatusDidChangeNotification,
                     UIApplication.willResignActiveNotification] {
            center.addObserver(self, selector: #selector(resetAccent), name: name, object: nil)
        }
    }

    @objc dynamic private func checkVisibility() {
        if !ForegroundBackground.isActuallyVisible { resetAccent() }
    }

    @objc dynamic func resetAccent() {
        live = false
        generation &+= 1
        for layer in [dot, wrapTail, ribbon] {
            layer.removeAllAnimations()
            layer.removeFromSuperlayer()
        }
    }

    @objc dynamic func finishAccent() {
        guard live else { return }
        live = false
        generation &+= 1
        let stamp = generation
        if dot.superlayer != nil {
            let shrink = CABasicAnimation(keyPath: "transform.scale")
            shrink.fromValue = 1
            shrink.toValue = 0
            shrink.duration = 0.17
            shrink.fillMode = .forwards
            shrink.isRemovedOnCompletion = false
            dot.add(shrink, forKey: "settle")
        }
        closeRibbon()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self] in
            guard let self, generation == stamp else { return }
            resetAccent()
        }
    }

    @objc dynamic func beginChunk(_ source: String) {
        if !live { resetAccent() }
        live = true
        // 附件负责识别代码，原文只用来区分已经闭合、仍位于段尾的围栏。
        let end = source.suffix(128).split(whereSeparator: { $0.isNewline }).last?
            .trimmingCharacters(in: .whitespaces) ?? ""
        hasFence = !(end.count >= 3 && (end.allSatisfy { $0 == "`" } || end.allSatisfy { $0 == "~" }))
    }

    @objc dynamic func place(in view: ChatMarkdownView) {
        guard live else { return }
        guard view.window != nil, !view.isHidden, UIApplication.shared.applicationState == .active,
              ForegroundBackground.isActuallyVisible else { resetAccent(); return }
        let label = view.textLabelView
        let text = label.attributedText
        guard text.length > 0, label.bounds.width > 4 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let end = text.length - 1
        if text.attribute(.litextAttachment, at: end, effectiveRange: nil) != nil {
            dot.removeAllAnimations()
            dot.removeFromSuperlayer()
            if hasFence, ChatMotion.allows(.code), let block = view.trailingCodeBlock, block.isDescendant(of: view),
               let bar = block.subviews.first, bar.bounds.width > 30, bar.bounds.height > 0 {
                let buttons = bar.subviews.compactMap { $0 as? UIButton }.filter { !$0.isHidden }
                    .sorted { $0.frame.midX > $1.frame.midX }
                // 此版本标题栏从右往左依次是展开、复制、预览。
                if buttons.count > 1 {
                    showRibbon(bar, copyX: buttons[1].frame.midX)
                    return
                }
            }
            closeRibbon()
            return
        }
        closeRibbon()
        guard ChatMotion.allows(.comet) else { return }
        let range = (text.string as NSString).rangeOfComposedCharacterSequence(at: end)
        guard let rect = label.textLayout.rects(for: range).map(label.viewRect(fromLayoutRect:)).last,
              !rect.isNull, rect.midY.isFinite, rect.midX.isFinite else { return }
        let rtl = label.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let size = 4.6 * ChatMotion.strength
        let x = min(label.bounds.maxX - 2, max(2, rtl ? rect.minX - 4 : rect.maxX + 4))
        let point = label.convert(CGPoint(x: x, y: rect.midY), to: view)
        let old = dot.presentation()?.position ?? dot.position
        let attached = dot.superlayer != nil
        let blue = UIColor.systemBlue.resolvedColor(with: view.traitCollection).cgColor
        dot.backgroundColor = blue
        dot.shadowColor = blue
        dot.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        dot.cornerRadius = size * 0.5
        dot.position = point
        if !attached {
            view.layer.addSublayer(dot)
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 0.45
            pulse.toValue = 1
            pulse.duration = 0.58
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            dot.add(pulse, forKey: "pulse")
        } else if abs(old.y - point.y) > 4 {
            // 换行时只在旧行末端留短尾，绝不跨越一整行正文。
            let tail = wrapTail
            tail.bounds = CGRect(x: 0, y: 0, width: 13 * ChatMotion.strength, height: 2)
            tail.cornerRadius = 1
            tail.position = old
            tail.backgroundColor = blue
            tail.opacity = 0
            view.layer.addSublayer(tail)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.55
            fade.toValue = 0
            fade.duration = 0.16
            tail.add(fade, forKey: "wrap")
            wrapTicket &+= 1
            let ticket = wrapTicket
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.17) { [weak self] in
                guard let self, wrapTicket == ticket else { return }
                wrapTail.removeFromSuperlayer()
            }
        } else if abs(old.x - point.x) > 0.5 {
            let step = CABasicAnimation(keyPath: "position")
            step.fromValue = NSValue(cgPoint: old)
            step.toValue = NSValue(cgPoint: point)
            step.duration = 0.11
            dot.add(step, forKey: "step")
        }
    }

    @objc dynamic private func showRibbon(_ bar: UIView, copyX: CGFloat) {
        targetX = copyX
        ribbon.frame = CGRect(x: 6, y: bar.bounds.maxY - 1.5, width: bar.bounds.width - 12, height: 1.5)
        if ribbon.superlayer === bar.layer, ribbon.animation(forKey: "sweep") != nil { return }
        ribbon.removeAllAnimations()
        ribbon.removeFromSuperlayer()
        bar.layer.addSublayer(ribbon)
        ribbon.startPoint = CGPoint(x: 0, y: 0.5)
        ribbon.endPoint = CGPoint(x: 1, y: 0.5)
        ribbon.colors = [UIColor.clear.cgColor, UIColor.systemCyan.cgColor, UIColor.systemIndigo.cgColor, UIColor.clear.cgColor]
        let sweep = CABasicAnimation(keyPath: "locations")
        sweep.fromValue = [-0.6, -0.4, -0.2, 0]
        sweep.toValue = [1, 1.2, 1.4, 1.6]
        sweep.duration = 1.45 / Double(ChatMotion.strength)
        sweep.repeatCount = .infinity
        ribbon.add(sweep, forKey: "sweep")
    }

    @objc dynamic private func closeRibbon() {
        guard ribbon.superlayer != nil, ribbon.animation(forKey: "sweep") != nil else { return }
        ribbon.removeAnimation(forKey: "sweep")
        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = ribbon.position.x
        move.toValue = targetX
        let shrink = CABasicAnimation(keyPath: "transform.scale.x")
        shrink.fromValue = 1
        shrink.toValue = 0
        move.duration = 0.2
        shrink.duration = 0.2
        let close = CAAnimationGroup()
        close.animations = [move, shrink]
        close.duration = 0.2
        close.fillMode = .forwards
        close.isRemovedOnCompletion = false
        ribbon.add(close, forKey: "close")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.21) { [weak self] in
            guard let self, ribbon.animation(forKey: "close") != nil else { return }
            ribbon.removeFromSuperlayer()
            ribbon.removeAllAnimations()
        }
    }
}
