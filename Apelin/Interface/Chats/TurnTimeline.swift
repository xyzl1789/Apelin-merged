import ApelinCore
import ApelinProtocol
import Foundation

/// 事件时间轴，不当作模型生成耗时。只留阶段、工具名和相对时刻，不复制内容或工具入参。
struct TurnTimeline: Hashable {
    typealias Phase = ChatTaskProgress.Phase
    struct Step: Hashable {
        let phase: Phase
        let start: TimeInterval
        let end: TimeInterval
    }
    let steps: [Step]

    struct Builder {
        private var steps: [Step] = []
        private var active: [String: String] = [:]
        private var pending: [String: Phase] = [:]
        private var underlying: Phase = .waiting
        private var current: Phase = .waiting
        private var start: TimeInterval = 0

        mutating func observe(_ event: TaskEvent, since began: Date) {
            let payload = event.payload
            switch event.kind {
            case "messageStarted":
                active.removeAll()
                underlying = .waiting
            case "thinking": underlying = .thinking
            case "toolCallPreparing": underlying = .preparingTool
            case "message", "text":
                guard payload?["text"]?.stringValue?.isEmpty == false else { return }
                underlying = .replying
            case "toolCall":
                active[payload?["id"]?.stringValue ?? ""] = payload?["tool"]?.stringValue ?? ""
                underlying = .next
            case "toolResult":
                active.removeValue(forKey: payload?["id"]?.stringValue ?? "")
                underlying = .next
            case "approvalRequested":
                pending[payload?["approvalID"]?.stringValue ?? ""] = ApprovalCardText.question(payload) != nil ? .question :
                    (ApprovalCardText.isRoot(payload) ? .rootApproval : .approval)
            case "approvalResolved", "approvalExpired": pending.removeValue(forKey: payload?["approvalID"]?.stringValue ?? "")
            case "waitingForNetwork": underlying = .offline
            case "reconnecting", "messageDiscarded":
                active.removeAll()
                underlying = .reconnecting
            case "recoveryContinues":
                active.removeAll()
                underlying = .retrying
            case "compactionStarted": underlying = .compacting
            case "compactionFinished":
                underlying = payload?["outcome"]?.stringValue == "failed" ? .error : .next
            case "error": underlying = .error
            default: return
            }
            let next: Phase
            if !pending.isEmpty {
                next = pending.values.contains(.question) ? .question : (pending.values.contains(.rootApproval) ? .rootApproval : .approval)
            } else if underlying == .offline || underlying == .compacting || underlying == .error {
                next = underlying
            } else if active.count > 1 { next = .parallel(active.count) }
            else if let name = active.values.first { next = .tool(name) }
            else { next = underlying }
            guard current != next else { return }
            advance(to: event.time.timeIntervalSince(began))
            current = next
        }

        private mutating func advance(to offset: TimeInterval) {
            let end = offset.isFinite ? max(start, offset) : start
            // 同秒事件仍保留工具、审批等真实步骤，不补造耗时。
            if end > start || (current != .next && current != .waiting) {
                steps.append(Step(phase: current, start: start, end: end))
            }
            start = end
        }

        mutating func finish(after duration: TimeInterval) -> TurnTimeline {
            advance(to: duration)
            let limit = duration.isFinite ? max(0, duration) : 0
            let result = steps.map { Step(phase: $0.phase, start: min($0.start, limit), end: min($0.end, limit)) }
            self = Self()
            return TurnTimeline(steps: result)
        }
    }

    /// 每段分一小份选取空间，余下的按时间分配。零秒步骤可被拖到，数字仍取实际时长。
    var edges: [Double] {
        guard !steps.isEmpty else { return [0] }
        let total = steps.last?.end ?? 0
        let share = total > 0 ? min(0.45, Double(steps.count) * 0.035) : 1
        var result = [0.0]
        for (index, step) in steps.enumerated() {
            let even = Double(index + 1) / Double(steps.count)
            result.append(share * even + (1 - share) * (total > 0 ? step.end / total : 0))
        }
        result[steps.count] = 1
        return result
    }
}
