import Foundation

/// 只使用临时本地文件；真正的 iCloud 下载与安全作用域仍需安装后手动验收。
@main
enum SecurityScopedFileReaderCheck {
    enum SyntheticFailure: Error { case expected }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-file-read-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("测试文件.txt")
        try "完整的文件内容".write(to: file, atomically: true, encoding: .utf8)
        let content = try await SecurityScopedFileReader.coordinateRead(at: file) { local in
            try String(contentsOf: local, encoding: .utf8)
        }
        precondition(content == "完整的文件内容", "协调读取不能截断或改变文本")
        do {
            let _: Bool = try await SecurityScopedFileReader.coordinateRead(at: file) { _ in
                throw SyntheticFailure.expected
            }
            preconditionFailure("读取回调的失败必须传递给调用方")
        } catch SyntheticFailure.expected {}
        do {
            let _: Bool = try await SecurityScopedFileReader.coordinateRead(at: root.appendingPathComponent("missing")) { local in
                _ = try Data(contentsOf: local)
                return true
            }
            preconditionFailure("缺失的文件不能被当成读取成功")
        } catch {}

        let gate = StartGate()
        let cancelled = Task {
            await gate.wait()
            return try await SecurityScopedFileReader.coordinateRead(at: file) { _ -> Bool in
                preconditionFailure("已取消的读取不能执行回调")
            }
        }
        cancelled.cancel()
        await gate.open()
        do {
            _ = try await cancelled.value
            preconditionFailure("已取消的读取必须抛出取消错误")
        } catch is CancellationError {}
        print("通过：文件协调读取、回调错误、缺失文件和预先取消")
    }

    private actor StartGate {
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiter = $0 }
        }

        func open() {
            isOpen = true
            waiter?.resume()
            waiter = nil
        }
    }
}
