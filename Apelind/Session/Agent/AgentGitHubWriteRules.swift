import ApelinCore
import ApelinProtocol

/// 只接受当前会话内与工具及完整请求一致的一次授权。标题和正文分别编码，
/// 保留未提供、空字符串与草稿状态的区别，避免两个工具共用 close 授权。
enum AgentGitHubWriteRules {
    private static func covers(_ query: some Encodable, tool: AgentToolName, asked: JSONValue) -> Bool {
        guard asked["tool"]?.stringValue == tool.rawValue,
              let write = asked["detail"]?["githubWrite"],
              let approved = try? JSONCoding.encode(write),
              let requested = try? JSONCoding.encode(query)
        else { return false }
        return approved == requested
    }

    static func authorize(_ issue: IssueQueryRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        if let problem = issue.problem { return ApelinError(.badRequest, problem) }
        guard issue.isWrite else { return nil }
        return await spend(session: session, registry: registry) { covers(issue, tool: .gitIssue, asked: $0) }
    }

    static func authorize(_ pull: PullRequestQueryRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        if let problem = pull.problem { return ApelinError(.badRequest, problem) }
        guard pull.isWrite else { return nil }
        return await spend(session: session, registry: registry) { covers(pull, tool: .gitPullRequest, asked: $0) }
    }

    static func authorize(_ workflows: WorkflowQueryRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        if let problem = workflows.problem { return ApelinError(.badRequest, problem) }
        guard workflows.isWrite else { return nil }
        return await spend(session: session, registry: registry) { covers(workflows, tool: .gitWorkflows, asked: $0) }
    }

    static func authorize(_ fork: ForkRepositoryRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        if let problem = fork.problem { return ApelinError(.badRequest, problem) }
        return await spend(session: session, registry: registry) { covers(fork, tool: .gitForkRepository, asked: $0) }
    }

    static func authorize(_ comment: CommentIssueRequest, session: String?, registry: TaskRegistry) async -> ApelinError? {
        if let problem = comment.problem { return ApelinError(.badRequest, problem) }
        return await spend(session: session, registry: registry) { covers(comment, tool: .gitCommentIssue, asked: $0) }
    }

    private static func spend(
        session: String?,
        registry: TaskRegistry,
        covers: (JSONValue) -> Bool
    ) async -> ApelinError? {
        guard let session, let entry = await AgentSessionTable.shared.entry(session),
              let task = await registry.record(entry.task.taskID), !task.state.isTerminal,
              await AgentApprovals.spend(entry: entry, registry: registry, covers: covers)
        else {
            return ApelinError(.denied, "本次 GitHub 修改需要单独批准。")
        }
        return nil
    }
}
