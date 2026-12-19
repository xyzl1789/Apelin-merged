import ApelinAgent
import ApelinProtocol

public extension ChannelHostBackend {
    func gitIssue(_ request: IssueQueryToolRequest) async throws -> IssueQueryToolResponse {
        do {
            return try await service.gitIssue(request.query)
        } catch let error as ApelinError {
            throw Self.githubQueryFailure(error)
        }
    }

    func gitPullRequest(_ request: PullRequestQueryToolRequest) async throws -> PullRequestQueryToolResponse {
        do {
            return try await service.gitPullRequest(request.query)
        } catch let error as ApelinError {
            throw Self.githubQueryFailure(error)
        }
    }

    func gitWorkflows(_ request: WorkflowQueryToolRequest) async throws -> WorkflowQueryToolResponse {
        do {
            return try await service.gitWorkflows(request.query)
        } catch let error as ApelinError {
            throw Self.githubQueryFailure(error)
        }
    }

    func gitForkRepository(_ request: ForkRepositoryToolRequest) async throws -> ForkRepositoryToolResponse {
        do {
            return try await service.gitForkRepository(request.query)
        } catch let error as ApelinError {
            throw Self.githubQueryFailure(error)
        }
    }

    func gitCommentIssue(_ request: CommentIssueToolRequest) async throws -> CommentIssueToolResponse {
        do {
            return try await service.gitCommentIssue(request.query)
        } catch let error as ApelinError {
            throw Self.githubQueryFailure(error)
        }
    }

    private static func githubQueryFailure(_ error: ApelinError) -> GitToolFailure {
        GitToolFailure(message: error.reason == .authenticationRequired
            ? "请先在「设置 → Git」中登录 GitHub，再重试。"
            : error.message)
    }
}
