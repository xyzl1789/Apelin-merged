import ApelinProtocol
import Foundation

/// A repository's GitHub Actions, read or started by the agent
/// (`git_workflows`), with the github.com sign-in the user made in
/// Settings ▸ Git. `list` and `runs` read; `run` starts a workflow on
/// GitHub, which the agent asks about every time before it gets here.
public struct GitHubWorkflowService: Sendable {
    let credentials: any GitCredentialStore
    /// GitHub's API; a test answers for it.
    var exchange: GitHubAPI.Exchange = GitHubAPI.live

    public init(credentials: any GitCredentialStore) {
        self.credentials = credentials
    }

    public func query(_ request: WorkflowQueryRequest) async throws -> WorkflowQueryResponse {
        if let problem = request.problem {
            throw ApelinError(.badRequest, problem)
        }
        let api = try GitHubAPI.signedIn(credentials, exchange: exchange)
        switch request.action {
        case .list:
            let rows = try await api.workflows(request.repository)
            return WorkflowQueryResponse(
                repository: request.repository,
                workflows: rows.map {
                    WorkflowSummary(id: $0.id, name: $0.name, path: $0.path, state: $0.state, url: $0.htmlURL)
                },
            )
        case .runs:
            let rows = try await api.workflowRuns(
                request.repository,
                workflow: request.workflow,
                branch: request.branch,
                limit: request.limit ?? 20,
            )
            return WorkflowQueryResponse(repository: request.repository, runs: rows.map(Self.summary))
        case .run:
            guard let workflow = request.workflow, let ref = request.ref else {
                throw ApelinError(.badRequest, "触发工作流须指定工作流与分支或标签。")
            }
            try await api.dispatchWorkflow(
                request.repository,
                workflow: workflow,
                ref: ref,
                inputs: request.inputs,
            )
            return WorkflowQueryResponse(
                repository: request.repository,
                dispatched: true,
                message: "GitHub 已接受 \(workflow) 在 \(ref) 上的运行请求；运行记录稍后才出现，可用 runs 查看。",
            )
        }
    }

    private static func summary(_ row: GitHubAPI.WorkflowRunRow) -> WorkflowRunSummary {
        WorkflowRunSummary(
            id: row.id,
            name: row.name,
            title: row.title,
            status: row.status,
            conclusion: row.conclusion,
            event: row.event,
            branch: row.headBranch,
            commit: row.headSHA,
            url: row.htmlURL,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
        )
    }
}