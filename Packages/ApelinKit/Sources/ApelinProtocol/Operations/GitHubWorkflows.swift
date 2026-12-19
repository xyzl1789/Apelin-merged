import Foundation

/// A repository's GitHub Actions workflows (`git_workflows`): the workflows it
/// has, the runs they made, and the one run the user asked for. Workflows are
/// not git: they are GitHub's, and these calls go to its REST API with the
/// github.com sign-in from Settings ▸ Git (`GitHubAPI`).
///
/// `list` and `runs` change nothing, so no approval is spent; `run` starts a
/// workflow on GitHub, so it asks every time, the card naming the workflow,
/// the ref and the inputs.
public struct WorkflowQueryRequest: OperationRequest, Hashable {
    public typealias Response = WorkflowQueryResponse
    public static let operation = AppOperation.gitWorkflows

    public enum Action: String, Codable, Sendable, CaseIterable {
        /// The repository's workflows, each with its id, name, file and state.
        case list
        /// Recent runs, optionally filtered by workflow and branch.
        case runs
        /// One `workflow_dispatch` run on a ref.
        case run
    }

    /// `owner/name`, as the user named it.
    public var repository: String
    public var action: Action
    /// `run` and `runs`: the workflow's file name (`ci.yml`) or numeric id.
    public var workflow: String?
    /// `run`: the branch or tag it runs on.
    public var ref: String?
    /// `run`: `workflow_dispatch` inputs, as strings.
    public var inputs: [String: String]?
    /// `runs`: only runs of this branch.
    public var branch: String?
    /// `runs`: at most this many, from 1 to 100. Default 20.
    public var limit: Int?

    public init(
        repository: String,
        action: Action,
        workflow: String? = nil,
        ref: String? = nil,
        inputs: [String: String]? = nil,
        branch: String? = nil,
        limit: Int? = nil,
    ) {
        self.repository = repository
        self.action = action
        self.workflow = workflow
        self.ref = ref
        self.inputs = inputs
        self.branch = branch
        self.limit = limit
    }

    public var isWrite: Bool { action == .run }

    /// 宿主和 Worker 在审批与发送请求前分别检查。
    public var problem: String? {
        guard GitHubName.isFullName(repository) else {
            return "请按 owner/name 格式指定 GitHub 仓库。"
        }
        if let workflow, !Self.validWorkflow(workflow) {
            return "工作流须为文件名（如 ci.yml）或数字 id。"
        }
        switch action {
        case .list:
            if workflow != nil || ref != nil || branch != nil || limit != nil {
                return "列表只取仓库的工作流，不需要工作流名、分支或数量。"
            }
        case .runs:
            if ref != nil { return "查看运行记录不需要 ref，请用 branch 过滤。" }
            if let limit, !(1 ... 100).contains(limit) { return "数量须为 1 到 100 的整数。" }
            if let branch, branch.isEmpty || branch.count > 250 { return "分支名须为 1 到 250 个字符。" }
        case .run:
            guard let ref, !ref.isEmpty, ref.count <= 250 else {
                return "触发工作流须指定分支或标签（ref）。"
            }
            if let branch { _ = branch; return "触发工作流不需要 branch 过滤。" }
            if let inputs {
                if inputs.count > 10 { return "工作流输入最多 10 项。" }
                for (key, value) in inputs {
                    if key.isEmpty || key.count > 100 { return "输入名须为 1 到 100 个字符。" }
                    if value.utf8.count > 1024 { return "输入 \(key) 超过 1 KB。" }
                }
            }
        }
        return nil
    }

    private static func validWorkflow(_ workflow: String) -> Bool {
        guard !workflow.isEmpty, workflow.count <= 200,
              workflow.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        else { return false }
        if Int(workflow) != nil { return true }
        return workflow.hasSuffix(".yml") || workflow.hasSuffix(".yaml")
    }
}

public struct WorkflowQueryResponse: Codable, Sendable, Equatable {
    /// `owner/name`, as the request named it.
    public var repository: String
    /// `list`: the repository's workflows.
    public var workflows: [WorkflowSummary]?
    /// `runs`: the runs, newest first.
    public var runs: [WorkflowRunSummary]?
    /// `run`: that GitHub accepted the dispatch. GitHub answers 204 and
    /// starts the run asynchronously, so the run appears in `runs` later.
    public var dispatched: Bool?
    /// `run`: what GitHub said, or the sentence a person reads.
    public var message: String?

    public init(
        repository: String,
        workflows: [WorkflowSummary]? = nil,
        runs: [WorkflowRunSummary]? = nil,
        dispatched: Bool? = nil,
        message: String? = nil,
    ) {
        self.repository = repository
        self.workflows = workflows
        self.runs = runs
        self.dispatched = dispatched
        self.message = message
    }
}

public struct WorkflowSummary: Codable, Sendable, Hashable {
    public var id: Int
    public var name: String
    /// The file in the repository, e.g. `.github/workflows/ci.yml`.
    public var path: String
    /// `active`, `disabled_manually`, …
    public var state: String
    public var url: String?

    public init(id: Int, name: String, path: String, state: String, url: String? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.state = state
        self.url = url
    }
}

public struct WorkflowRunSummary: Codable, Sendable, Hashable {
    public var id: Int
    public var name: String?
    /// The run's title, often the commit message.
    public var title: String?
    /// `queued`, `in_progress` or `completed`.
    public var status: String?
    /// `success`, `failure`, `cancelled`, …; absent while it runs.
    public var conclusion: String?
    public var event: String?
    public var branch: String?
    public var commit: String?
    public var url: String?
    public var createdAt: String?
    public var updatedAt: String?

    public init(
        id: Int,
        name: String? = nil,
        title: String? = nil,
        status: String? = nil,
        conclusion: String? = nil,
        event: String? = nil,
        branch: String? = nil,
        commit: String? = nil,
        url: String? = nil,
        createdAt: String? = nil,
        updatedAt: String? = nil,
    ) {
        self.id = id
        self.name = name
        self.title = title
        self.status = status
        self.conclusion = conclusion
        self.event = event
        self.branch = branch
        self.commit = commit
        self.url = url
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public extension ApelinService {
    func gitWorkflows(_ request: WorkflowQueryRequest) async throws -> WorkflowQueryResponse {
        try await send(request)
    }
}