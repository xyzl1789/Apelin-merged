import Foundation
import QuartzCore
import os

/// 发布包也保留的慢操作记录；正常路径只读取单调时钟，不输出日志。
/// 只记阶段、耗时和数量，不记录会话标识、正文、路径或凭据。
struct ChatRefreshTiming {
    private static let log = Logger(subsystem: "wiki.qaq.apelin", category: "ChatSwitch")
    private let operation: String
    private let started: CFTimeInterval
    private var previous: CFTimeInterval
    private var phases: [(String, Double)] = []

    init(_ operation: String) {
        self.operation = operation
        let now = CACurrentMediaTime()
        started = now
        previous = now
    }

    mutating func mark(_ phase: String) {
        let now = CACurrentMediaTime()
        phases.append((phase, (now - previous) * 1000))
        previous = now
    }

    func finish(count: Int = 0) {
        let now = CACurrentMediaTime()
        let elapsed = (now - started) * 1000
        guard elapsed >= 50 else { return }
        var values = phases
        values.append(("收尾", (now - previous) * 1000))
        let detail = values.map { "\($0.0)=\(String(format: "%.1f", $0.1))毫秒" }.joined(separator: " ")
        Self.log.notice(
            "\(operation, privacy: .public) 总耗时=\(elapsed, privacy: .public)毫秒 数量=\(count, privacy: .public) \(detail, privacy: .public)"
        )
    }
}
