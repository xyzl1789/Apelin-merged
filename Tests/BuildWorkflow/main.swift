import Foundation

let base = Date(timeIntervalSince1970: 1_000)
func time(_ seconds: Double) -> Date { base.addingTimeInterval(seconds) }

var clock = BuildWorkflowClock(first: "prepare", fallback: time(-4))
precondition(clock.duration(of: "prepare", now: time(-1)) == 3)
clock.observe(at: time(0))
precondition(clock.enter("compile", at: time(2)))
precondition(!clock.enter("compile", at: time(3)), "substeps do not reset the clock")
precondition(clock.duration(of: "compile", now: time(5)) == 3)
precondition(clock.duration(of: "package", now: time(5)) == nil)
clock.finish(at: time(6))
clock.finish(at: time(20))
precondition(clock.duration(of: "prepare", now: time(30)) == 2)
precondition(clock.duration(of: "compile", now: time(30)) == 4)
precondition(clock.elapsed(now: time(30)) == 6)
precondition(!clock.enter("package", at: time(30)))

var success = BuildWorkflowClock(first: "prepare", fallback: time(0))
success.observe(at: time(1))
success.enter("verify", at: time(4))
success.enter("ready", at: time(7))
success.finish(at: time(7))
precondition(success.duration(of: "verify", now: time(100)) == 3)
precondition(success.duration(of: "ready", now: time(100)) == 0, "the final marker has no running time")

for (duration, seconds) in [(0.9, 0), (12.8, 12), (59.9, 59)] {
    precondition(BuildWorkflowDuration.format(duration) == String(localized: "\(seconds.formatted()) s"))
}
precondition(BuildWorkflowDuration.format(60) == Duration.seconds(60).formatted(.units(allowed: [.minutes, .seconds], width: .narrow)))
precondition(BuildWorkflowDuration.format(61.9) == BuildWorkflowDuration.format(61))

var log = BuildWorkflowLog()
log.append("first\r\nsecond")
log.append("main.m:42:9: error: undeclared identifier")
log.diagnostic("error: undeclared identifier", message: "undeclared identifier", tone: .error)
precondition(log.lines.map(\.number) == [1, 2, 3])
precondition(log.lines.map(\.tone) == [.normal, .normal, .error])
log.diagnostic("error: toolchain unavailable", message: "toolchain unavailable", tone: .error)
precondition(log.lines.last?.text == "error: toolchain unavailable")
var located = BuildWorkflowLog()
located.append("/project/Sources/Main.swift:42:9: error: same message")
located.diagnostic("error: same message", message: "same message", tone: .error, location: "Sources/Main.swift:42:9")
precondition(located.lines.count == 1, "the raw absolute path represents the same location")
located.diagnostic("Sources/Main.swift:57:9: error: same message", message: "same message", tone: .error, location: "Sources/Main.swift:57:9")
precondition(located.lines.count == 2, "identical messages on different lines are separate errors")
precondition(BuildWorkflowLog.Tone.output("ld: warning: skipped") == .warning)
precondition(BuildWorkflowLog.Tone.output("Undefined symbols for architecture arm64:") == .error)
precondition(BuildWorkflowLog.Tone.output("$ echo 'error: sample'") == .normal)
for n in 0..<(BuildWorkflowLog.limit * 2) { log.append("line \(n)") }
let lines = log.lines
precondition(lines.count == BuildWorkflowLog.limit)
precondition(lines.first?.number == BuildWorkflowLog.limit + 5)
precondition(lines.last?.number == BuildWorkflowLog.limit * 2 + 4)
print("ok: build workflow timing, diagnostics and numbered log retention")
