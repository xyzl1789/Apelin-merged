import ApelinProtocol
import Foundation

/// Everything the agent asks of the session host.
///
/// `apelin-agent` runs as mobile and holds no privilege of its own: every
/// system capability in §7's table is one method here, with a typed request
/// and a typed response, carried to `apelind-session` over the inherited
/// internal channel. Nothing here is `exec(path, argv)` — `runCode` carries a
/// classified invocation the host re-checks, not a command line it trusts.
///
/// The host decides independently (§2, §7): every request carries a
/// `HostCallContext` naming the session, project, tool call and the evidence
/// the agent's own approval gate acted on, so the host can refuse a forged
/// approval instead of believing it.
public protocol AgentHostBackend: Sendable {
    /// 只读运行快照；缺省后台不提供插件，也不从磁盘启动插件。
    func pluginCatalog() async throws -> [AgentPluginInstance]
    func pluginDispatch(_ request: AgentPluginDispatchRequest) async throws -> AgentPluginDispatchResponse
    /// Run a command or script inside the project, as mobile.
    func runCode(_ request: RunCodeRequest) async throws -> RunCodeResponse
    /// 由宿主再次验证项目归属，解压到本项目尚不存在的新文件夹。
    func extractArchive(path: String, destination: String) async throws -> ArchiveExtractResult
    /// Build the project with the registered toolchain and SDK.
    func build(_ request: BuildRequest) async throws -> BuildResponse
    /// Package and install a built artifact through Irisin's daemon.
    func install(_ request: InstallRequest) async throws -> InstallResponse
    /// Remove a managed project package by its installation record.
    func removePackage(_ request: RemovePackageRequest) async throws -> RemovePackageResponse
    /// The packages Apelin installed that are still on the device, every
    /// project's, each with the installation a removal acts on.
    func installations(_ request: InstallationListToolRequest) async throws -> InstallationListToolResponse
    /// Restart SpringBoard.
    func respring(_ request: RespringRequest) async throws -> RespringResponse
    /// Check a build is loaded in its target: marker log, loaded images,
    /// filter.
    func confirmLoaded(_ request: ConfirmLoadedRequest) async throws -> ConfirmLoadedResponse
    /// Bounded system log read, filtered to the project.
    func readLogs(_ request: ReadLogsRequest) async throws -> ReadLogsResponse
    /// Crash report ids the host can open.
    func listCrashes(_ request: ListCrashesRequest) async throws -> ListCrashesResponse
    /// One crash report's text.
    func readCrash(_ request: ReadCrashRequest) async throws -> ReadCrashResponse
    /// Symbolicate a report against the project's matching dSYM.
    func symbolicateCrash(_ request: SymbolicateCrashRequest) async throws -> SymbolicateCrashResponse
    /// Screenshot of the target, returned as a bounded attachment.
    func captureScreen(_ request: CaptureScreenRequest) async throws -> CaptureScreenResponse
    /// The target's accessibility/UI tree.
    func readUITree(_ request: ReadUITreeRequest) async throws -> ReadUITreeResponse
    /// One structured UI action on the target.
    func uiAction(_ request: UIActionRequest) async throws -> UIActionResponse
    /// Where a registered SDK lives, for `apelin_sdk_analyze_framework` and
    /// `apelin_sdk_read_header` to read as mobile.
    func registeredSDK(_ request: RegisteredSDKRequest) async throws -> RegisteredSDKResponse
    /// What a package for other people should not carry yet: warnings,
    /// never a refusal.
    func checkDistribution(_ request: DistributionCheckRequest) async throws -> DistributionCheckResponse
    /// The templates a new project can start from, for General Chat.
    func projectTemplates() async throws -> ProjectTemplateListResponse
    /// A new project in `Projects/` from one of those templates.
    func createProject(_ request: ProjectCreateToolRequest) async throws -> ProjectCreateToolResponse
    /// The session's project's branch, HEAD and changed paths.
    func gitStatus(_ request: GitStatusToolRequest) async throws -> GitStatusToolResponse
    /// A unified diff of the worktree, or of the index against HEAD.
    func gitDiff(_ request: GitDiffToolRequest) async throws -> GitDiffToolResponse
    func gitStage(_ request: GitPathsToolRequest) async throws -> GitPathsToolResponse
    func gitUnstage(_ request: GitPathsToolRequest) async throws -> GitPathsToolResponse
    /// A local commit; the author is the host's setting, never the agent's.
    func gitCommit(_ request: GitCommitToolRequest) async throws -> GitCommitToolResponse
    /// A repository on main for a project that has none.
    func gitInit(_ request: GitInitToolRequest) async throws -> GitInitToolResponse
    func gitBranches(_ request: GitBranchesToolRequest) async throws -> GitBranchesResponse
    func gitBranchCreate(_ request: GitBranchCreateToolRequest) async throws -> GitBranchCreateResponse
    func gitBranchCheckout(_ request: GitBranchCheckoutToolRequest) async throws -> GitBranchCheckoutResponse
    /// A local branch, or a branch on a remote, deleted.
    func gitBranchDelete(_ request: GitBranchDeleteToolRequest) async throws -> GitBranchDeleteResponse
    func gitBranchRename(_ request: GitBranchRenameToolRequest) async throws -> GitBranchRenameResponse
    func gitMerge(_ request: GitMergeToolRequest) async throws -> GitMergeResponse
    func gitMergeAbort(_ request: GitMergeAbortToolRequest) async throws -> GitMergeAbortResponse
    func gitLog(_ request: GitLogToolRequest) async throws -> GitLogResponse
    func gitCommitDetail(_ request: GitCommitDetailToolRequest) async throws -> GitCommitDetailResponse
    /// A tag made, or deleted.
    func gitTag(_ request: GitTagToolRequest) async throws -> GitTagToolResponse
    /// The project's stashes: listed, saved, applied, dropped or cleared.
    func gitStash(_ request: GitStashToolRequest) async throws -> GitStashToolResponse
    /// Paths taken back from the index or HEAD, discarding their changes.
    func gitRestore(_ request: GitRestoreToolRequest) async throws -> GitRestoreResponse
    /// Untracked paths deleted.
    func gitClean(_ request: GitCleanToolRequest) async throws -> GitDeletePathsResponse
    /// The remote's branches into remote-tracking refs, read to the end.
    func gitFetch(_ request: GitRemoteToolRequest) async throws -> GitTaskToolResponse
    /// Fetch, then fast-forward only, read to the end.
    func gitPull(_ request: GitRemoteToolRequest) async throws -> GitTaskToolResponse
    /// Push a branch, read to the end: never forced without the lease the
    /// user approved.
    func gitPush(_ request: GitRemoteToolRequest) async throws -> GitTaskToolResponse
    /// Import a repository into the session's own (empty) workspace.
    func gitClone(_ request: GitCloneToolRequest) async throws -> GitTaskToolResponse
    /// The checked-out branch's last commits combined into one, or, as a
    /// preview, what that would combine; the host checks it was approved.
    func gitSquash(_ request: GitSquashToolRequest) async throws -> GitSquashResponse
    /// The session's project's remotes, without credentials.
    func gitRemoteList(_ request: GitRemoteListToolRequest) async throws -> GitRemoteListToolResponse
    /// A remote added at an HTTPS address, or pointed there.
    func gitRemoteSet(_ request: GitRemoteSetToolRequest) async throws -> GitRemoteSetToolResponse
    func gitRemoteRemove(_ request: GitRemoteRemoveToolRequest) async throws -> GitRemoteListToolResponse
    /// Fetches a remote's branch and reads what making the project that
    /// branch would lose, read to the end; only the remote-tracking branch
    /// moves.
    func gitResetPreview(_ request: GitResetPreviewToolRequest) async throws -> GitResetPreviewToolResponse
    /// The project made that branch, against exactly the state the card
    /// showed, read to the end; the host spends the user's approval of it.
    func gitResetToRemote(_ request: GitResetToolRequest) async throws -> GitResetToolResponse
    /// The device's commit author and the hosts with a saved credential.
    func gitSettings(context: HostCallContext) async throws -> GitSettingsToolResponse
    func gitSetAuthor(_ request: GitAuthorToolRequest) async throws -> GitSettingsToolResponse
    /// Saves a host's credential; the answer never carries the token.
    func gitSaveCredential(_ request: GitCredentialToolRequest) async throws -> GitSettingsToolResponse
    func gitRemoveCredential(_ request: GitCredentialRemoveToolRequest) async throws -> GitSettingsToolResponse
    /// An empty repository on GitHub with the user's sign-in; the host
    /// checks it was approved.
    func createRepository(_ request: RepositoryCreateToolRequest) async throws -> RepositoryCreateToolResponse
    /// An issue on a GitHub repository the user chose, with the user's
    /// sign-in; the host checks it was approved.
    func createIssue(_ request: IssueCreateToolRequest) async throws -> IssueCreateToolResponse
    /// A repository's issues, read or changed through GitHub's REST API. A
    /// requirement, not only an extension: through `AgentHostBackend` a
    /// method the protocol does not ask for resolves to the extension's
    /// refusal even when the backend defines it.
    func gitIssue(_ request: IssueQueryToolRequest) async throws -> IssueQueryToolResponse
    /// A repository's pull requests, read or changed the same way.
    func gitPullRequest(_ request: PullRequestQueryToolRequest) async throws -> PullRequestQueryToolResponse
    /// A repository's GitHub Actions: its workflows, their runs, and one run
    /// the user asked for, through GitHub's REST API.
    func gitWorkflows(_ request: WorkflowQueryToolRequest) async throws -> WorkflowQueryToolResponse
    /// A fork of a repository on the user's account or an organization they
    /// named, under their GitHub sign-in.
    func gitForkRepository(_ request: ForkRepositoryToolRequest) async throws -> ForkRepositoryToolResponse
    /// One comment on an issue, under the user's GitHub sign-in.
    func gitCommentIssue(_ request: CommentIssueToolRequest) async throws -> CommentIssueToolResponse
    /// Another conversation in the session's project, opened with a first
    /// message; answers without waiting for it.
    func conversationCreate(_ request: ConversationCreateToolRequest) async throws -> ConversationCreateToolResponse
    /// A message to another conversation of the project, as the user's.
    func conversationSend(_ request: ConversationSendToolRequest) async throws -> ConversationActionToolResponse
    /// The conversations of the session's project, or of the target.
    func conversationList(_ request: ConversationListToolRequest) async throws -> ConversationListToolResponse
    /// What a conversation of the project answered after a point, waiting
    /// for its turn to end when asked to.
    func conversationRead(_ request: ConversationReadToolRequest) async throws -> ConversationReadToolResponse
    /// Aborts, and optionally closes, a conversation this session opened.
    func conversationStop(_ request: ConversationStopToolRequest) async throws -> ConversationActionToolResponse
    /// The delegation plan the host keeps for a conversation an agent opened
    /// (`AgentDelegation`): read it, and the moves the host admits. The plan
    /// is the host's, never the worker's.
    func delegation(_ request: AgentDelegationRequest) async throws -> AgentDelegationResponse
    /// A project under `Projects/` by its projectID or folder name, for a
    /// conversation call that names another project; the host resolves it
    /// again and decides.
    func resolveProject(_ reference: String) async throws -> ProjectIdentity
    /// The projects under `Projects/`, as `resolveProject` reads them.
    func projects() async throws -> ProjectListToolResponse
    /// A project's displayName, by `projectRename`; the host checks the
    /// session may rename it.
    func renameProject(_ request: ProjectRenameToolRequest) async throws -> ProjectRenameToolResponse
    /// Another project deleted for good, by `projectDelete`; the host
    /// checks the session may delete it and closes its conversations first.
    func deleteProject(_ request: ProjectDeleteToolRequest) async throws -> ProjectDeleteToolResponse
    /// The device's toolchains, and the releases Apple's catalog offers.
    func toolchains(context: HostCallContext) async throws -> ToolchainListToolResponse
    /// The device's SDKs, and the ones the enabled sources offer.
    func sdks(context: HostCallContext) async throws -> SDKListToolResponse
    /// A toolchain set up from Apple's catalog, read to its end.
    func toolchainSetup(_ request: ToolchainSetupToolRequest) async throws -> ToolchainTaskToolResponse
    /// A registered toolchain's self-test run again, read to its end.
    func toolchainSelfTest(_ request: ToolchainSelfTestToolRequest) async throws -> ToolchainTaskToolResponse
    /// An SDK imported from an enabled source, read to its end.
    func sdkImport(_ request: SDKImportToolRequest) async throws -> SDKImportToolResponse
    /// The session's project checked as if bound to these components:
    /// the binding with the registry's digests and its findings.
    func checkEnvironment(_ request: EnvironmentCheckToolRequest) async throws -> EnvironmentCheckToolResponse
    /// A public issue on Apelin's own repository with the user's GitHub
    /// sign-in; the host checks it was approved.
    func sendFeedback(_ request: FeedbackToolRequest) async throws -> FeedbackToolResponse
    /// An issue on Apelin's own repository, read with the user's GitHub
    /// sign-in.
    func readFeedback(_ request: FeedbackReadToolRequest) async throws -> FeedbackReadToolResponse
    /// An issue the user's GitHub account opened there, edited only while it
    /// still says what the edit was made against; the host checks it was
    /// approved.
    func editFeedback(_ request: FeedbackEditToolRequest) async throws -> FeedbackEditToolResponse
    /// An installed agent tool extension, started by the host as mobile
    /// after its own check of the manifest: the tool session its calls name.
    func openToolExtension(id: String) async throws -> String
    /// One call in that session; `notFound` once the extension has exited.
    func callToolExtension(_ request: ToolExtensionCallRequest) async throws -> ToolExtensionCallResponse
    func closeToolExtension(sessionID: String) async throws
    /// The linked package repository, the GitHub sign-in and each build's
    /// package record, read before apelin_package_publish asks.
    func packagePublication(_ request: PackagePublicationRequest) async throws -> PackagePublication
    /// Builds' packages published to the linked package repository as they
    /// were built, read to the end; the host checks they were approved.
    func publishPackages(_ request: PackagePublishToolRequest) async throws -> PackagePublishToolResponse
    /// Saves the project's work tree before message `messageID`'s run
    /// (`gitCheckpointSave`), for the reader's Checkpoint & Rewind. Answers
    /// whether it was saved: not for a project without a repository, nor
    /// for a work tree too large to save.
    func gitCheckpointSave(messageID: UUID) async throws -> Bool
    /// The project's commit and its remotes on github.com, the GitHub
    /// sign-in and each build's package record, read before
    /// apelin_package_release asks.
    func packageReleaseFacts(_ request: PackageReleaseFactsRequest) async throws -> PackageReleaseFacts
    /// Builds' packages published as a GitHub Release as they were built,
    /// read to the end; the host checks they were approved.
    func releasePackages(_ request: PackageReleaseToolRequest) async throws -> PackageReleaseToolResponse
}

/// A backend with no repository behind it saves no checkpoint.
public extension AgentHostBackend {
    func extractArchive(path _: String, destination _: String) async throws -> ArchiveExtractResult {
        throw ToolDeniedError(message: "此后台不支持附件解压。")
    }

    func pluginCatalog() async throws -> [AgentPluginInstance] { [] }
    func pluginDispatch(_: AgentPluginDispatchRequest) async throws -> AgentPluginDispatchResponse {
        throw ToolDeniedError(message: "此后台没有已连接的插件桥。")
    }
    func gitCheckpointSave(messageID _: UUID) async throws -> Bool {
        false
    }
}

/// A backend with no delegation behind it (a test double, a live test) says
/// so, which fails a constrained conversation closed rather than open.
public extension AgentHostBackend {
    func delegation(_: AgentDelegationRequest) async throws -> AgentDelegationResponse {
        throw ApelinError(.unavailable, "this host keeps no delegation plan")
    }
}

/// A backend without the device's toolchains, SDKs, installations or other
/// projects (a test double, a live test): those tools say so.
public extension AgentHostBackend {
    func installations(_: InstallationListToolRequest) async throws -> InstallationListToolResponse {
        throw ToolDeniedError(message: "此处无法管理已安装的包")
    }

    func resolveProject(_ reference: String) async throws -> ProjectIdentity {
        throw ToolDeniedError(message: "此处无法访问项目 \(reference)")
    }

    func projects() async throws -> ProjectListToolResponse {
        ProjectListToolResponse(projects: [], truncated: false)
    }

    func renameProject(_: ProjectRenameToolRequest) async throws -> ProjectRenameToolResponse {
        throw ToolDeniedError(message: "此处无法重命名项目")
    }

    func deleteProject(_: ProjectDeleteToolRequest) async throws -> ProjectDeleteToolResponse {
        throw ToolDeniedError(message: "此处无法删除项目")
    }

    func toolchains(context _: HostCallContext) async throws -> ToolchainListToolResponse {
        throw ToolDeniedError(message: "此处无法管理工具链")
    }

    func sdks(context _: HostCallContext) async throws -> SDKListToolResponse {
        throw ToolDeniedError(message: "此处无法管理 SDK")
    }

    func toolchainSetup(_: ToolchainSetupToolRequest) async throws -> ToolchainTaskToolResponse {
        throw ToolDeniedError(message: "此处无法安装工具链")
    }

    func toolchainSelfTest(_: ToolchainSelfTestToolRequest) async throws -> ToolchainTaskToolResponse {
        throw ToolDeniedError(message: "此处无法运行工具链自测")
    }

    func sdkImport(_: SDKImportToolRequest) async throws -> SDKImportToolResponse {
        throw ToolDeniedError(message: "此处无法导入 SDK")
    }

    func checkEnvironment(_: EnvironmentCheckToolRequest) async throws -> EnvironmentCheckToolResponse {
        throw ToolDeniedError(message: "此处无法运行项目检查")
    }

    func sendFeedback(_: FeedbackToolRequest) async throws -> FeedbackToolResponse {
        throw ToolDeniedError(message: "此处无法发送反馈")
    }

    func gitSquash(_: GitSquashToolRequest) async throws -> GitSquashResponse {
        throw ToolDeniedError(message: "此处无法压缩提交")
    }

    func readFeedback(_: FeedbackReadToolRequest) async throws -> FeedbackReadToolResponse {
        throw ToolDeniedError(message: "此处无法读取反馈")
    }

    func editFeedback(_: FeedbackEditToolRequest) async throws -> FeedbackEditToolResponse {
        throw ToolDeniedError(message: "此处无法编辑反馈")
    }

    func createRepository(_: RepositoryCreateToolRequest) async throws -> RepositoryCreateToolResponse {
        throw ToolDeniedError(message: "此处无法创建仓库")
    }

    func createIssue(_: IssueCreateToolRequest) async throws -> IssueCreateToolResponse {
        throw ToolDeniedError(message: "此处无法创建议题")
    }

    func openToolExtension(id _: String) async throws -> String {
        throw ToolDeniedError(message: "此处无法使用代理工具扩展")
    }

    func callToolExtension(_: ToolExtensionCallRequest) async throws -> ToolExtensionCallResponse {
        throw ToolDeniedError(message: "此处无法使用代理工具扩展")
    }

    func closeToolExtension(sessionID _: String) async throws {}

    func packagePublication(_: PackagePublicationRequest) async throws -> PackagePublication {
        throw ToolDeniedError(message: "此处无法发布包")
    }

    func publishPackages(_: PackagePublishToolRequest) async throws -> PackagePublishToolResponse {
        throw ToolDeniedError(message: "此处无法发布包")
    }

    func packageReleaseFacts(_: PackageReleaseFactsRequest) async throws -> PackageReleaseFacts {
        throw ToolDeniedError(message: "releasing packages is not available here")
    }

    func releasePackages(_: PackageReleaseToolRequest) async throws -> PackageReleaseToolResponse {
        throw ToolDeniedError(message: "releasing packages is not available here")
    }
}

// MARK: - Context

/// Identifies a call to the host. The host matches `sessionID` to the
/// process it spawned and ignores any role the agent claims.
public struct HostCallContext: Sendable, Hashable, Codable {
    public var sessionID: String
    public var project: ProjectIdentity
    public var toolCallID: String
    /// What the agent's gate acted on. Evidence, not authority.
    public var approval: ApprovalEvidence

    public init(sessionID: String, project: ProjectIdentity, toolCallID: String, approval: ApprovalEvidence) {
        self.sessionID = sessionID
        self.project = project
        self.toolCallID = toolCallID
        self.approval = approval
    }
}

/// Why the agent's gate let a call through.
public enum ApprovalEvidence: Sendable, Hashable, Codable {
    /// The session is in Relaxed or Full mode; the host decides from its
    /// own record of the mode.
    case relaxed
    /// A user-editable preset matched; the name is the preset's.
    case preset(String)
    /// The build or packaging description matches its template.
    case templateMatch(digest: String)
    /// The description's digest was approved before; the host's ledger says so.
    case digestApproved(digest: String)
    /// The user approved this request.
    case user(requestID: String, fingerprint: String)
    /// The call needs no approval (read-only within the project).
    case notRequired

    /// The `requestID` of `.user` for a call identical to one the user
    /// approved "for this session": the host accepts it only for a command
    /// and working directory it recorded a session grant for.
    public static let sessionRequestID = "session"
}
