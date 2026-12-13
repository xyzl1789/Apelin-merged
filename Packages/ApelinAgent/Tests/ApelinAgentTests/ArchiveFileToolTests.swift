@testable import ApelinAgent
import ApelinProtocol
import Foundation
import Testing

@Suite("附件解压工具的项目路径")
struct ArchiveFileToolTests {
    @Test
    func `归档路径和目标都必须留在项目内且目标不存在`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        try home.write("Attachments/a.zip", "archive")
        try home.write("existing/note.txt", "kept")
        let files = try ProjectFileTools(root: ScopedRoot(home.projectURL))
        let paths = try files.archiveToExtract(["path": "Attachments/a.zip", "destination": "deep/unpacked"])
        #expect(paths.path == "Attachments/a.zip" && paths.destination == "deep/unpacked")
        for path in ["../outside.zip", "/tmp/a.zip", "a\0.zip"] {
            #expect(throws: (any Error).self) {
                _ = try files.archiveToExtract(["path": .string(path), "destination": "out"])
            }
        }
        for destination in ["existing", "existing/note.txt", "../out", ".git/hooks"] {
            #expect(throws: (any Error).self) {
                _ = try files.archiveToExtract(["path": "Attachments/a.zip", "destination": .string(destination)])
            }
        }
        #expect(try home.read("existing/note.txt") == "kept")
        #expect(AgentToolName.fileExtract.risk == .writeProject)
    }

    @Test
    func `计划模式拒绝附件解压而不请求宿主`() async throws {
        let harness = try DigestApprovalTests.Harness(mode: .relaxed)
        defer { harness.home.remove() }
        try harness.home.write("a.zip", "archive")
        await harness.runner.setRunMode(.plan)
        await #expect(throws: ToolDeniedError.self) {
            _ = try await harness.runner.run(
                .local(.fileExtract), toolCallID: "extract-in-plan",
                arguments: ["path": "a.zip", "destination": "out"], cancellation: nil, mcp: nil,
            )
        }
        #expect(!FileManager.default.fileExists(atPath: harness.home.projectURL.appendingPathComponent("out").path))
    }

    @Test
    func `解压结果列出三层目录且不展开第四层`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        try home.write("out/top.txt", "top")
        try home.write("out/first/second/visible.txt", "visible")
        try home.write("out/first/second/deeper/hidden.txt", "hidden")
        let files = try ProjectFileTools(root: ScopedRoot(home.projectURL))
        let answer = try files.extracted(.init(extracted: 6, skipped: 0), path: "a.zip", destination: "out")
        let listing = try files.list(["path": "out", "depth": 3])
        #expect(listing == "first/\n  second/\n    deeper/\n    visible.txt\ntop.txt")
        #expect(answer.components(separatedBy: "\n").dropFirst().joined(separator: "\n") == listing)
        #expect(!answer.contains("hidden.txt"))
    }

    @Test
    func `解压摘要有界且指出跳过Git条目`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        for index in 0 ..< 250 { try home.write("out/f\(index).txt", "x") }
        let files = try ProjectFileTools(root: ScopedRoot(home.projectURL))
        let answer = try files.extracted(.init(extracted: 250, skipped: 2), path: "a.zip", destination: "out")
        #expect(answer.contains("250 个条目") && answer.contains("已跳过 Git"))
        #expect(answer.contains("file_list"))
        #expect(answer.components(separatedBy: "\n").count <= 202)
    }
}
