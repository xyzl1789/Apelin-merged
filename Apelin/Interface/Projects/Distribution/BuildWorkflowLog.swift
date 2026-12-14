import Foundation

/// Display projection of one step. The controller separately keeps the complete
/// run's transcript for sharing, including lines older than this live window.
struct BuildWorkflowLog {
    enum Tone: Equatable {
        case normal, warning, error

        static func output(_ text: String) -> Self {
            let line = text.trimmingCharacters(in: .whitespaces).lowercased()
            guard !line.hasPrefix("$ ") else { return .normal }
            func has(_ word: String) -> Bool {
                line.hasPrefix(word + ":") || line.contains(": " + word + ":")
            }
            if has("error") || has("fatal error") || line.hasPrefix("undefined symbols for architecture") { return .error }
            if line.hasPrefix("ld: "), !has("warning"), !has("note") { return .error }
            if has("warning") { return .warning }
            return .normal
        }
    }

    struct Line: Equatable {
        let number: Int
        let text: String
        let tone: Tone
    }

    static let limit = 2_000
    private var window: ArraySlice<Line> = []
    private var nextNumber = 1

    var lines: [Line] { Array(window) }

    mutating func append(_ text: String, tone: Tone? = nil) {
        for part in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines) {
            window.append(Line(number: nextNumber, text: part, tone: tone ?? .output(part)))
            nextNumber += 1
        }
        if window.count > Self.limit { window = window.suffix(Self.limit) }
        // A slice retains the old strings until compacted.
        if window.startIndex >= Self.limit { window = Array(window)[...] }
    }

    /// Tools also emit diagnostics parsed from their output. Keep the original
    /// numbered line if present; standalone diagnostics still get a log line.
    mutating func diagnostic(_ text: String, message: String, tone: Tone, location: String? = nil) {
        if tone != .normal, !message.isEmpty, window.reversed().contains(where: { line in
            guard line.tone == tone, line.text.hasSuffix(message) else { return false }
            guard let location, !location.isEmpty else { return true }
            let prefix = line.text.dropLast(message.count)
            return prefix.hasPrefix(location + ":") || prefix.contains("/" + location + ":")
        }) {
            return
        }
        append(text, tone: tone)
    }
}

enum BuildWorkflowDuration {
    static func format(_ seconds: TimeInterval) -> String {
        let wholeSeconds = seconds.rounded(.down)
        if wholeSeconds < 60 {
            return String(localized: "\(wholeSeconds.formatted(.number.precision(.fractionLength(0)))) s")
        }
        return Duration.seconds(wholeSeconds).formatted(.units(allowed: [.minutes, .seconds], width: .narrow))
    }
}

/// Stage starts and ends are stamped by the task, not by delivery to UIKit.
struct BuildWorkflowClock<Step: Hashable> {
    private(set) var current: Step
    private let fallback: Date
    private var started: Date?
    private var ended: Date?
    private var stamps: [Step: (start: Date, end: Date?)] = [:]

    init(first: Step, fallback: Date) {
        current = first
        self.fallback = fallback
    }

    mutating func observe(at time: Date) {
        guard started == nil else { return }
        started = time
        stamps[current] = (time, nil)
    }

    @discardableResult
    mutating func enter(_ step: Step, at time: Date) -> Bool {
        guard ended == nil else { return false }
        observe(at: time)
        guard current != step else { return false }
        stamps[current]?.end = time
        current = step
        stamps[step] = (time, nil)
        return true
    }

    mutating func finish(at time: Date) {
        guard ended == nil else { return }
        observe(at: started ?? fallback)
        stamps[current]?.end = time
        ended = time
    }

    func duration(of step: Step, now: Date) -> TimeInterval? {
        if let stamp = stamps[step] { return max(0, (stamp.end ?? now).timeIntervalSince(stamp.start)) }
        if started == nil, step == current { return elapsed(now: now) }
        return nil
    }

    func elapsed(now: Date) -> TimeInterval {
        max(0, (ended ?? now).timeIntervalSince(started ?? fallback))
    }
}
