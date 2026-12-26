import ApelinCore
import ApelinProtocol
import Foundation

/// 只在转录接收新事件时更新。既不持有正文、工具参数或附件，也不依赖可见的行。
struct ChatTaskProgress {
    enum Phase: Hashable {
        case working, sending, queued, waiting, thinking, replying, preparingTool
        case tool(String), parallel(Int), next, error
        case approval, rootApproval, question, submitting
        case offline, reconnecting, retrying, switching, compacting, stopping
        case completed, compacted, unnecessary, stopped, failed, sendFailed, interrupted

        var terminal: Bool {
            switch self {
            case .completed, .compacted, .unnecessary, .stopped, .failed, .sendFailed, .interrupted: return true
            default: return false
            }
        }

        var needsInput: Bool { self == .approval || self == .rootApproval || self == .question }
    }

    static func finishPhase(_ reason: String?) -> Phase {
        switch reason {
        case "completed": return .completed
        case "aborted": return .stopped
        case "failed": return .failed
        default: return .interrupted
        }
    }

    private(set) var phase: Phase = .working
    private(set) var started: Date?
    private(set) var latest: Date?
    private(set) var phaseSince: Date?
    private(set) var turn: UUID?
    private(set) var endOffset: Int?
    private(set) var endedCompaction = false
    private(set) var continuing = false
    private var recoveryBoundary = false
    private var stopped = false
    // 调用 ID 只留在转录内部；界面用首次出现的事件偏移区分同名工具。
    struct Tool: Hashable {
        let offset: Int
        let name: String
    }
    private var tools: [String: Tool] = [:]
    // 只为本轮彩蛋去重，不碰原有统计。到达阈值后立即放掉调用标识。
    private var seenCalls: Set<String> = []
    private(set) var hundredthCall: Date?

    private mutating func countCall(id: String?, offset: Int, at time: Date) {
        guard turn != nil, hundredthCall == nil else { return }
        let key = id.flatMap { $0.isEmpty ? nil : "id:" + $0 } ?? "offset:\(offset)"
        if seenCalls.insert(key).inserted, seenCalls.count == 100 {
            hundredthCall = time
            seenCalls.removeAll()
        }
    }

    func squad(after previous: [Tool]) -> [Tool] {
        let active = tools.values.sorted { $0.offset < $1.offset }.prefix(4)
        // 数量不变时原地补空位；缩短时只移动超出右边界的成员。
        let fixed = previous.prefix(active.count).filter { active.contains($0) }
        var waiting = active.filter { !fixed.contains($0) }.makeIterator()
        return active.indices.compactMap { index in
            if index < previous.count, fixed.contains(previous[index]) { return previous[index] }
            return waiting.next()
        }
    }

    private var toolPhase: Phase? {
        guard let tool = tools.values.first else { return nil }
        return tools.count == 1 ? .tool(tool.name) : .parallel(tools.count)
    }

    mutating func apply(_ event: TaskEvent, offset: Int, inTurn: Bool) {
        guard !ChatFork.isHistorical(event) else { return }
        let data = event.payload
        if event.kind == "historyRewound" {
            self = Self()
            return
        }
        if stopped && event.kind != "prompt" && event.kind != "steer" && event.kind != "compactionStarted" { return }
        let priorPhase = phase
        switch event.kind {
        case "prompt", "steer":
            if event.kind == "prompt" || stopped || phase.terminal {
                self = Self()
                turn = ChatTranscript.userMessageID(of: event) ?? ChatTranscript.rowID(forEventAt: offset)
            }
            phase = toolPhase ?? .waiting
        case "messageStarted":
            if phase.terminal { self = Self() }
            tools.removeAll()
            continuing = false
            phase = .thinking
        case "thinking": phase = .thinking
        case "text", "message":
            // 只有工具参数的消息也会发出空的 message。
            guard data?["text"]?.stringValue?.isEmpty == false else { return }
            phase = .replying
        case "toolCallPreparing": phase = toolPhase ?? .preparingTool
        case "toolCall":
            countCall(id: data?["id"]?.stringValue, offset: offset, at: event.time)
            let name = data?["tool"]?.stringValue ?? ""
            if let id = data?["id"]?.stringValue {
                tools[id] = Tool(offset: tools[id]?.offset ?? offset, name: name)
            }
            phase = toolPhase ?? .tool(name)
        case "toolResult":
            if let id = data?["id"]?.stringValue { tools.removeValue(forKey: id) }
            phase = toolPhase ?? .next
        case "approvalRequested", "approvalResolved":
            if phase.terminal { self = Self() }
            // 是否真的在等待由宿主当前未解决的请求决定，而不是历史卡片。
            phase = toolPhase ?? .next
        case "waitingForNetwork": phase = .offline
        case "reconnecting", "messageDiscarded":
            tools.removeAll()
            phase = .reconnecting
        case "compactionStarted":
            if !inTurn && !continuing { self = Self() }
            phase = .compacting
        case "compactionFinished":
            let outcome = data?["outcome"]?.stringValue.flatMap(AgentCompactionResult.Outcome.init(rawValue:))
            if inTurn || continuing {
                phase = outcome == .failed ? .error : (toolPhase ?? .next)
            } else {
                switch outcome {
                case .compacted?: phase = .compacted
                case .tooShort?: phase = .unnecessary
                case .cancelled?: phase = .stopped
                case .failed?: phase = .failed
                case nil: phase = .interrupted
                }
            }
        case "recoveryContinues":
            recoveryBoundary = true
            phase = .retrying
        case "error": phase = .error
        case "turnStopAccepted":
            stopped = true
            phase = .stopped
        case "finished":
            let outcome = Self.finishPhase(data?["reason"]?.stringValue)
            if recoveryBoundary, outcome != .stopped {
                continuing = true
                phase = .retrying
            } else {
                phase = outcome
            }
            recoveryBoundary = false
        case TaskEvent.stateKind:
            guard let state = data?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)) else { return }
            switch state {
            case .queued:
                if phase.terminal { self = Self() }
                phase = .queued
            case .running:
                guard phase == .queued else { return }
                phase = .working
            case .waitingForApproval: return
            case .cancelled: phase = .stopped
            case .failed: phase = .failed
            case .interrupted: phase = .interrupted
            case .succeeded:
                // 长驻会话任务的退出不等于一次回答成功，尤其不能覆盖失败或停止。
                guard !phase.terminal, started != nil else { return }
                phase = .interrupted
            }
        case "received", "pluginCard", "pluginAnnotation", "runModeChanged":
            guard started != nil, !phase.terminal else { return }
        default:
            // 队列、标题、用量、编辑、未知扩展事件均不能重置进度计时。
            return
        }
        if started == nil { started = event.time }
        if phaseSince == nil || phase != priorPhase { phaseSince = event.time }
        latest = event.time
        endedCompaction = event.kind == "compactionFinished" && phase.terminal
        if phase.terminal {
            tools.removeAll()
            continuing = false
            recoveryBoundary = false
            endOffset = offset
        } else {
            endOffset = nil
        }
    }
}

/// 显示边界独立于聊天忙碌标记：审批可以早于 prompt，发送也可以早于宿主回显。
struct ChatTaskDisplay {
    typealias Phase = ChatTaskProgress.Phase
    struct Snapshot: Hashable {
        let phase: Phase
        let started: Date
        let latest: Date
        let turn: UUID?
        var squad: [ChatTaskProgress.Tool] = []
        var timeline: TurnTimeline?
        var hundredthCall: Date?
        var waitingSince: Date?

        func crossedHundred(from previous: Snapshot?, since: Date) -> Bool {
            guard let previous, let turn, previous.turn == turn, previous.started == started,
                  previous.hundredthCall == nil, !previous.phase.terminal,
                  let hundredthCall, hundredthCall >= since else { return false }
            switch phase {
            case .tool, .parallel, .next, .preparingTool: return true
            default: return false
            }
        }

        func elapsedSeconds(at now: Date) -> Int {
            let interval = (phase.terminal ? latest : now).timeIntervalSince(started)
            guard interval.isFinite else { return 0 }
            let seconds = phase.terminal ? interval.rounded() : interval
            return Int(max(0, min(86_399_999, seconds)))
        }

        // 秒钟只在跨过阈值时给一次提示；重新上屏、恢复前台或停顿后不补播。
        func idleBeat(from previous: Date, to now: Date) -> Int? {
            switch phase {
            case .working, .waiting, .thinking, .preparingTool, .tool, .parallel, .next: break
            default: return nil
            }
            let gap = now.timeIntervalSince(previous)
            let age = now.timeIntervalSince(latest)
            guard gap > 0, gap < 2.5, age < 30 else { return nil }
            return [8.0, 19.0].firstIndex { age >= $0 && previous.timeIntervalSince(latest) < $0 }
        }

        func quietSeconds(at now: Date) -> Int? {
            guard !phase.terminal, !phase.needsInput, phase != .offline else { return nil }
            let seconds = now.timeIntervalSince(latest)
            guard seconds.isFinite, seconds >= 30 else { return nil }
            return Int(min(seconds, 999_999_999))
        }
    }

    private(set) var snapshot: Snapshot?
    private var chat: UUID?
    private var eventCount: Int?

    mutating func rebind(to id: UUID) {
        chat = id
        eventCount = nil
    }

    mutating func update(
        chat id: UUID, progress: ChatTaskProgress, count: Int?, busy: Bool, sending: Bool,
        stopped: Bool, ended: Bool, queued: Bool = false, override: Phase? = nil, result: Phase? = nil, now: Date,
        requestDate: Date? = nil
    ) {
        if chat != id { self = Self(); chat = id }
        let previous = snapshot.flatMap { $0.phase.terminal ? nil : $0 }
        let live = !ended && !stopped && !progress.phase.terminal && progress.started != nil
        let fresh = eventCount.map { (progress.endOffset ?? -1) >= $0 } == true
        // 宿主的结束事件可能先于批准、停止、压缩请求的返回。暂时覆盖文字，不吞掉结果。
        let deferringEnd = override == .submitting || override == .stopping
            || (override == .compacting && progress.endedCompaction)
        if let count, !(fresh && deferringEnd) { eventCount = count }
        let phase: Phase
        if let override {
            phase = override
        } else if live && (busy || progress.continuing) {
            phase = progress.phase
        } else if sending {
            phase = .sending
        } else if busy && !stopped && !ended {
            phase = .working
        } else if queued && !stopped && !ended {
            phase = .queued
        } else {
            // 第一次加载、切换会话和反复刷新不重播旧结果。快速任务可以整轮在一个批次内到达。
            if let result, result.terminal {
                phase = result
            } else if stopped && previous != nil {
                phase = .stopped
            } else if fresh && progress.phase.terminal {
                phase = progress.phase
            } else if previous?.phase == .stopping && (ended || stopped) {
                phase = .stopped
            } else if previous?.phase == .error {
                phase = .failed
            } else if previous != nil && ended {
                phase = .interrupted
            } else {
                // 有回执的结果由转录复原；本地发送失败等无回执结果保留到下一次操作。
                if snapshot?.phase.terminal != true || (snapshot?.turn != nil && snapshot?.turn != progress.turn) {
                    snapshot = nil
                }
                return
            }
        }
        let useEvent = (live && (busy || progress.continuing || phase.needsInput)) || (fresh && phase == progress.phase)
        // 新队列不沿用上一轮的详情和时钟；本地开始提交也不能继承等人批准时的静默时长。
        let newInput = (phase == .queued || phase == .sending) && previous?.phase != phase
        let prior = newInput ? nil : previous
        let began = (useEvent ? progress.started : nil) ?? prior?.started ?? now
        let updated: Date
        if override != nil && phase != progress.phase {
            let since = prior?.phase == phase ? (prior?.latest ?? now) : now
            updated = max(since, useEvent ? (progress.latest ?? since) : since)
        } else {
            updated = (useEvent ? progress.latest : nil) ?? (prior?.phase == phase ? prior?.latest : nil) ?? now
        }
        let turn = useEvent ? progress.turn : prior?.turn
        let milestone = turn == progress.turn ? progress.hundredthCall : prior?.hundredthCall
        let carry = prior?.phase == phase ? prior?.waitingSince : nil
        let eventStart = useEvent && phase == progress.phase ? progress.phaseSince : nil
        let waitStart = (phase.needsInput ? requestDate : nil) ?? eventStart ?? carry ?? updated
        snapshot = Snapshot(phase: phase, started: began, latest: updated,
                            turn: turn, hundredthCall: milestone, waitingSince: waitStart)
        switch phase {
        case .tool, .parallel:
            let sameTurn = previous?.turn == snapshot?.turn && previous?.started == began
            snapshot?.squad = progress.squad(after: sameTurn ? (previous?.squad ?? []) : [])
        default: break
        }
    }
}
