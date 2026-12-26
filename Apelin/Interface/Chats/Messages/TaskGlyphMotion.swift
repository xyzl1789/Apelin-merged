import UIKit

/// 只负责聊天任务行。停用动效时恢复原系统图标，实时活动仍使用自己的 ToolSymbol。
@MainActor enum TaskGlyphMotion {
    static func glyph(for phase: ChatTaskProgress.Phase) -> TaskGlyph {
        let symbol = phase.presentation.symbol
        switch phase {
        case let .tool(name): return .tool(name)
        case .thinking: return TaskGlyph(symbol, .mind)
        case .waiting, .working, .next: return TaskGlyph(symbol, .dots)
        case .approval, .rootApproval: return TaskGlyph(symbol, .sand)
        case .replying: return TaskGlyph(symbol, .chat(.reply))
        case .question: return TaskGlyph(symbol, .chat(.ask))
        case .preparingTool: return TaskGlyph(symbol, .mark(.steps))
        case .parallel: return TaskGlyph(symbol, .grid(.parallel))
        case .compacting: return TaskGlyph(symbol, .flow(.compress))
        case .sending, .submitting: return TaskGlyph(symbol, .chat(.send))
        case .reconnecting, .retrying: return TaskGlyph(symbol, .cycle)
        case .switching: return TaskGlyph(symbol, .toggle)
        case .queued: return TaskGlyph(symbol, .clock)
        case .error, .stopping: return TaskGlyph(symbol, .mark(.alert))
        case .offline, .completed, .compacted, .unnecessary, .stopped, .failed, .sendFailed, .interrupted:
            return TaskGlyph(symbol, .rest)
        }
    }

    static func stop(_ icon: UIImageView) {
        icon.layer.removeAnimation(forKey: "taskChange")
        icon.layer.removeAnimation(forKey: "idleBeat")
        icon.layer.sublayers?.filter { $0.name == "taskCanvas" || $0.name == "taskGears" }.forEach {
            $0.sublayers?.forEach { $0.removeAllAnimations() }
            $0.removeAllAnimations()
            $0.removeFromSuperlayer()
        }
        icon.subviews.filter { $0.layer.name == "taskBase" || $0.layer.name == "taskMood" }.forEach { $0.removeFromSuperview() }
    }

    static func still(_ glyph: TaskGlyph, on icon: UIImageView) {
        stop(icon)
        icon.image = UIImage(systemName: glyph.symbol) ?? UIImage(systemName: "wrench.and.screwdriver")
    }

    static func recolor(_ icon: UIImageView) {
        let ink = icon.tintColor.resolvedColor(with: icon.traitCollection).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for root in icon.layer.sublayers ?? [] where root.name == "taskCanvas" || root.name == "taskGears" {
            for case let part as CAShapeLayer in root.sublayers ?? [] {
                if part.fillColor != nil { part.fillColor = ink }
                if part.strokeColor != nil { part.strokeColor = ink }
            }
        }
    }

    static func play(_ glyph: TaskGlyph, on icon: UIImageView, animated: Bool, transition: Bool, slot: Int) {
        guard animated, glyph.motion != .rest else { still(glyph, on: icon); return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        stop(icon)
        icon.image = nil
        if transition {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.28
            fade.toValue = 1.0
            fade.duration = 0.15
            icon.layer.add(fade, forKey: "taskChange")
        }
        let canvas = TaskGlyphCanvas(icon: icon, slot: slot)
        switch glyph.motion {
        case .gears: TaskBuildGears.mount(canvas)
        case let .page(kind): canvas.page(kind)
        case let .parcel(kind): canvas.parcel(kind)
        case let .branch(kind): canvas.branch(kind)
        case let .flow(kind): canvas.flow(kind)
        case let .grid(kind): canvas.grid(kind)
        case let .chat(kind): canvas.chat(kind)
        case let .globe(kind): canvas.globe(kind)
        case let .mark(kind):
            // 保留工具自身辨识度高的符号，下方独立的窄带表达动作，二者不相互覆盖。
            let image = UIImage(systemName: glyph.symbol) ?? UIImage(systemName: "puzzlepiece")
            let base = UIImageView(image: image)
            base.layer.name = "taskBase"
            base.contentMode = .scaleAspectFit
            base.frame = CGRect(x: 0.5, y: 1.25, width: 14, height: 11.5)
            base.isAccessibilityElement = false
            icon.addSubview(base)
            canvas.mark(kind)
        case .terminal: canvas.terminal()
        case .cycle: canvas.cycle()
        case .toggle: canvas.toggle()
        case .clock: canvas.clock()
        case .sand: canvas.hourglass()
        case .mind: canvas.mind()
        case .dots: canvas.dots()
        case .rest: break
        }
    }
}
