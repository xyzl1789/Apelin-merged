import ApelinProtocol
import Foundation

/// 纯同步算法：每次 await 后重读当前期望，不把旧回执当作最新改名的确认。
/// 传输超时并不代表服务器没处理；后续请求的 CAS 使旧请求无法倒退标题。
enum ChatNoticeTitleSync {
    @MainActor
    static func synchronize(
        sessionID: String,
        desired: () -> String?,
        send: (AgentSetTitleRequest) async throws -> AgentSetTitleResponse
    ) async throws -> String? {
        var state = try await send(AgentSetTitleRequest(sessionID: sessionID))
        // 外部连接故障／版本争用留给正常对账重试，不自旋也不重开会话。
        for _ in 0 ..< 8 {
            try Task.checkCancellation()
            guard let title = desired() else { return nil }
            // 读到相同文字仍须 CAS 建立屏障，旧超时写入可能尚未送达。
            state = try await send(AgentSetTitleRequest(sessionID: sessionID, title: title,
                                                       expectedRevision: state.revision))
            if state.applied, desired() == title, state.title == title { return title }
        }
        return nil
    }
}
