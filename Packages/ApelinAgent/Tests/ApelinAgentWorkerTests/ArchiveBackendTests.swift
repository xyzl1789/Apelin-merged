import ApelinAgent
@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import Testing

@Suite("附件解压任务桥接")
struct ArchiveBackendTests {
    @Test
    func `只能向宿主发送自己的项目并等到成功终态`() async throws {
        let fixture = try Fixture()
        fixture.host.on(.archiveExtract, reply: TaskHandle(taskID: TaskID("extract"), kind: .environment))
        try fixture.host.on(.environmentAttach, reply: batch("extract", [
            ("result", ApelinCore.JSONValue(encoding: ArchiveExtractResult(extracted: 4, skipped: 2))),
            stateEvent(.succeeded),
        ]))
        let result = try await fixture.backend.extractArchive(path: "Attachments/a.zip", destination: "out")
        #expect(result == ArchiveExtractResult(extracted: 4, skipped: 2))
        let request = try #require(fixture.host.requests(ArchiveExtractRequest.self).first)
        #expect(request.projectID == fixture.project.id)
        #expect(request.path == "Attachments/a.zip" && request.destination == "out")
        #expect(fixture.host.requests.map(\.operation) == [.archiveExtract, .environmentAttach])
    }

    @Test
    func `失败或缺少结果不会报告成功`() async throws {
        for end in [TaskState.failed, .succeeded] {
            let fixture = try Fixture()
            fixture.host.on(.archiveExtract, reply: TaskHandle(taskID: TaskID("extract"), kind: .environment))
            fixture.host.on(.environmentAttach, reply: batch("extract", [stateEvent(end, "fixture")]))
            await #expect(throws: (any Error).self) {
                _ = try await fixture.backend.extractArchive(path: "a.zip", destination: "out")
            }
        }
    }
}
