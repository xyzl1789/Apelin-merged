import Foundation

/// A repository's issues, as the agent reads them (`git_issue`).
///
/// Issues and pull requests are not git: nothing about them crosses the git
/// protocol libgit2 speaks, so these operations go to GitHub's REST API with
/// the github.com sign-in from Settings ▸ Git (`GitHubAPI`). Reading changes
/// nothing, so there is no approval to spend; what a request must carry is
/// checked here, before GitHub is asked (`problem`).
public struct IssueQueryRequest: OperationRequest, Hashable {
    public typealias Response = IssueQueryResponse
    public static let operation = AppOperation.gitIssue

    public enum Action: String, Codable, Sendable, CaseIterable {
        /// The repository's issues, most recently updated first.
        case list
        /// One issue by its number.
        case read
        /// A comment added to one issue.
        case comment
        /// One issue closed.
        case close
        /// One issue reopened.
        case reopen
        /// Its title, its body or both replaced.
        case edit
    }

    /// `owner/name`, as the user named it.
    public var repository: String
    public var action: Action
    /// `read`, `comment`, `close` and `reopen`: the issue's number.
    public var number: Int?
    /// `list`: open, closed or all. Default open.
    public var state: String?
    /// `list`: at most this many, from 1 to 100. Default 20.
    public var limit: Int?
    /// `comment`: the comment's text, which GitHub takes as Markdown.
    public var body: String?
    /// `edit`: the issue's new title; nil keeps the one it has.
    public var title: String?

    public init(
        repository: String,
        action: Action,
        number: Int? = nil,
        state: String? = nil,
        limit: Int? = nil,
        body: String? = nil,
        title: String? = nil,
    ) {
        self.repository = repository
        self.action = action
        self.number = number
        self.state = state
        self.limit = limit
        self.body = body
        self.title = title
    }

    public var isWrite: Bool { action != .list && action != .read }

    /// 宿主和 Worker 在审批与发送请求前分别检查。
    public var problem: String? {
        guard GitHubName.isFullName(repository) else {
            return "请按 owner/name 格式指定 GitHub 仓库。"
        }
        if let number, !(1 ... 2_147_483_647).contains(number) { return "请输入有效的正整数编号。" }
        if let title, !GitHubQueryText.validTitle(title) { return "标题须为非空单行，最多 256 个字符。" }
        if let body, body.utf8.count > 65536 || body.utf8.contains(0) { return "正文不得含空字符或超过 64 KB。" }
        if isWrite, let reason = FeedbackRules.privateData(in: [title, body].compactMap { $0 }.joined(separator: "\n")) {
            return "请先移除要发送的私密信息。\(reason)"
        }
        switch action {
        case .list:
            if let state, !["open", "closed", "all"].contains(state) {
                return "状态须为 open、closed 或 all。"
            }
            if let limit, !(1 ... 100).contains(limit) {
                return "数量须为 1 到 100 的整数。"
            }
        case .read, .close, .reopen:
            guard let number, number > 0 else {
                return "请提供议题编号。"
            }
        case .comment:
            guard let number, number > 0 else {
                return "请提供议题编号。"
            }
            let text = body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else {
                return "评论内容不能为空。"
            }
        case .edit:
            guard let number, number > 0 else {
                return "请提供议题编号。"
            }
            guard title != nil || body != nil else {
                return "请提供新标题或正文。"
            }
        }
        return nil
    }
}

/// One issue, without its comments.
public struct IssueSummary: Codable, Sendable, Hashable, Equatable {
    public var number: Int
    public var title: String
    /// open or closed.
    public var state: String
    /// Its page on GitHub.
    public var url: String
    /// The login that opened it; nil once that account is gone.
    public var author: String?
    /// Its body; present for a read, absent in a list.
    public var body: String?
    /// To GitHub a pull request is an issue too, which this marks.
    public var isPullRequest: Bool
    /// How many comments it has.
    public var comments: Int?

    public init(
        number: Int,
        title: String,
        state: String,
        url: String,
        author: String? = nil,
        body: String? = nil,
        isPullRequest: Bool = false,
        comments: Int? = nil,
    ) {
        self.number = number
        self.title = title
        self.state = state
        self.url = url
        self.author = author
        self.body = body
        self.isPullRequest = isPullRequest
        self.comments = comments
    }
}

public struct IssueQueryResponse: Codable, Sendable, Equatable {
    /// `owner/name`, as the request named it.
    public var repository: String
    /// `list`: the issues, newest first.
    public var issues: [IssueSummary]?
    /// `read`, `comment`, `close` and `reopen`: the issue as it stands.
    public var issue: IssueSummary?
    /// `comment`: the comment's page on GitHub.
    public var commentURL: String?

    public init(
        repository: String,
        issues: [IssueSummary]? = nil,
        issue: IssueSummary? = nil,
        commentURL: String? = nil,
    ) {
        self.repository = repository
        self.issues = issues
        self.issue = issue
        self.commentURL = commentURL
    }
}

/// 拉取请求的查询与修改均经 GitHub API。
public struct PullRequestQueryRequest: OperationRequest, Hashable {
    public typealias Response = PullRequestQueryResponse
    public static let operation = AppOperation.gitPullRequest

    public enum Action: String, Codable, Sendable, CaseIterable {
        /// The repository's pull requests, most recently updated first.
        case list
        /// One pull request by its number.
        case read
        /// A pull request from `head` into `base`.
        case create
        /// One pull request merged on GitHub.
        case merge
        /// One pull request closed without merging.
        case close
        /// A review left on one: approve, request changes or comment.
        case review
    }

    /// `owner/name`, as the user named it.
    public var repository: String
    public var action: Action
    /// `read` and `merge`: the pull request's number.
    public var number: Int?
    /// `list`: open, closed or all. Default open.
    public var state: String?
    /// `list`: at most this many, from 1 to 100. Default 20.
    public var limit: Int?
    /// `create`: its title.
    public var title: String?
    /// `create`: its body, Markdown.
    public var body: String?
    /// `create`: the branch it comes from, `owner:branch` for a fork.
    public var head: String?
    /// `create`: the branch it merges into.
    public var base: String?
    /// `create`: opened as a draft.
    public var draft: Bool?
    /// `merge`: merge, squash or rebase. Default merge.
    public var method: String?
    /// `review`: approve, requestChanges or comment.
    public var verdict: String?

    public init(
        repository: String,
        action: Action,
        number: Int? = nil,
        state: String? = nil,
        limit: Int? = nil,
        title: String? = nil,
        body: String? = nil,
        head: String? = nil,
        base: String? = nil,
        draft: Bool? = nil,
        method: String? = nil,
        verdict: String? = nil,
    ) {
        self.repository = repository
        self.action = action
        self.number = number
        self.state = state
        self.limit = limit
        self.title = title
        self.body = body
        self.head = head
        self.base = base
        self.draft = draft
        self.method = method
        self.verdict = verdict
    }

    public var isWrite: Bool { action != .list && action != .read }

    /// 宿主和 Worker 在审批与发送请求前分别检查。
    public var problem: String? {
        guard GitHubName.isFullName(repository) else {
            return "请按 owner/name 格式指定 GitHub 仓库。"
        }
        if let number, !(1 ... 2_147_483_647).contains(number) { return "请输入有效的正整数编号。" }
        if let title, !GitHubQueryText.validTitle(title) { return "标题须为非空单行，最多 256 个字符。" }
        if let body, body.utf8.count > 65536 || body.utf8.contains(0) { return "正文不得含空字符或超过 64 KB。" }
        if isWrite, let reason = FeedbackRules.privateData(in: [title, body].compactMap { $0 }.joined(separator: "\n")) {
            return "请先移除要发送的私密信息。\(reason)"
        }
        switch action {
        case .list:
            if let state, !["open", "closed", "all"].contains(state) {
                return "状态须为 open、closed 或 all。"
            }
            if let limit, !(1 ... 100).contains(limit) {
                return "数量须为 1 到 100 的整数。"
            }
        case .read:
            guard let number, number > 0 else {
                return "请提供拉取请求编号。"
            }
        case .create:
            guard title != nil, let head, let base, [head, base].allSatisfy({
                !$0.isEmpty && $0.utf8.count <= 1024 && $0.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
                    && $0.rangeOfCharacter(from: .controlCharacters) == nil
            }) else { return "创建拉取请求需要标题、来源分支和目标分支。" }
        case .merge:
            guard let number, number > 0 else {
                return "请提供拉取请求编号。"
            }
            if let method, !["merge", "squash", "rebase"].contains(method) {
                return "合并方式须为 merge、squash 或 rebase。"
            }
        case .close:
            guard let number, number > 0 else {
                return "请提供拉取请求编号。"
            }
        case .review:
            guard let number, number > 0 else {
                return "请提供拉取请求编号。"
            }
            guard let verdict, ["approve", "requestChanges", "comment"].contains(verdict) else {
                return "评审意见须为 approve、requestChanges 或 comment。"
            }
            if verdict != "approve", (body ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "评论或请求修改时须提供评审内容。"
            }
        }
        return nil
    }
}

/// One pull request's shape and state, never its diff.
public struct PullRequestSummary: Codable, Sendable, Hashable, Equatable {
    public var number: Int
    public var title: String
    /// open, closed or merged.
    public var state: String
    /// Its page on GitHub.
    public var url: String
    /// The login that opened it; nil once that account is gone.
    public var author: String?
    /// Its body; present for a read, absent in a list.
    public var body: String?
    /// The branch it would merge: `owner:branch` for one from a fork.
    public var head: String
    /// The branch it merges into.
    public var base: String
    public var draft: Bool
    public var merged: Bool

    public init(
        number: Int,
        title: String,
        state: String,
        url: String,
        author: String? = nil,
        body: String? = nil,
        head: String,
        base: String,
        draft: Bool = false,
        merged: Bool = false,
    ) {
        self.number = number
        self.title = title
        self.state = state
        self.url = url
        self.author = author
        self.body = body
        self.head = head
        self.base = base
        self.draft = draft
        self.merged = merged
    }
}

public struct PullRequestQueryResponse: Codable, Sendable, Equatable {
    /// `owner/name`, as the request named it.
    public var repository: String
    /// `list`: the pull requests, newest first.
    public var pullRequests: [PullRequestSummary]?
    /// `read`, `create` and `merge`: the pull request as it stands.
    public var pullRequest: PullRequestSummary?
    /// `merge`: whether GitHub merged it.
    public var merged: Bool?
    /// `merge`: GitHub's own words about the merge.
    public var message: String?

    public init(
        repository: String,
        pullRequests: [PullRequestSummary]? = nil,
        pullRequest: PullRequestSummary? = nil,
        merged: Bool? = nil,
        message: String? = nil,
    ) {
        self.repository = repository
        self.pullRequests = pullRequests
        self.pullRequest = pullRequest
        self.merged = merged
        self.message = message
    }
}

public extension ApelinService {
    func gitIssue(_ request: IssueQueryRequest) async throws -> IssueQueryResponse {
        try await send(request)
    }

    func gitPullRequest(_ request: PullRequestQueryRequest) async throws -> PullRequestQueryResponse {
        try await send(request)
    }
}

private enum GitHubQueryText {
    static func validTitle(_ title: String) -> Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title.count <= 256
            && title.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}
