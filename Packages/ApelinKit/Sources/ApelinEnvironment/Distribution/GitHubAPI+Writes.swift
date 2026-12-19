import ApelinProtocol
import Foundation

/// The GitHub REST calls that leave something behind on the account: a fork
/// of a repository, and a comment on one issue (`git_fork_repository`,
/// `git_comment_issue`). Both are the user's own actions under their sign-in,
/// so the agent asks before each call.
extension GitHubAPI {
    /// A fork of `fullName`, on the user's own account or in `organization`.
    /// GitHub makes forks asynchronously: its answer is the new repository,
    /// and a clone started at once may need a retry.
    func fork(
        _ fullName: String,
        organization: String?,
        name: String?,
        defaultBranchOnly: Bool?,
    ) async throws -> Repository {
        var body: [String: Any] = [:]
        if let organization { body["organization"] = organization }
        if let name { body["name"] = name }
        if defaultBranchOnly == true { body["default_branch_only"] = true }
        return try await send(
            "POST",
            "/repos/\(fullName)/forks",
            body: body.isEmpty ? nil : body,
            as: Repository.self,
        )
    }

    struct CommentAdded: Decodable, Sendable {
        let id: Int
        let htmlURL: String

        enum CodingKeys: String, CodingKey {
            case id
            case htmlURL = "html_url"
        }
    }

    /// A comment on issue `number`, with its id and page.
    func commentOnIssue(_ fullName: String, number: Int, body: String) async throws -> CommentAdded {
        try await send(
            "POST",
            "/repos/\(fullName)/issues/\(number)/comments",
            body: ["body": body],
            as: CommentAdded.self,
        )
    }
}