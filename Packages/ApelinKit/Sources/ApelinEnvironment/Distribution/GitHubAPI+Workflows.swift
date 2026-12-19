import ApelinProtocol
import Foundation

/// GitHub Actions on one repository: the workflows it has, the runs they
/// made, and a `workflow_dispatch` run the user asked for (`git_workflows`).
/// Nothing here touches a project's work tree: a workflow's code is fetched
/// by GitHub's runners, not by libgit2.
extension GitHubAPI {
    struct WorkflowRow: Decodable, Sendable {
        let id: Int
        let name: String
        let path: String
        let state: String
        let htmlURL: String?

        enum CodingKeys: String, CodingKey {
            case id, name, path, state
            case htmlURL = "html_url"
        }
    }

    private struct WorkflowList: Decodable, Sendable {
        let workflows: [WorkflowRow]
    }

    struct WorkflowRunRow: Decodable, Sendable {
        let id: Int
        let name: String?
        /// GitHub calls the run's title `display_title`; older answers
        /// carry only the head commit's message.
        let displayTitle: String?
        let status: String?
        let conclusion: String?
        let event: String?
        let headBranch: String?
        let headSHA: String?
        let htmlURL: String?
        let createdAt: String?
        let updatedAt: String?

        var title: String? { displayTitle ?? name }

        enum CodingKeys: String, CodingKey {
            case id, name, status, conclusion, event
            case displayTitle = "display_title"
            case headBranch = "head_branch"
            case headSHA = "head_sha"
            case htmlURL = "html_url"
            case createdAt = "created_at"
            case updatedAt = "updated_at"
        }
    }

    private struct WorkflowRunList: Decodable, Sendable {
        let workflowRuns: [WorkflowRunRow]

        enum CodingKeys: String, CodingKey {
            case workflowRuns = "workflow_runs"
        }
    }

    /// Every workflow the repository has, active or disabled. GitHub pages
    /// them 100 at a time and a repository rarely holds more, so one page is
    /// taken and the first page is what a person reads.
    func workflows(_ fullName: String) async throws -> [WorkflowRow] {
        let answer = try await send(
            "GET",
            "/repos/\(fullName)/actions/workflows?per_page=100",
            as: WorkflowList.self,
        )
        return answer.workflows
    }

    /// Recent runs, newest first: the workflow's when `workflow` names one
    /// (its file name or numeric id), and one branch's when `branch` does.
    func workflowRuns(
        _ fullName: String,
        workflow: String?,
        branch: String?,
        limit: Int,
    ) async throws -> [WorkflowRunRow] {
        var path = "/repos/\(fullName)/actions/runs?per_page=\(limit)"
        if let workflow, let escaped = workflow.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
            path += "&workflow_id=\(escaped)"
        }
        if let branch, let escaped = branch.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&branch=\(escaped)"
        }
        let answer = try await send("GET", path, as: WorkflowRunList.self)
        return answer.workflowRuns
    }

    /// Starts `workflow` on `ref` with `inputs`. GitHub answers 204 without a
    /// body and starts the run asynchronously: the run appears among `runs`
    /// a moment later, and an answer of 204 is all “accepted” means here.
    func dispatchWorkflow(
        _ fullName: String,
        workflow: String,
        ref: String,
        inputs: [String: String]?,
    ) async throws {
        guard let escaped = workflow.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            throw ApelinError(.badRequest, "工作流名无法放进请求地址。")
        }
        var body: [String: Any] = ["ref": ref]
        if let inputs, !inputs.isEmpty {
            body["inputs"] = inputs
        }
        try await sendExpectingNothing(
            "POST",
            "/repos/\(fullName)/actions/workflows/\(escaped)/dispatches",
            body: body,
        )
    }
}