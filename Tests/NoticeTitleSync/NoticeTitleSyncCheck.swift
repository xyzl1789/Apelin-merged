import ApelinProtocol
import Foundation

private struct TitleServer {
    var title: String? = "原名"
    var revision = UUID()
    var writes = 0

    mutating func send(_ request: AgentSetTitleRequest) -> AgentSetTitleResponse {
        guard let title = request.title else {
            return .init(title: self.title, revision: revision, applied: false)
        }
        guard request.expectedRevision == revision else {
            return .init(title: self.title, revision: revision, applied: false)
        }
        self.title = title
        revision = UUID()
        writes += 1
        return .init(title: title, revision: revision, applied: true)
    }
}

@main
private enum NoticeTitleSyncCheck {
    @MainActor
    static func main() async throws {
        var failures = 0
        var checks = 0
        func check(_ condition: Bool, _ message: String) {
            checks += 1
            if !condition { failures += 1; print("失败：\(message)") }
        }
        let session = UUID().uuidString
        var server = TitleServer()
        var desired: String? = "第一次改名"
        var sent: [String] = []
        let result = try await ChatNoticeTitleSync.synchronize(sessionID: session, desired: { desired }, send: { request in
            if let title = request.title {
                sent.append(title)
                let reply = server.send(request)
                if title == "第一次改名" { desired = "第二次改名" }
                return reply
            }
            return server.send(request)
        })
        check(result == "第二次改名" && server.title == result && sent == ["第一次改名", "第二次改名"], "旧回执到达后继续提交最新名称")

        desired = "读取期间改名"
        sent = []
        _ = try await ChatNoticeTitleSync.synchronize(sessionID: session, desired: { desired }, send: { request in
            if request.title == nil { desired = "读取后最新名" }
            if let title = request.title { sent.append(title) }
            return server.send(request)
        })
        check(server.title == "读取后最新名" && sent == ["读取后最新名"], "读取版本后重读最新期望")

        var conflicted = false
        desired = "版本争用后的终值"
        _ = try await ChatNoticeTitleSync.synchronize(sessionID: session, desired: { desired }, send: { request in
            if request.title != nil && !conflicted {
                conflicted = true
                server.revision = UUID()
            }
            return server.send(request)
        })
        check(conflicted && server.title == desired, "CAS冲突使用服务端版本再试")

        // 超时请求尚未送达，此刻读回的标题恰好等于读者改回的原名。
        let delayed = AgentSetTitleRequest(sessionID: session, title: "超时的旧名", expectedRevision: server.revision)
        let beforeFence = server.revision
        desired = server.title
        _ = try await ChatNoticeTitleSync.synchronize(sessionID: session, desired: { desired }, send: { server.send($0) })
        let late = server.send(delayed)
        check(beforeFence != server.revision && !late.applied && server.title == desired, "同名仍写入版本屏障，拒绝迟到超时请求")

        enum Disconnected: Error { case lostReply }
        desired = "回执丢失"
        do {
            _ = try await ChatNoticeTitleSync.synchronize(sessionID: session, desired: { desired }, send: { request in
                let reply = server.send(request)
                if request.title != nil { throw Disconnected.lostReply }
                return reply
            })
            check(false, "失联不能被报告成成功")
        } catch Disconnected.lostReply {
            check(server.title == "回执丢失", "服务器已保存但回执丢失")
        }
        desired = "重连终值"
        let reconnected = try await ChatNoticeTitleSync.synchronize(sessionID: session, desired: { desired }, send: { server.send($0) })
        check(reconnected == desired && server.title == desired, "重连从服务端版本继续，不依赖本地计数器")

        let priorWrites = server.writes
        desired = nil
        let removed = try await ChatNoticeTitleSync.synchronize(sessionID: session, desired: { desired }, send: { server.send($0) })
        check(removed == nil && server.writes == priorWrites, "删除或更换session后不提交旧目标")

        var calls = 0
        desired = "持续冲突"
        let bounded = try await ChatNoticeTitleSync.synchronize(sessionID: session, desired: { desired }, send: { request in
            calls += 1
            if request.title != nil { server.revision = UUID() }
            return server.send(request)
        })
        check(bounded == nil && calls == 9, "持续冲突有界退出，交给正常对账重试")

        var parent = ChatSummary.untitled(lastInteraction: Date(), projectName: "同项目")
        parent.rename(to: "父会话新名")
        var branch = ChatSummary.untitled(lastInteraction: Date(), projectName: "同项目")
        branch.title = "分支创建时旧名"
        branch.relationship = .branch
        branch.parentChatID = parent.id
        var derived = branch
        derived.id = UUID()
        derived.relationship = .derived
        derived.title = "派生会话独立名"
        let projected = ChatLineage.projected([parent, branch, derived])
        check(projected[1].title == "父会话新名" && branch.title == "分支创建时旧名", "分支标题使用投影而不覆盖落盘后备名称")
        check(projected[2].title == "派生会话独立名", "派生会话不继承父标题")
        parent.suggestTitle("迟到自动名")
        check(parent.title == "父会话新名", "手动标题优先于自动建议")
        print("通知标题同步：\(checks) 项，\(failures) 项失败")
        precondition(failures == 0)
    }
}
