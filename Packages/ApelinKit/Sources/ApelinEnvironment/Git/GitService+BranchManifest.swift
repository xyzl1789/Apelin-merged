import ApelinCore
import ApelinGit
import ApelinProject
import ApelinProtocol
import Darwin
import Foundation

extension GitService {
    /// The project keeps its ID on every branch, as it does through a clone or a reset. A description that
    /// says no more than one in git makes way for the branch's; any other edit to it is the user's to keep.
    func settledManifest(_ plan: GitSwitchPlan, project: ProjectLocator.Project, repository: GitRepository) throws -> GitSettlement {
        let name = RepositoryManifest.fileName
        let recorded = try plan.head.commit.flatMap { try repository.fileContents(name, inCommit: $0) }
        let theirs = try repository.fileContents(name, inCommit: plan.commit)
        let ours = try? ProjectFiles.read(name, in: project.root)
        guard theirs != recorded else { return .asCheckout }
        var metadata = stat()
        guard ours != nil || lstat(project.root.appendingPathComponent(name).path, &metadata) != 0 else { return .asCheckout }
        guard let theirs else { return ours == nil ? .asCheckout : .keep }
        let settled = try RepositoryManifest(ownID: project.projectID, mayTakeTheirs: project.projectID == nil, root: project.root, projects: projects).settle(theirs)
        guard let ours, ours != settled else { return .write(settled, over: ours) }
        if let recorded {
            return Self.sameButForID(ours, recorded) ? .write(settled, over: ours) : .asCheckout
        }
        let known = try ProjectManifestIdentity.isBareWorkspace(ours) || repository.branchTips().contains { tip in
            try repository.fileContents(name, inCommit: tip).map { Self.sameButForID(ours, $0) } ?? false
        }
        return known ? .write(settled, over: ours) : .keep
    }

    private static func sameButForID(_ ours: Data, _ recorded: Data) -> Bool {
        guard ours != recorded else { return true }
        guard let id = ProjectManifestIdentity.projectID(in: ours), let theirID = ProjectManifestIdentity.projectID(in: recorded) else { return false }
        return ProjectManifestIdentity.replacing(theirID, with: id, in: recorded) == ours
    }
}
