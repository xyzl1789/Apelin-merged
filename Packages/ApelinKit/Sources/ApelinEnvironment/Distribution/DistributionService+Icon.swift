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


extension DistributionService {
    // 只接受发布器生成的文件名，不接受任意仓库路径。
    static func matchesDeb(_ path: String, packageID: String) -> Bool {
        guard DistributionIcon.filename(for: packageID) != nil,
              path.hasPrefix("debs/"), path.hasSuffix(".deb") else { return false }
        let fields = path.dropFirst(5).dropLast(4).split(separator: "_", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0] == packageID,
              let name = try? packageFileName(package: packageID, version: String(fields[1]), architecture: String(fields[2]))
        else { return false }
        return path == "debs/" + name
    }

    public func inventory(_ request: DistributionInventoryRequest) async throws -> [DistributionIconStatus] {
        let id = request.packageID
        let icon = try Self.iconPath(for: id)
        let linked = try iconRepository()
        let api = try api()
        let branch = try await iconBranch(linked: linked, api: api)
        let repo = linked.fullName
        let tree = try await api.sourceRoot(repo, branch: branch)
        let root = try await api.sourceTree(repo, ref: tree)
        var rows = [DistributionIconStatus(packageID: id, repository: repo, branch: branch, path: icon, blobSHA: nil)]
        for folder in ["images", "debs"] {
            guard let directory = root.first(where: { $0.path == folder }) else { continue }
            guard directory.type == "tree", Self.isIconBlobSHA(directory.sha) else { throw Self.iconConflict() }
            let files = try await api.sourceTree(repo, ref: directory.sha)
            for file in files {
                let path = folder + "/" + file.path
                guard path == icon || Self.matchesDeb(path, packageID: id) else { continue }
                guard file.type == "blob", ["100644", "100755"].contains(file.mode), Self.isIconBlobSHA(file.sha) else {
                    throw ApelinError(.conflict, "软件源中的目标不是普通文件。")
                }
                if path == icon {
                    rows[0].blobSHA = file.sha
                } else {
                    rows.append(DistributionIconStatus(packageID: id, repository: repo, branch: branch, path: path, blobSHA: file.sha))
                }
            }
        }
        try requireSameIconRepository(linked)
        return rows
    }

    public func withdraw(_ request: DistributionWithdrawRequest) async throws -> Acknowledged {
        let item = request.expected
        let icon = try Self.iconPath(for: item.packageID)
        guard let sha = item.blobSHA, Self.isIconBlobSHA(sha),
              item.path == icon || Self.matchesDeb(item.path, packageID: item.packageID) else {
            throw ApelinError(.badRequest, "撤回目标无效。")
        }
        let linked = try iconRepository()
        let api = try api()
        guard linked.fullName == item.repository,
              try await inventory(DistributionInventoryRequest(packageID: item.packageID)).contains(item),
              try await iconBranch(linked: linked, api: api) == item.branch else {
            throw ApelinError(.conflict, "仓库、分支或目标文件已变化，请刷新后重新确认。")
        }
        let route = try GitHubAPI.iconRoute(repository: linked.fullName, path: item.path)
        let body = ["message": "撤回 \(item.path)", "branch": item.branch, "sha": sha]
        try requireSameIconRepository(linked)
        try Task.checkCancellation()
        let (data, response) = try await api.exchange(api.request("DELETE", route, body: body))
        try GitHubAPI.check(response, data)
        guard response.statusCode == 200,
              let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any], receipt["content"] is NSNull,
              let commit = receipt["commit"] as? [String: Any], let hash = commit["sha"] as? String, Self.isIconBlobSHA(hash)
        else { throw ApelinError(.conflict, "未收到完整撤回回执，请刷新软件源状态。") }
        return Acknowledged()
    }
}

private extension GitHubAPI {
    struct SourceBranch: Decodable {
        struct Head: Decodable {
            struct Commit: Decodable {
                struct Tree: Decodable { let sha: String }
                let tree: Tree
            }
            let commit: Commit
        }
        let name: String
        let commit: Head
    }

    func sourceRoot(_ repository: String, branch: String) async throws -> String {
        let route = "/repos/\(repository)/branches/" + (try Self.escapeIconSegment(branch))
        let (data, response) = try await exchange(freshIconGET(route))
        try Self.check(response, data)
        let head = try Self.decode(SourceBranch.self, data, "GET", route)
        let sha = head.commit.commit.tree.sha
        guard head.name == branch, DistributionService.isIconBlobSHA(sha) else { throw DistributionService.iconConflict() }
        return sha
    }

    struct SourceEntry: Decodable {
        let path: String
        let type: String
        let mode: String
        let sha: String
    }

    struct SourceTree: Decodable {
        let truncated: Bool
        let tree: [SourceEntry]
    }

    func sourceTree(_ repository: String, ref: String) async throws -> [SourceEntry] {
        let route = "/repos/\(repository)/git/trees/" + (try Self.escapeIconSegment(ref))
        let (data, response) = try await exchange(freshIconGET(route))
        try Self.check(response, data)
        let result = try Self.decode(SourceTree.self, data, "GET", route)
        guard !result.truncated else { throw ApelinError(.conflict, "仓库目录过大，清单不完整，已停止操作。") }
        return result.tree
    }
}
