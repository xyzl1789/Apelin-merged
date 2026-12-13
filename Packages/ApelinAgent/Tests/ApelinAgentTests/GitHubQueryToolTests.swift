@testable import ApelinAgent
import enum ApelinProtocol.AgentToolName
import KWWKAI
import Testing

@Suite("GitHub 议题和拉取请求")
struct GitHubQueryToolTests {
    @Test
    func eachWriteAsksEvenAfterSessionAnswer() async throws {
        let writes: [(AgentToolName, JSONValue)] = [
            (.gitIssue, ["repository": "org/repo", "action": "comment", "number": 7, "body": "收到"]),
            (.gitIssue, ["repository": "org/repo", "action": "close", "number": 7]),
            (.gitIssue, ["repository": "org/repo", "action": "reopen", "number": 7]),
            (.gitIssue, ["repository": "org/repo", "action": "edit", "number": 7, "body": ""]),
            (.gitPullRequest, ["repository": "org/repo", "action": "create", "title": "标题", "head": "work", "base": "main", "draft": true]),
            (.gitPullRequest, ["repository": "org/repo", "action": "merge", "number": 7, "method": "squash"]),
            (.gitPullRequest, ["repository": "org/repo", "action": "close", "number": 7]),
            (.gitPullRequest, ["repository": "org/repo", "action": "review", "number": 7, "verdict": "requestChanges", "body": "请补测试"]),
        ]
        for mode in [ApprovalMode.confirm, .relaxed, .full] {
            let harness = try DigestApprovalTests.Harness(mode: mode)
            defer { harness.home.remove() }
            for (name, arguments) in writes {
                for _ in 0 ..< 2 {
                    let (_, asked) = try await harness.run(name, arguments, answering: .approve(.session))
                    let sent = await harness.backend.githubRequests.last
                    #expect(asked.count == 1)
                    #expect(asked.first?.allowsSessionScope == false)
                    let bound = try #require(sent)
                    #expect(asked.first?.detail == .githubWrite(bound))
                }
            }
            for name in [AgentToolName.gitIssue, .gitPullRequest] {
                #expect(!name.isProjectOnly)
                for action in ["list", "read"] {
                    let (_, asked) = try await harness.run(name, ["repository": "org/repo", "action": .string(action), "number": 7])
                    #expect(asked.isEmpty)
                }
            }
            await #expect(throws: ToolDeniedError.self) {
                _ = try await harness.run(.gitIssue, writes[0].1, answering: .deny(reason: "取消"))
            }
            #expect(await harness.backend.githubRequests.count == writes.count * 2 + 4)
        }
    }
}
