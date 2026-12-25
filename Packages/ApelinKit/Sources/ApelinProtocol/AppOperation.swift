/// The wire between the app and apelind: a closed list of operations, every
/// one of them data, and none of them `exec(path, argv)`.
///
/// Adding an operation touches, together: a case here (and in `domain` and
/// `requestType`), its request/response types and `ApelinService` method in
/// `Operations/<Domain>.swift`, its case in apelind's
/// `Apelind/Dispatch/<Domain>Handler.swift`, and the list in `AGENTS.md` ▸
/// Decisions. `CallerPolicy` in the session host says whether a worker may
/// call it too.
public enum AppOperation: String, Codable, CaseIterable, Sendable {
    case hello

    case toolchainStatus
    case toolchainCatalog
    case toolchainSetup
    case toolchainRemove
    case toolchainSelfTest
    case toolchainSetDefault

    case sdkList
    case sdkImport
    case sdkRemove

    case environmentAttach
    case environmentCancel
    case developmentTools

    /// 安卓环境、无线 ADB 与本地运行时操作。
    case androidStatus
    case androidCatalog
    case androidInstall
    case androidRemove
    case androidSelfTest
    case androidDevices
    case androidPair
    case androidConnect
    case androidInstallAPK
    case androidLogcat
    case androidKeystoreList
    case androidKeystoreCreate
    case androidSetDefaults
    case androidLocalRuntimeStatus
    case androidLocalRuntimeControl
    case androidLocalRuntimeImport

    case extensionList
    case projectCreate
    case projectCheck
    case projectRename
    /// 应用手工设置页修改所选配置的基础代码保护选项。
    case projectConfigureObfuscation
    case projectDelete

    case buildStart
    case buildAttach
    case buildCancel

    case installPackage
    case removePackage
    case installationList
    /// Settings ▸ Apps: the apps under the bootstrap's `Applications`.
    case applicationList
    case applicationRemove
    case respring
    case approvalDigestState

    case fileRead
    case archiveExtract
    case protectedEditOpen
    case protectedEditCommit

    case ptyOpen
    case ptyAttach
    case ptyResize
    case ptyClose

    case logStream
    case crashList
    case crashOpen
    case crashSymbolicate

    case confirmLoaded
    case confirmLoadedAttach
    case confirmLoadedCancel
    case captureScreen
    case readUITree
    case uiAction
    case devicePasscodeState
    case devicePasscodeSave
    case devicePasscodeRemove

    case agentOpen
    case agentDelegation
    case agentPrompt
    case agentGenerateImage
    case agentSteer
    case agentAbort
    case agentCompact
    /// The model the next message will use, applied to a session that is
    /// already open, so the total the ring draws is the new model's at once.
    case agentConfigure
    /// 主应用同步手动／继承的通知标题；不启动或配置 worker。
    case agentSetTitle
    /// 下一段运行采用的模式，告诉一个已经打开的会话：运行中改药丸不该打断
    /// 当前这轮，但排在它后面的消息要以读者选的模式开始。
    case agentSetRunMode
    case agentQueue
    case agentApprove
    /// 实时同步主应用中的审批模式和屏幕使用许可到已打开会话。
    case agentUpdatePolicy
    case agentAttach
    case agentList
    case agentClose
    case agentRunCode
    // 纯数据插件桥：不在 daemon 执行插件；sync／reply 仅主应用可调用。
    case agentPluginCatalog
    case agentPluginDispatch
    case agentPluginSync
    case agentPluginReply
    // 原版插件宿主的固定生命周期操作，不接受可执行文件或命令参数。
    case pluginHostEnsure
    case pluginHostRestart
    case pluginHostStatus
    case agentCredentialImport
    case agentAccountList
    /// Read-only live `tools/list` for one configured HTTP MCP server.
    case agentMCPTools
    /// Read-only balance lookups for the provider accounts that publish one.
    case agentProviderBalances
    case agentProviderQuota
    /// 每日签到：从已登录的 WorkBuddy / Trae CN / Qoder CN 账号领取当天积分。
    case agentCheckIn
    /// 仅主应用为指定 Trae CN 账号绑定官方签到 DID。
    case agentSetTraeCheckInDeviceID
    case agentSkillList
    /// Rewrites a composer draft: one turn of the chosen model, with no
    /// session and no tools, asked to improve the text and answer with it.
    case agentRewritePrompt
    /// A connectivity probe: exactly one user `Hi`, no session history or tools.
    case agentModelTest
    /// Stops a running model connectivity probe.
    case agentModelTestCancel
    case agentAPIConfiguration
    case agentModelList
    case agentModelActivate
    case agentSignIn
    case agentSignInRespond
    case agentSignInCancel
    case agentSignOut
    /// The reader's changes to a conversation's history (`AgentHistory`).
    case agentRewind
    case agentEditMessage
    case agentDeleteReply
    case agentFork

    case toolHostOpen
    case toolHostClose
    case toolHostCall

    case gitStatus
    case gitDiff
    case gitStage
    case gitUnstage
    case gitCommit
    case gitInit
    case gitClone
    case gitCloneInto
    case gitFetch
    case gitPull
    case gitPush
    case gitSettings
    case gitAuthorSet
    case gitCredentialSet
    case gitCredentialRemove
    case gitRepositoryCreate
    case gitIssueCreate
    case gitRepositoryFork
    case gitIssueComment
    case gitIssue
    case gitPullRequest
    case gitWorkflows
    case gitSquash
    case gitRemoteList
    case gitRemoteSet
    case gitRemoteRemove
    case gitResetPreview
    case gitResetToRemote
    case gitBranches
    case gitBranchCreate
    case gitBranchCheckout
    case gitBranchDelete
    case gitBranchRename
    case gitMerge
    case gitMergeAbort
    case gitTagCreate
    case gitTagDelete
    case gitLog
    case gitCommitDetail
    case gitCommitFileDiff
    case gitFileVersions
    case gitRestore
    case gitDeletePaths
    case gitIgnoreAppend
    case gitReset
    case gitStashList
    case gitStashSave
    case gitStashApply
    case gitStashDrop
    case gitStashClear
    /// The work tree before a message's run, saved and put back
    /// (`GitCheckpoint`).
    case gitCheckpointSave
    case gitCheckpointRestore

    case distributionRepositoryList
    case distributionRepositoryCreate
    case distributionRepositoryLink
    case distributionRepositoryUnlink
    case distributionPublish
    case distributionInventory
    case distributionWithdraw
    case distributionIconStatus
    case distributionPublishIcon
    /// Settings ▸ Plugins: the WeChat ClawBot channel — signing in with a
    /// code to scan, the project its conversations run in, and whether it is
    /// on. Served by the session host, which holds the sign-in and the poll.
    case channelStatus
    case channelSignIn
    case channelVerifyCode
    case channelConfigure
    case channelSignOut
    case channelSend

    case distributionRelease
    case feedbackSend
    case feedbackRead
    case feedbackEdit
    case feedbackStarState
    case feedbackStar
    case transferExport
    case transferInspect
    case transferImport

    /// 桌宠设置专用操作；不是会话工具或控制台脚本接口。
    case petHUDConfigure
    case petHUDStatus

    /// Settings ▸ Storage: what each place Apelin keeps bytes costs, asked one
    /// area at a time so a slow folder holds nothing else up, and the
    /// emptying of the folders no model indexes.
    case storageUsage
    case storagePurge

    /// Which `Operations/<Domain>.swift` and `Dispatch/<Domain>Handler.swift`
    /// own the operation.
    public var domain: OperationDomain {
        switch self {
        case .hello: .hello
        case .toolchainStatus, .toolchainCatalog, .toolchainSetup, .toolchainRemove, .toolchainSelfTest, .toolchainSetDefault: .toolchain
        case .sdkList, .sdkImport, .sdkRemove: .sdk
        case .environmentAttach, .environmentCancel, .developmentTools,
             .androidStatus, .androidCatalog, .androidInstall, .androidRemove, .androidSelfTest,
             .androidDevices, .androidPair, .androidConnect, .androidInstallAPK, .androidLogcat,
             .androidKeystoreList, .androidKeystoreCreate, .androidSetDefaults,
             .androidLocalRuntimeStatus, .androidLocalRuntimeControl, .androidLocalRuntimeImport:
            .environment
        case .extensionList, .projectCreate, .projectCheck, .projectRename, .projectConfigureObfuscation, .projectDelete: .project
        case .buildStart, .buildAttach, .buildCancel: .build
        case .installPackage, .removePackage, .installationList, .applicationList, .applicationRemove,
             .respring, .approvalDigestState: .install
        case .fileRead, .archiveExtract, .protectedEditOpen, .protectedEditCommit: .files
        case .ptyOpen, .ptyAttach, .ptyResize, .ptyClose: .terminal
        case .logStream, .crashList, .crashOpen, .crashSymbolicate: .logs
        case .confirmLoaded, .confirmLoadedAttach, .confirmLoadedCancel, .captureScreen, .readUITree, .uiAction,
             .devicePasscodeState, .devicePasscodeSave, .devicePasscodeRemove:
            .diagnostics
        case .agentDelegation, .agentOpen, .agentPrompt, .agentSteer, .agentAbort, .agentCompact, .agentGenerateImage, .agentConfigure, .agentSetTitle, .agentSetRunMode, .agentQueue, .agentApprove, .agentUpdatePolicy, .agentAttach, .agentList,
             .agentPluginCatalog, .agentPluginDispatch, .agentPluginSync, .agentPluginReply,
             .agentClose, .agentRunCode, .agentCredentialImport, .agentAccountList, .agentSkillList,
             .agentRewritePrompt, .agentModelTest, .agentModelTestCancel, .agentProviderBalances, .agentProviderQuota, .agentCheckIn, .agentSetTraeCheckInDeviceID, .agentMCPTools,
             .agentAPIConfiguration, .agentModelList,
             .agentModelActivate, .agentSignIn, .agentSignInRespond, .agentSignInCancel, .agentSignOut,
             .agentRewind, .agentEditMessage, .agentDeleteReply, .agentFork:
            .agent
        case .toolHostOpen, .toolHostClose, .toolHostCall: .toolHost
        case .gitStatus, .gitDiff, .gitStage, .gitUnstage, .gitCommit, .gitInit, .gitClone, .gitCloneInto, .gitFetch,
             .gitPull,
             .gitPush, .gitSettings, .gitAuthorSet, .gitCredentialSet, .gitCredentialRemove, .gitRepositoryCreate,
             .gitIssueCreate, .gitRepositoryFork, .gitIssueComment, .gitIssue, .gitPullRequest, .gitWorkflows, .gitSquash, .gitRemoteList, .gitRemoteSet, .gitRemoteRemove, .gitResetPreview,
             .gitResetToRemote, .gitBranches, .gitBranchCreate, .gitBranchCheckout, .gitBranchDelete,
             .gitBranchRename, .gitMerge, .gitMergeAbort, .gitTagCreate, .gitTagDelete, .gitLog,
             .gitCommitDetail, .gitCommitFileDiff, .gitFileVersions, .gitRestore, .gitDeletePaths,
             .gitIgnoreAppend, .gitReset, .gitStashList, .gitStashSave, .gitStashApply, .gitStashDrop,
             .gitStashClear, .gitCheckpointSave, .gitCheckpointRestore:
            .git
        case .transferExport, .transferInspect, .transferImport: .transfer
        case .distributionRepositoryList, .distributionRepositoryCreate, .distributionRepositoryLink,
             .distributionRepositoryUnlink, .distributionPublish, .distributionInventory, .distributionWithdraw,
             .distributionIconStatus, .distributionPublishIcon,
             .distributionRelease, .feedbackSend, .feedbackRead,
             .feedbackEdit,
             .feedbackStarState, .feedbackStar:
            .distribution
        case .channelStatus, .channelSignIn, .channelVerifyCode, .channelConfigure, .channelSignOut, .channelSend:
            .channel
        case .petHUDConfigure, .petHUDStatus: .petHUD
        case .pluginHostEnsure, .pluginHostRestart, .pluginHostStatus: .plugins
        case .storageUsage, .storagePurge: .storage
        }
    }

    /// The request type the payload decodes as. Its `Response` is the reply.
    public var requestType: any OperationRequest.Type {
        switch self {
        case .hello: HelloRequest.self
        case .toolchainStatus: ToolchainStatusRequest.self
        case .toolchainCatalog: ToolchainCatalogRequest.self
        case .toolchainSetup: ToolchainSetupRequest.self
        case .toolchainRemove: ToolchainRemoveRequest.self
        case .toolchainSelfTest: ToolchainSelfTestRequest.self
        case .toolchainSetDefault: ToolchainSetDefaultRequest.self
        case .sdkList: SDKListRequest.self
        case .sdkImport: SDKImportRequest.self
        case .sdkRemove: SDKRemoveRequest.self
        case .environmentAttach: EnvironmentAttachRequest.self
        case .environmentCancel: EnvironmentCancelRequest.self
        case .developmentTools: DevelopmentToolsRequest.self
        case .androidStatus: AndroidStatusRequest.self
        case .androidCatalog: AndroidCatalogRequest.self
        case .androidInstall: AndroidInstallRequest.self
        case .androidRemove: AndroidRemoveRequest.self
        case .androidSelfTest: AndroidSelfTestRequest.self
        case .androidDevices: AndroidDevicesRequest.self
        case .androidPair: AndroidPairRequest.self
        case .androidConnect: AndroidConnectRequest.self
        case .androidInstallAPK: AndroidInstallAPKRequest.self
        case .androidLogcat: AndroidLogcatRequest.self
        case .androidKeystoreList: AndroidKeystoreListRequest.self
        case .androidKeystoreCreate: AndroidKeystoreCreateRequest.self
        case .androidSetDefaults: AndroidSetDefaultsRequest.self
        case .androidLocalRuntimeStatus: AndroidLocalRuntimeStatusRequest.self
        case .androidLocalRuntimeControl: AndroidLocalRuntimeControlRequest.self
        case .androidLocalRuntimeImport: AndroidLocalRuntimeImportRequest.self
        case .extensionList: ExtensionListRequest.self
        case .projectCreate: ProjectCreateRequest.self
        case .projectCheck: ProjectCheckRequest.self
        case .projectRename: ProjectRenameRequest.self
        case .projectConfigureObfuscation: ProjectConfigureObfuscationRequest.self
        case .projectDelete: ProjectDeleteRequest.self
        case .buildStart: BuildStartRequest.self
        case .buildAttach: BuildAttachRequest.self
        case .buildCancel: BuildCancelRequest.self
        case .installPackage: InstallPackageRequest.self
        case .removePackage: RemovePackageRequest.self
        case .installationList: InstallationListRequest.self
        case .applicationList: ApplicationListRequest.self
        case .applicationRemove: ApplicationRemoveRequest.self
        case .respring: RespringRequest.self
        case .approvalDigestState: ApprovalDigestStateRequest.self
        case .fileRead: FileReadRequest.self
        case .archiveExtract: ArchiveExtractRequest.self
        case .protectedEditOpen: ProtectedEditOpenRequest.self
        case .protectedEditCommit: ProtectedEditCommitRequest.self
        case .ptyOpen: PtyOpenRequest.self
        case .ptyAttach: PtyAttachRequest.self
        case .ptyResize: PtyResizeRequest.self
        case .ptyClose: PtyCloseRequest.self
        case .logStream: LogStreamRequest.self
        case .crashList: CrashListRequest.self
        case .crashOpen: CrashOpenRequest.self
        case .crashSymbolicate: CrashSymbolicateRequest.self
        case .confirmLoaded: ConfirmLoadedRequest.self
        case .confirmLoadedAttach: ConfirmLoadedAttachRequest.self
        case .confirmLoadedCancel: ConfirmLoadedCancelRequest.self
        case .captureScreen: CaptureScreenRequest.self
        case .readUITree: ReadUITreeRequest.self
        case .uiAction: UIActionRequest.self
        case .agentDelegation: AgentDelegationRequest.self
        case .devicePasscodeState: DevicePasscodeStateRequest.self
        case .devicePasscodeSave: DevicePasscodeSaveRequest.self
        case .devicePasscodeRemove: DevicePasscodeRemoveRequest.self
        case .agentOpen: AgentOpenRequest.self
        case .agentPrompt: AgentPromptRequest.self
        case .agentGenerateImage: AgentGenerateImageRequest.self
        case .agentSteer: AgentSteerRequest.self
        case .agentAbort: AgentAbortRequest.self
        case .agentCompact: AgentCompactRequest.self
        case .agentQueue: AgentQueueRequest.self
        case .agentConfigure: AgentConfigureRequest.self
        case .agentSetTitle: AgentSetTitleRequest.self
        case .agentSetRunMode: AgentSetRunModeRequest.self
        case .agentApprove: AgentApproveRequest.self
        case .agentUpdatePolicy: AgentUpdatePolicyRequest.self
        case .agentAttach: AgentAttachRequest.self
        case .agentList: AgentListRequest.self
        case .agentClose: AgentCloseRequest.self
        case .agentPluginCatalog: AgentPluginCatalogRequest.self
        case .agentPluginDispatch: AgentPluginDispatchRequest.self
        case .agentPluginSync: AgentPluginSyncRequest.self
        case .agentPluginReply: AgentPluginReplyRequest.self
        case .pluginHostEnsure: PluginHostEnsureRequest.self
        case .pluginHostRestart: PluginHostRestartRequest.self
        case .pluginHostStatus: PluginHostStatusRequest.self
        case .agentRunCode: AgentRunCodeRequest.self
        case .agentCredentialImport: AgentCredentialImportRequest.self
        case .agentAccountList: AgentAccountListRequest.self
        case .agentProviderBalances: AgentProviderBalancesRequest.self
        case .agentProviderQuota: AgentProviderQuotaRequest.self
        case .agentCheckIn: AgentCheckInRequest.self
        case .agentSetTraeCheckInDeviceID: AgentSetTraeCheckInDeviceIDRequest.self
        case .agentMCPTools: AgentMCPToolsRequest.self
        case .agentSkillList: AgentSkillListRequest.self
        case .agentRewritePrompt: AgentRewritePromptRequest.self
        case .agentModelTest: AgentModelTestRequest.self
        case .agentModelTestCancel: AgentModelTestCancelRequest.self
        case .agentAPIConfiguration: AgentAPIConfigurationRequest.self
        case .agentModelList: AgentModelListRequest.self
        case .agentModelActivate: AgentModelActivateRequest.self
        case .agentSignIn: AgentSignInRequest.self
        case .agentSignInRespond: AgentSignInRespondRequest.self
        case .agentSignInCancel: AgentSignInCancelRequest.self
        case .agentSignOut: AgentSignOutRequest.self
        case .agentRewind: AgentRewindRequest.self
        case .agentEditMessage: AgentEditMessageRequest.self
        case .agentDeleteReply: AgentDeleteReplyRequest.self
        case .agentFork: AgentForkRequest.self
        case .toolHostOpen: ToolHostOpenRequest.self
        case .toolHostClose: ToolHostCloseRequest.self
        case .toolHostCall: ToolHostCallRequest.self
        case .gitStatus: GitStatusRequest.self
        case .gitDiff: GitDiffRequest.self
        case .gitStage: GitStageRequest.self
        case .gitUnstage: GitUnstageRequest.self
        case .gitCommit: GitCommitRequest.self
        case .gitInit: GitInitRequest.self
        case .gitClone: GitCloneRequest.self
        case .gitCloneInto: GitCloneIntoRequest.self
        case .gitFetch: GitFetchRequest.self
        case .gitPull: GitPullRequest.self
        case .gitPush: GitPushRequest.self
        case .gitSettings: GitSettingsRequest.self
        case .gitAuthorSet: GitAuthorSetRequest.self
        case .gitCredentialSet: GitCredentialSetRequest.self
        case .gitCredentialRemove: GitCredentialRemoveRequest.self
        case .gitRepositoryCreate: GitRepositoryCreateRequest.self
        case .gitIssueCreate: GitIssueCreateRequest.self
        case .gitRepositoryFork: ForkRepositoryRequest.self
        case .gitIssueComment: CommentIssueRequest.self
        case .gitIssue: IssueQueryRequest.self
        case .gitPullRequest: PullRequestQueryRequest.self
        case .gitWorkflows: WorkflowQueryRequest.self
        case .gitSquash: GitSquashRequest.self
        case .gitRemoteList: GitRemoteListRequest.self
        case .gitRemoteSet: GitRemoteSetRequest.self
        case .gitRemoteRemove: GitRemoteRemoveRequest.self
        case .gitResetPreview: GitResetPreviewRequest.self
        case .gitResetToRemote: GitResetToRemoteRequest.self
        case .gitBranches: GitBranchesRequest.self
        case .gitBranchCreate: GitBranchCreateRequest.self
        case .gitBranchCheckout: GitBranchCheckoutRequest.self
        case .gitBranchDelete: GitBranchDeleteRequest.self
        case .gitBranchRename: GitBranchRenameRequest.self
        case .gitMerge: GitMergeRequest.self
        case .gitMergeAbort: GitMergeAbortRequest.self
        case .gitTagCreate: GitTagCreateRequest.self
        case .gitTagDelete: GitTagDeleteRequest.self
        case .gitLog: GitLogRequest.self
        case .gitCommitDetail: GitCommitDetailRequest.self
        case .gitCommitFileDiff: GitCommitFileDiffRequest.self
        case .gitFileVersions: GitFileVersionsRequest.self
        case .gitRestore: GitRestoreRequest.self
        case .gitDeletePaths: GitDeletePathsRequest.self
        case .gitIgnoreAppend: GitIgnoreAppendRequest.self
        case .gitReset: GitResetRequest.self
        case .gitStashList: GitStashListRequest.self
        case .gitStashSave: GitStashSaveRequest.self
        case .gitStashApply: GitStashApplyRequest.self
        case .gitStashDrop: GitStashDropRequest.self
        case .gitStashClear: GitStashClearRequest.self
        case .gitCheckpointSave: GitCheckpointSaveRequest.self
        case .gitCheckpointRestore: GitCheckpointRestoreRequest.self
        case .distributionRepositoryList: DistributionRepositoryListRequest.self
        case .distributionRepositoryCreate: DistributionRepositoryCreateRequest.self
        case .distributionRepositoryLink: DistributionRepositoryLinkRequest.self
        case .distributionRepositoryUnlink: DistributionRepositoryUnlinkRequest.self
        case .distributionPublish: DistributionPublishRequest.self
        case .distributionInventory: DistributionInventoryRequest.self
        case .distributionWithdraw: DistributionWithdrawRequest.self
        case .distributionIconStatus: DistributionIconStatusRequest.self
        case .distributionPublishIcon: DistributionPublishIconRequest.self
        case .distributionRelease: DistributionReleaseRequest.self
        case .feedbackSend: FeedbackSendRequest.self
        case .feedbackRead: FeedbackReadRequest.self
        case .feedbackEdit: FeedbackEditRequest.self
        case .feedbackStarState: FeedbackStarStateRequest.self
        case .feedbackStar: FeedbackStarRequest.self
        case .transferExport: TransferExportRequest.self
        case .transferInspect: TransferInspectRequest.self
        case .transferImport: TransferImportRequest.self
        case .channelStatus: ChannelStatusRequest.self
        case .channelSignIn: ChannelSignInRequest.self
        case .channelVerifyCode: ChannelVerifyCodeRequest.self
        case .channelConfigure: ChannelConfigureRequest.self
        case .channelSignOut: ChannelSignOutRequest.self
        case .channelSend: ChannelSendRequest.self
        case .petHUDConfigure: PetHUDConfigureRequest.self
        case .petHUDStatus: PetHUDStatusRequest.self
        case .storageUsage: StorageUsageRequest.self
        case .storagePurge: StoragePurgeRequest.self
        }
    }
}

/// One per `Operations/<Domain>.swift` and `Apelind/Dispatch/<Domain>Handler.swift`.
public enum OperationDomain: String, Codable, CaseIterable, Sendable {
    case hello
    case toolchain
    case sdk
    case environment
    case project
    case build
    case install
    case files
    case terminal
    case logs
    case diagnostics
    case agent
    case toolHost
    case git
    case transfer
    case distribution
    case channel
    case plugins
    case petHUD
    case storage
}

/// A request on the wire. Each operation has exactly one request type, and
/// the type names the operation, so a request cannot be sent as another.
public protocol OperationRequest: Codable, Sendable {
    associatedtype Response: Codable & Sendable
    static var operation: AppOperation { get }
}

/// The reply of an operation that answers nothing but success.
public struct Acknowledged: Codable, Sendable, Equatable {
    public init() {}
}

/// A file descriptor passed beside the JSON payload. The JSON carries the
/// index into the message's descriptor list; the integer itself means nothing
/// in another process.
public struct DescriptorSlot: Codable, Sendable, Equatable {
    public var index: Int
    public init(index: Int) {
        self.index = index
    }
}
