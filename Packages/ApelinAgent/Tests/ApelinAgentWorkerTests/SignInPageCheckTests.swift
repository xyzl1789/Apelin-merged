@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import Testing

@Suite("登录网页拒绝检查")
struct SignInPageCheckTests {
    private static let page = URL(string: "https://www.trae.cn/authorization?client_id=synthetic&code_challenge=synthetic")!
    private static let refusal = SignInPageCheck.Reply(status: 403, contentType: "application/octet-stream", prefix: "抱歉，您当前区域不支持访问")

    @Test func `只有明确403文件类型区域拒绝才阻止打开`() {
        #expect(SignInPageCheck.isRegionDenial(Self.refusal))
        #expect(SignInPageCheck.isRegionDenial(.init(status: 403, contentType: "Application/Octet-Stream; charset=utf-8", prefix: Self.refusal.prefix)))
        #expect(!SignInPageCheck.isRegionDenial(.init(status: 200, contentType: "application/octet-stream", prefix: Self.refusal.prefix)))
        #expect(!SignInPageCheck.isRegionDenial(.init(status: 403, contentType: "text/html", prefix: Self.refusal.prefix)))
        #expect(!SignInPageCheck.isRegionDenial(.init(status: 403, contentType: "application/octet-stream", prefix: "ordinary refusal")))
    }

    @Test func `区域拒绝成为可读错误且不包含授权查询`() async {
        do {
            try await SignInPageCheck.validate(provider: .trae, url: Self.page, probe: { _ in Self.refusal })
            Issue.record("区域拒绝未中止展示")
        } catch let error as ApelinError {
            #expect(error.message.contains("当前网络区域"))
            #expect(!error.message.contains("code_challenge"))
        } catch { Issue.record("错误类型不正确") }
    }

    @Test func `正常页面与探测失败保持原登录流程`() async throws {
        try await SignInPageCheck.validate(provider: .trae, url: Self.page, probe: { _ in
            .init(status: 200, contentType: "text/html", prefix: "")
        })
        try await SignInPageCheck.validate(provider: .trae, url: Self.page, probe: { _ in
            throw URLError(.timedOut)
        })
    }

    @Test func `取消不被探测降级吞掉`() async {
        await #expect(throws: CancellationError.self) {
            try await SignInPageCheck.validate(provider: .trae, url: Self.page, probe: { _ in throw CancellationError() })
        }
    }

    @Test func `其他服务商与非官方地址完全不探测`() async throws {
        for (provider, address) in [(AgentProvider.workBuddyAI, Self.page.absoluteString), (.traeIntl, Self.page.absoluteString),
                                    (.trae, "https://example.invalid/authorization"), (.trae, "https://www.trae.cn/other"),
                                    (.trae, "http://www.trae.cn/authorization"), (.trae, "https://www.trae.cn:444/authorization")] {
            try await SignInPageCheck.validate(provider: provider, url: URL(string: address)!, probe: { _ in
                Issue.record("不应探测其他入口")
                return Self.refusal
            })
        }
    }

    @Test func `网页拒绝不发authorize事件也不启动回调等待`() async {
        let recorder = SignInRecorder()
        let run = SignInRun(taskID: TaskID("refused-page"), provider: .trae, method: .browser)
        let presenter = SignInPresenter(signIn: run, reporter: recorder.reporter, validatePage: { provider, page in
            try await SignInPageCheck.validate(provider: provider, url: page, probe: { _ in Self.refusal })
        })
        await #expect(throws: ApelinError.self) {
            _ = try await presenter.run(Self.page) {
                Issue.record("拒绝页面不应进入回调等待")
                return true
            }
        }
        #expect(recorder.events.isEmpty)
    }

    @Test func `网页检查后再次确认取消防止迟到事件打开浏览器`() async {
        let recorder = SignInRecorder()
        let run = SignInRun(taskID: TaskID("cancelled-page"), provider: .trae, method: .browser)
        let presenter = SignInPresenter(signIn: run, reporter: recorder.reporter, validatePage: { _, _ in run.cancel() })
        await #expect(throws: CancellationError.self) {
            _ = try await presenter.run(Self.page) { true }
        }
        #expect(recorder.events.isEmpty)
    }
}
