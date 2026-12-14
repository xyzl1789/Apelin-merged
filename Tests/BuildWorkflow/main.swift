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
let targetQueue = BuildWorkflowTargets(["rootless", "roothide"])
precondition(targetQueue.next == "roothide")
precondition(targetQueue.markSucceeded("roothide") == "rootless")
precondition(targetQueue.markSucceeded("rootless") == nil)
let retryQueue = BuildWorkflowTargets(["rootless", "roothide"])
precondition(retryQueue.next == "roothide")
precondition(retryQueue.markSucceeded("roothide") == "rootless")
precondition(retryQueue.next == "rootless", "a failed target remains pending without rebuilding the successful target")
precondition(retryQueue.markSucceeded("rootless") == nil)
precondition(BuildWorkflowTargets(["rootless"]).next == "rootless")
precondition(BuildWorkflowTargets(["unknown"]).next == nil)
let batch = BuildWorkflowTargets(["rootless", "roothide", "rootless"])
let attempt = batch.pending
precondition(attempt == ["roothide", "rootless"])
batch.markSucceeded("rootless")
precondition(batch.pending == ["roothide"], "若第一项失败，保留第二项成功产物")
precondition(attempt.count == 2, "本轮顺序不能随重试集合改变")
batch.markSucceeded("roothide")
precondition(batch.pending.isEmpty)
let stopped = BuildWorkflowTargets(["roothide", "rootless"])
precondition(stopped.pending == attempt)
stopped.markSucceeded("roothide")
precondition(stopped.pending == ["rootless"], "取消第二项后，只恢复第二项")
precondition(BuildResourceMetrics.cpuPercent(previous: [100, 200, 300, 400], current: [110, 220, 330, 440], idleIndex: 2) == 70)
precondition(BuildResourceMetrics.cpuPercent(previous: [1, 1], current: [1, 1], idleIndex: 1) == nil)
precondition(BuildResourceMetrics.cpuPercent(previous: [0], current: [10], idleIndex: 2) == nil)
precondition(BuildResourceMetrics.memoryUsed(totalBytes: 1_000_000, freePages: 100, purgeablePages: 50, pageSize: 4_000) == 400_000)
precondition(BuildResourceMetrics.memoryUsed(totalBytes: 16_000, freePages: 4, purgeablePages: 0, pageSize: 4_000) == 0)
precondition(BuildResourceMetrics.memoryUsed(totalBytes: 1_000, freePages: 0, purgeablePages: 0, pageSize: 0) == nil)
precondition(BuildResourceMetrics.residentMemoryUsed(
    totalBytes: 1_000_000,
    internalPages: 100,
    purgeablePages: 20,
    wiredPages: 30,
    compressedPages: 10,
    pageSize: 4_000,
) == 480_000)
precondition(BuildResourceMetrics.residentMemoryUsed(
    totalBytes: 16_000,
    internalPages: UInt64.max,
    purgeablePages: 0,
    wiredPages: UInt64.max,
    compressedPages: UInt64.max,
    pageSize: 4_000,
) == 16_000, "resident pages saturate at physical memory")
precondition(BuildResourceMetrics.residentMemoryUsed(
    totalBytes: 1_000,
    internalPages: 1,
    purgeablePages: 0,
    wiredPages: 0,
    compressedPages: 0,
    pageSize: 0,
) == nil)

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
