import ApelinProtocol
import Foundation

/// Icons go directly to the linked repository's default branch. This API
/// does not touch the repository's clone or any package or release.
extension DistributionService {
    public func iconStatus(_ request: DistributionIconStatusRequest) async throws -> DistributionIconStatus {
        let path = try Self.iconPath(for: request.packageID)
        let linked = try iconRepository()
        let status = try await iconStatus(packageID: request.packageID, path: path, linked: linked, api: api())
        try requireSameIconRepository(linked)
        return status
    }

    public func publishIcon(_ request: DistributionPublishIconRequest) async throws -> DistributionIconStatus {
        let expected = request.expected
        let path = try Self.iconPath(for: request.packageID)
        guard request.packageID == expected.packageID, path == expected.path,
              GitHubName.isFullName(expected.repository), !expected.branch.isEmpty,
              expected.blobSHA.map(Self.isIconBlobSHA) ?? true
        else { throw ApelinError(.badRequest, "The package icon confirmation is invalid.") }
        guard DistributionIcon.validatedPNG(request.image) != nil else {
            throw ApelinError(.badRequest, "A package icon must be a single 256 × 256 PNG of at most 1 MiB.")
        }
        let sha = DistributionIcon.blobSHA(request.image)
        guard sha == request.imageSHA else {
            throw ApelinError(.conflict, "The package icon changed after it was checked. Check it again before pushing.")
        }
        let linked = try iconRepository()
        guard linked.fullName.caseInsensitiveCompare(expected.repository) == .orderedSame else {
            throw Self.iconConflict()
        }
        let api = try api()
        let actual = try await iconStatus(packageID: expected.packageID, path: path, linked: linked, api: api)
        try requireSameIconRepository(linked)
        guard actual == expected else { throw Self.iconConflict() }
        if actual.blobSHA == sha { return actual }
        // The default may have moved while Contents was being read. Check
        // it again before writing; the PUT still explicitly names the
        // confirmed branch and is conditional on the confirmed blob.
        guard try await iconBranch(linked: linked, api: api) == actual.branch else { throw Self.iconConflict() }
        try requireSameIconRepository(linked)
        try Task.checkCancellation()
        try await api.putPackageIcon(at: actual, image: request.image, sha: sha)
        var written = actual
        written.blobSHA = sha
        return written
    }

    private static func iconPath(for packageID: String) throws -> String {
        guard let filename = DistributionIcon.filename(for: packageID) else {
            throw ApelinError(.badRequest, "The package identifier does not name a valid package icon.")
        }
        return "images/" + filename
    }

    private func iconRepository() throws -> DistributionRepository {
        guard let linked = linked(), GitHubName.isFullName(linked.fullName),
              let workspace = try? git.projects.locate(linked.projectID),
              workspace.projectID == linked.projectID, workspace.kind == "workspace"
        else {
            throw ApelinError(.notFound, "No package repository is linked. Create or link one in Settings ▸ Git.")
        }
        return linked
    }

    private func requireSameIconRepository(_ original: DistributionRepository) throws {
        // Re-read the publishing link after the network requests. The
        // clone may have disappeared or a different source been linked.
        guard let linked = try? iconRepository(), linked.projectID == original.projectID,
              linked.fullName.caseInsensitiveCompare(original.fullName) == .orderedSame
        else { throw Self.iconConflict() }
    }

    private func iconStatus(
        packageID: String,
        path: String,
        linked: DistributionRepository,
        api: GitHubAPI,
    ) async throws -> DistributionIconStatus {
        let branch = try await iconBranch(linked: linked, api: api)
        let sha = try await api.packageIconSHA(repository: linked.fullName, branch: branch, path: path)
        return DistributionIconStatus(packageID: packageID, repository: linked.fullName, branch: branch, path: path, blobSHA: sha)
    }

    private func iconBranch(linked: DistributionRepository, api: GitHubAPI) async throws -> String {
        let repository = try await api.packageIconRepository(linked.fullName)
        guard repository.fullName.caseInsensitiveCompare(linked.fullName) == .orderedSame,
              let branch = repository.defaultBranch, !branch.isEmpty
        else { throw Self.iconConflict() }
        return branch
    }

    fileprivate static func isIconBlobSHA(_ sha: String) -> Bool {
        sha.utf8.count == 40 && sha.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }

    fileprivate static func iconConflict() -> ApelinError {
        ApelinError(.conflict, "The linked repository, default branch or package icon changed. Check it again before pushing.")
    }
}

private extension GitHubAPI {
    struct IconContent: Decodable {
        let type: String
        let path: String
        let sha: String
    }

    struct IconWrite: Decodable {
        let content: IconContent
    }

    static func iconRoute(repository: String, path: String) throws -> String {
        // Both components are validated by DistributionService; encode
        // each URL path segment, including a literal '+' in a package ID.
        let escaped = try path.split(separator: "/").map { try escapeIconSegment(String($0)) }
        return "/repos/\(repository)/contents/" + escaped.joined(separator: "/")
    }

    static func escapeIconSegment(_ text: String) throws -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let escaped = text.addingPercentEncoding(withAllowedCharacters: unreserved) else {
            throw ApelinError(.badRequest, "The package icon’s GitHub path could not be encoded.")
        }
        return escaped
    }

    func packageIconRepository(_ repository: String) async throws -> Repository {
        let route = "/repos/\(repository)"
        let (data, response) = try await exchange(freshIconGET(route))
        try Self.check(response, data)
        return try Self.decode(Repository.self, data, "GET", route)
    }

    func freshIconGET(_ route: String) throws -> URLRequest {
        var get = try request("GET", route, body: nil)
        get.cachePolicy = .reloadIgnoringLocalCacheData
        return get
    }

    func packageIconSHA(repository: String, branch: String, path: String) async throws -> String? {
        let route = try Self.iconRoute(repository: repository, path: path) + "?ref=" + Self.escapeIconSegment(branch)
        var get = try freshIconGET(route)
        get.setValue("application/vnd.github.object+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await exchange(get)
        if response.statusCode == 404 { return nil }
        try Self.check(response, data)
        guard let content = try? JSONDecoder().decode(IconContent.self, from: data),
              content.type == "file", content.path == path, DistributionService.isIconBlobSHA(content.sha)
        else { throw ApelinError(.conflict, "GitHub did not return a regular file at the package icon’s path. Check the repository before pushing.") }
        return content.sha
    }

    func putPackageIcon(at snapshot: DistributionIconStatus, image: Data, sha: String) async throws {
        let route = try Self.iconRoute(repository: snapshot.repository, path: snapshot.path)
        var body = [
            "message": "\(snapshot.blobSHA == nil ? "Add" : "Replace") package icon for \(snapshot.packageID)",
            "branch": snapshot.branch,
            "content": image.base64EncodedString(),
        ]
        body["sha"] = snapshot.blobSHA
        let (data, response) = try await exchange(request("PUT", route, body: body))
        if response.statusCode == 409 || response.statusCode == 422 { throw DistributionService.iconConflict() }
        try Self.check(response, data)
        guard let written = try? JSONDecoder().decode(IconWrite.self, from: data),
              written.content.type == "file", written.content.path == snapshot.path, written.content.sha == sha
        else { throw ApelinError(.conflict, "GitHub did not confirm the package icon’s new contents. Check it again before pushing.") }
    }
}
