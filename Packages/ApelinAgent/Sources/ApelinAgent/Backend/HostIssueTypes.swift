import ApelinProtocol
import Foundation
import KWWKAI

/// 预审、调用宿主和请求 GitHub 都使用同一份强类型请求。
public struct IssueQueryToolRequest: Sendable {
    public let context: HostCallContext
    public let query: IssueQueryRequest

    public init(context: HostCallContext, query: IssueQueryRequest) {
        self.context = context
        self.query = query
    }
}

public struct PullRequestQueryToolRequest: Sendable {
    public let context: HostCallContext
    public let query: PullRequestQueryRequest

    public init(context: HostCallContext, query: PullRequestQueryRequest) {
        self.context = context
        self.query = query
    }
}

public typealias IssueQueryToolResponse = IssueQueryResponse
public typealias PullRequestQueryToolResponse = PullRequestQueryResponse

public struct WorkflowQueryToolRequest: Sendable {
    public let context: HostCallContext
    public let query: WorkflowQueryRequest

    public init(context: HostCallContext, query: WorkflowQueryRequest) {
        self.context = context
        self.query = query
    }
}

public typealias WorkflowQueryToolResponse = WorkflowQueryResponse

public struct ForkRepositoryToolRequest: Sendable {
    public let context: HostCallContext
    public let query: ForkRepositoryRequest

    public init(context: HostCallContext, query: ForkRepositoryRequest) {
        self.context = context
        self.query = query
    }
}

public typealias ForkRepositoryToolResponse = ForkRepositoryResponse

public struct CommentIssueToolRequest: Sendable {
    public let context: HostCallContext
    public let query: CommentIssueRequest

    public init(context: HostCallContext, query: CommentIssueRequest) {
        self.context = context
        self.query = query
    }
}

public typealias CommentIssueToolResponse = CommentIssueResponse

public extension AgentHostBackend {
    func gitForkRepository(_: ForkRepositoryToolRequest) async throws -> ForkRepositoryToolResponse {
        throw ToolDeniedError(message: "当前后端不支持 fork 仓库。")
    }

    func gitCommentIssue(_: CommentIssueToolRequest) async throws -> CommentIssueToolResponse {
        throw ToolDeniedError(message: "当前后端不支持评论议题。")
    }
}

public extension AgentHostBackend {
    func gitIssue(_: IssueQueryToolRequest) async throws -> IssueQueryToolResponse {
        throw ToolDeniedError(message: "当前后端不支持 GitHub 议题。")
    }

    func gitPullRequest(_: PullRequestQueryToolRequest) async throws -> PullRequestQueryToolResponse {
        throw ToolDeniedError(message: "当前后端不支持 GitHub 拉取请求。")
    }

    func gitWorkflows(_: WorkflowQueryToolRequest) async throws -> WorkflowQueryToolResponse {
        throw ToolDeniedError(message: "当前后端不支持 GitHub 工作流。")
    }
}

/// 通过同一解码入口构造预审和实际执行的请求。只读操作不生成写入授权。
public enum GitHubWriteApproval: Hashable, Sendable, Codable {
    case issue(IssueQueryRequest)
    case pull(PullRequestQueryRequest)
    case workflows(WorkflowQueryRequest)
    case fork(ForkRepositoryRequest)
    case comment(CommentIssueRequest)

    static func query(_ name: AgentToolName, arguments: KWWKAI.JSONValue) throws -> Self {
        let data = try JSONEncoder().encode(arguments)
        let decoder = JSONDecoder()
        switch name {
        case .gitIssue:
            guard let request = try? decoder.decode(IssueQueryRequest.self, from: data) else {
                throw ToolArgumentError("请检查议题操作、仓库名和参数类型。")
            }
            if let problem = request.problem { throw ToolArgumentError(problem) }
            return .issue(request)
        case .gitPullRequest:
            guard let request = try? decoder.decode(PullRequestQueryRequest.self, from: data) else {
                throw ToolArgumentError("请检查拉取请求操作、仓库名和参数类型。")
            }
            if let problem = request.problem { throw ToolArgumentError(problem) }
            return .pull(request)
        case .gitWorkflows:
            guard let request = try? decoder.decode(WorkflowQueryRequest.self, from: data) else {
                throw ToolArgumentError("请检查工作流操作、仓库名和参数类型。")
            }
            if let problem = request.problem { throw ToolArgumentError(problem) }
            return .workflows(request)
        case .gitForkRepository:
            guard let request = try? decoder.decode(ForkRepositoryRequest.self, from: data) else {
                throw ToolArgumentError("请检查仓库名、组织、fork 名与参数类型。")
            }
            if let problem = request.problem { throw ToolArgumentError(problem) }
            return .fork(request)
        case .gitCommentIssue:
            guard let request = try? decoder.decode(CommentIssueRequest.self, from: data) else {
                throw ToolArgumentError("请检查仓库名、议题编号与评论正文。")
            }
            if let problem = request.problem { throw ToolArgumentError(problem) }
            return .comment(request)
        default:
            throw ToolArgumentError("无效的 GitHub 工具。")
        }
    }

    var isWrite: Bool {
        switch self {
        case let .issue(request): return request.isWrite
        case let .pull(request): return request.isWrite
        case let .workflows(request): return request.isWrite
        case .fork, .comment: return true
        }
    }
}
