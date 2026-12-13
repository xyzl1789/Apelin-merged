import ApelinCore
@testable import ApelinEnvironment
import ApelinProtocol
import Foundation
import XCTest

final class ProjectArchivesTests: XCTestCase {
    private func archive(
        _ entries: [ArchiveFixture.Entry], kind: ArchiveFixture.Kind = .zip,
        in root: URL, named name: String = "Attachments/5f0c",
    ) throws {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ArchiveFixture.write(entries, kind: kind, to: url)
    }

    private func extract(
        _ home: TemporaryHome, _ id: String, _ path: String = "Attachments/5f0c", to destination: String,
        limits: ArchiveExtractor.Limits? = nil,
    ) throws -> ArchiveExtractResult {
        var archives = ProjectArchives(layout: home.layout)
        if let limits { archives.extractor = ArchiveExtractor(limits: limits) }
        let staging = try home.layout.makeStaging("extract-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        return try archives.run(
            archives.prepare(.init(projectID: id, path: path, destination: destination)),
            staging: staging, reporter: .silent,
        )
    }

    private func refused(_ code: ApelinError.Code, _ body: () throws -> ArchiveExtractResult) {
        XCTAssertThrowsError(try body()) { XCTAssertEqual(($0 as? ApelinError)?.code, code) }
    }

    func testProjectAndTemporaryChatSkipGitEntries() throws {
        let home = try TemporaryHome(self)
        let chat = UUID().uuidString
        let roots = [
            "Hello": home.layout.data.projects.appendingPathComponent("Hello"),
            "temporary:" + chat: home.layout.data.root.appendingPathComponent("Temporary/" + chat),
        ]
        let entries = [
            ArchiveFixture.Entry(name: "src", directory: true),
            ArchiveFixture.Entry(name: "src/main.c", data: Data("int main;".utf8)),
            ArchiveFixture.Entry(name: "run.sh", data: Data("true".utf8), mode: 0o755),
            ArchiveFixture.Entry(name: "src/.git/hooks/pre-commit", data: Data("id".utf8), mode: 0o755),
            ArchiveFixture.Entry(name: ".GIT", data: Data("gitdir: elsewhere".utf8)),
        ]
        for (id, root) in roots {
            for kind in [ArchiveFixture.Kind.zip, .tarXZ, .tarZstd] {
                let path = "Attachments/\(kind)"
                let destination = "Unpacked/\(kind)"
                try archive(entries, kind: kind, in: root, named: path)
                XCTAssertEqual(try extract(home, id, path, to: destination), .init(extracted: 3, skipped: 2))
                let unpacked = root.appendingPathComponent(destination)
                XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: unpacked.path).sorted(), ["run.sh", "src", "src/main.c"])
                XCTAssertEqual(try String(contentsOf: unpacked.appendingPathComponent("src/main.c"), encoding: .utf8), "int main;")
                XCTAssertTrue(FileManager.default.isExecutableFile(atPath: unpacked.appendingPathComponent("run.sh").path))
            }
        }
        refused(.notFound) { try self.extract(home, "temporary:" + UUID().uuidString, to: "out") }
        refused(.notFound) { try self.extract(home, "temporary:../Projects/Hello", to: "out") }
    }

    func testSevenZipAndIPARecognizedByContent() throws {
        let home = try TemporaryHome(self)
        let root = home.layout.data.projects.appendingPathComponent("Hello")
        for (kind, path) in [(ArchiveFixture.Kind.sevenZip, "Attachments/no-extension"), (.zip, "Attachments/app.ipa")] {
            try archive([.init(name: "Payload/示例.txt", data: Data("archive".utf8))], kind: kind, in: root, named: path)
            let destination = kind == .zip ? "ipa" : "seven"
            XCTAssertEqual(try extract(home, "Hello", path, to: destination).extracted, 1)
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(destination + "/Payload/示例.txt"), encoding: .utf8), "archive")
        }
    }

    func testChineseWindowsZipNames() throws {
        let home = try TemporaryHome(self)
        let root = home.layout.data.projects.appendingPathComponent("Hello")
        let zip = root.appendingPathComponent("a.zip")
        try archive([.init(name: "QQQQ/QQQQ.txt", data: Data("x".utf8))], in: root, named: "a.zip")
        var bytes = try Data(contentsOf: zip)
        while let range = bytes.range(of: Data("QQQQ".utf8)) {
            bytes.replaceSubrange(range, with: [0xD6, 0xD0, 0xCE, 0xC4])
        }
        try bytes.write(to: zip)
        XCTAssertEqual(try extract(home, "Hello", "a.zip", to: "a").extracted, 1)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a/中文/中文.txt"), encoding: .utf8), "x")
    }

    func testRefusalsPublishNoPartialFolder() throws {
        let home = try TemporaryHome(self)
        let root = home.layout.data.projects.appendingPathComponent("Hello")
        try archive([.init(name: "a", data: Data("a".utf8))], in: root)
        try archive([.init(name: "a", data: Data("a".utf8)), .init(name: "../../escape", data: Data("x".utf8))], in: root, named: "evil.zip")
        try archive([.init(name: ".git/config", data: Data("x".utf8))], in: root, named: "repository.zip")
        try Data("plain text".utf8).write(to: root.appendingPathComponent("notes.txt"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("away").path, withDestinationPath: home.home.path)
        let before = try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted()
        refused(.conflict) { try self.extract(home, "Hello", to: "Attachments") }
        refused(.conflict) { try self.extract(home, "Hello", to: "notes.txt") }
        for destination in ["", ".", "../out", "/tmp/out", ".git", "sub/.Git/hooks"] {
            refused(.badRequest) { try self.extract(home, "Hello", to: destination) }
        }
        refused(.denied) { try self.extract(home, "Hello", to: "away/out") }
        refused(.notFound) { try self.extract(home, "Hello", "missing.zip", to: "out") }
        for path in ["Attachments", "notes.txt", "evil.zip", "repository.zip", "../Hello/evil.zip"] {
            refused(.badRequest) { try self.extract(home, "Hello", path, to: "deep/out") }
        }
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted(), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.layout.data.projects.appendingPathComponent("escape").path))
    }

    func testLimitsAndDirectorySymlinksFailBeforePublication() throws {
        let home = try TemporaryHome(self)
        let root = home.layout.data.projects.appendingPathComponent("Hello")
        try archive([.init(name: "a", data: Data("1234".utf8)), .init(name: "b", data: Data("x".utf8))], in: root)
        for limits in [ArchiveExtractor.Limits(maximumBytes: 2), .init(maximumEntries: 1)] {
            refused(.badRequest) { try self.extract(home, "Hello", to: "out", limits: limits) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("out").path))
        }
        try archive([.init(name: "away", symlink: home.home.path), .init(name: "away/escaped", data: Data("x".utf8))], in: root, named: "link.tar.xz")
        refused(.badRequest) { try self.extract(home, "Hello", "link.tar.xz", to: "out") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.home.appendingPathComponent("escaped").path))
    }

    func testWorkerProducesResultAndCleansStaging() async throws {
        let home = try TemporaryHome(self)
        let root = home.layout.data.projects.appendingPathComponent("Hello")
        try archive([.init(name: "a", data: Data("a".utf8))], in: root)
        let log = EventLog()
        let worker = EnvironmentWorker(layout: home.layout, backend: UnavailableToolchainBackend(), installer: FakeInstaller()) { _, kind, payload in log.append(kind, payload) }
        let request = try ChannelRequest(
            request: WireRequest(ArchiveExtractRequest(projectID: "Hello", path: "Attachments/5f0c", destination: "out")),
            descriptors: [], taskID: TaskID("extract"),
        )
        let (reply, _) = await worker.handle(request)
        XCTAssertNoThrow(try reply.result.get())
        for _ in 0 ..< 200 {
            if let raw = log.last(TaskEvent.stateKind)?["state"]?.stringValue, TaskState(rawValue: raw)?.isTerminal == true { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(log.last(TaskEvent.stateKind)?["state"]?.stringValue, TaskState.succeeded.rawValue)
        XCTAssertEqual(try log.last("result")?.decode(ArchiveExtractResult.self), .init(extracted: 1, skipped: 0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.layout.staging.appendingPathComponent("extract").path))
    }
}
