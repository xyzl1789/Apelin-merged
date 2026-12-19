import Foundation

/// Forking a repository to the user's own GitHub account or an organization
/// they name (`git_fork_repository`), with the github.com sign-in from
/// Settings ▸ Git. A fork under the user's account outlives the conversation,
/// so the agent asks before each one.
public struct ForkRepositoryRequest: OperationRequest, Hashable {
    public typealias Response = ForkRepositoryResponse
    public static let operation = AppOperation.gitRepositoryFork

    /// `owner/name`, as the user named it.
    public var repository: String
    /// The organization to fork into; nil forks to the user's own account.
    public var organization: String?
    /// The fork's name, when it should differ from the source's.
    public var name: String?
    /// Fork only the default branch.
    public var defaultBranchOnly: Bool?

    public init(repository: String, organization: String? = nil, name: String? = nil, defaultBranchOnly: Bool? = nil) {
        self.repository = repository
        self.organization = organization
        self.name = name
        self.defaultBranchOnly = defaultBranchOnly
    }

    public var problem: String? {
        guard GitHubName.isFullName(repository) else {
            return "请按 owner/name 指定仓库，例如 octocat/hello-world。"
        }
        if let organization, !GitHubName.isLogin(organization) {
            return "组织名须为 GitHub 登录名：字母、数字和单个连字符，最多 39 个字符。"
        }
        if let name, !GitHubName.isRepository(name) {
            return "fork 名可用字母、数字、连字符、下划线和句点，最多 100 个字符。"
        }
        return nil
    }
}

public struct ForkRepositoryResponse: Codable, Sendable, Equatable {
    public var fullName: String
    public var url: String
    public var cloneURL: String
    public var defaultBranch: String?
    public var isPrivate: Bool

    public init(fullName: String, url: String, cloneURL: String, defaultBranch: String? = nil, isPrivate: Bool) {
        self.fullName = fullName
        self.url = url
        self.cloneURL = cloneURL
        self.defaultBranch = defaultBranch
        self.isPrivate = isPrivate
    }
}

/// One comment posted on a GitHub issue under the user's account
/// (`git_comment_issue`), with the sign-in from Settings ▸ Git. Every comment
/// is public where the repository is, so the agent asks before each one,
/// showing the repository, the number and the whole text.
public struct CommentIssueRequest: OperationRequest, Hashable {
    public typealias Response = CommentIssueResponse
    public static let operation = AppOperation.gitIssueComment

    /// `owner/name`, as the user named it.
    public var repository: String
    /// The issue's number.
    public var number: Int
    /// The comment's text, which GitHub takes as Markdown.
    public var body: String

    public init(repository: String, number: Int, body: String) {
        self.repository = repository
        self.number = number
        self.body = body
    }

    public var problem: String? {
        guard GitHubName.isFullName(repository) else {
            return "请按 owner/name 指定仓库，例如 octocat/hello-world。"
        }
        guard (1 ... 2_147_483_647).contains(number) else { return "议题编号须为正整数。" }
        if body.utf8.count > 65536 || body.utf8.contains(0) { return "评论正文不得含空字符或超过 64 KB。" }
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "评论正文不能为空。" }
        if let reason = FeedbackRules.privateData(in: body) {
            return "请先移除要发送的私密信息。\(reason)"
        }
        return nil
    }
}

public struct CommentIssueResponse: Codable, Sendable, Equatable {
    public var repository: String
    public var issueNumber: Int
    /// GitHub's id for the comment.
    public var id: Int?
    /// The comment's own page, which the user opens.
    public var url: String

    public init(repository: String, issueNumber: Int, id: Int? = nil, url: String) {
        self.repository = repository
        self.issueNumber = issueNumber
        self.id = id
        self.url = url
    }
}

public extension ApelinService {
    func gitForkRepository(_ request: ForkRepositoryRequest) async throws -> ForkRepositoryResponse {
        try await send(request)
    }

    func gitCommentIssue(_ request: CommentIssueRequest) async throws -> CommentIssueResponse {
        try await send(request)
    }
}