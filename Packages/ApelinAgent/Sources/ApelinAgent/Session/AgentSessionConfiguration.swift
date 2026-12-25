import ApelinProtocol
import struct ApelinProtocol.AgentModelLimits
import struct ApelinToolCore.ToolManifestPolicy
import Foundation
import KWWKAgent
import KWWKAI

/// How a session is opened. The host fills it from the app's settings and
/// the project record; the agent cannot change any of it.
public struct AgentSessionConfiguration: Sendable {
    /// A UUID string; also the session folder's name.
    public var id: String
    public var project: ProjectIdentity
    public var temporaryID: String?
    public var provider: ProviderConfiguration
    public var modelGroup: AgentModelGroup?
    public var approval: ApprovalPolicy
    public var dataRoot: ApelinDataRoot
    public var mcpServers: [MCPServerConfiguration]
    public var thinking: ThinkingLevel
    /// The processing tier its requests ask for; nil is the provider's default.
    public var serviceTier: ServiceTier?
    /// What the app's model settings override on the model's own record: the
    /// window compaction is measured against and the most a reply may be.
    public var modelParameters: AgentModelParameters
    /// What the app chose for operations beside the main conversation turn.
    public var modelDefaults: AgentModelDefaults
    /// The reader's standing instructions (Settings ▸ Agent ▸ Prompt
    /// Injection), which the system prompt carries before anything else;
    /// empty when there are none. What the session opens with: the app's next
    /// prompt can change them for the session's life
    /// (`AgentSession.setPromptInjection`), and the model hears that in the
    /// message's `<system-state>` — this prompt keeps the bytes it opened with.
    public var promptInjection: String
    /// The model's context window and largest reply as the user set them;
    /// nil, or a field of it, is what the model resolves with.
    public var modelLimits: AgentModelLimits?
    /// Hard cap on assistant turns per run; nil for none.
    public var maxTurns: Int?
    /// The install root the session host derived from its own path, which
    /// the system prompt names with the bootstrap; nil where there is none
    /// (the Mac tests).
    public var installRoot: String?
    /// The device's language and clock, which each message's
    /// `<system-state>` names.
    public var systemState: SystemStateSource
    /// Whether the device has a route, which a model request the network
    /// failed waits for (`NetworkRecovery`).
    public var network: NetworkPath
    /// Whether the reader enabled continuation of a whole run after a network failure.
    public var continueOnNetworkFailure: Bool
    /// The session host started since this conversation last ran, as the
    /// host decides (`AgentOpenRequest.hostRestarted`): when it has history,
    /// the next message's `<system-state>` says its paths may be stale.
    public var hostRestarted: Bool
    /// The conversation whose agent opened this one
    /// (`AgentOpenRequest.openerSessionID`); nil for one the app opened. The
    /// next message's `<system-state>` names it, so the agent knows where
    /// its turns are reported back to.
    public var openerSessionID: String?
    /// The delegation contract the host committed for this conversation
    /// (`AgentOpenRequest.delegationBrief`); nil for one opened without one.
    /// The assignment the agent works to — it grants nothing by itself.
    public var delegationBrief: AgentDelegationBrief?
    /// The host's authoritative plan for that contract, when it sends the
    /// snapshot. Never minted in the worker: decoding a plan is not a licence
    /// to install host state (`AgentDelegationPlan`).
    public var delegationPlan: AgentDelegationPlan?
    /// Whom the agent tool extensions under the install root must belong
    /// to for their tools to be offered: root, as the package manager
    /// installs them and the host requires; the tests' own user.
    public var toolExtensionPolicy: ToolManifestPolicy

    public init(
        id: String = UUID().uuidString,
        project: ProjectIdentity,
        temporaryID: String? = nil,
        provider: ProviderConfiguration,
        modelGroup: AgentModelGroup? = nil,
        approval: ApprovalPolicy,
        dataRoot: ApelinDataRoot = .current,
        mcpServers: [MCPServerConfiguration] = [],
        thinking: ThinkingLevel = .off,
        serviceTier: ServiceTier? = nil,
        modelParameters: AgentModelParameters = .init(),
        modelDefaults: AgentModelDefaults = .init(),
        promptInjection: String = "",
        modelLimits: AgentModelLimits? = nil,
        maxTurns: Int? = nil,
        installRoot: String? = nil,
        systemState: SystemStateSource = .device,
        network: NetworkPath = .system,
        continueOnNetworkFailure: Bool = false,
        hostRestarted: Bool = false,
        toolExtensionPolicy: ToolManifestPolicy = ToolManifestPolicy(),
        openerSessionID: String? = nil,
        delegationBrief: AgentDelegationBrief? = nil,
        delegationPlan: AgentDelegationPlan? = nil,
    ) {
        self.id = id
        self.project = project
        self.temporaryID = temporaryID
        self.provider = provider
        self.modelGroup = modelGroup
        self.approval = approval
        self.dataRoot = dataRoot
        self.mcpServers = mcpServers
        self.thinking = thinking
        self.serviceTier = serviceTier
        self.modelParameters = modelParameters
        self.modelDefaults = modelDefaults
        self.promptInjection = promptInjection
        self.modelLimits = modelLimits
        self.maxTurns = maxTurns
        self.installRoot = installRoot
        self.systemState = systemState
        self.network = network
        self.continueOnNetworkFailure = continueOnNetworkFailure
        self.hostRestarted = hostRestarted
        self.toolExtensionPolicy = toolExtensionPolicy
        self.openerSessionID = openerSessionID
        self.delegationBrief = delegationBrief
        self.delegationPlan = delegationPlan
    }
}
