import ApelinCore
import Foundation

// Agent: one apelin-agent process per session (KWWKAgent), spawned by the
// session host as mobile; the session is a task of kind `agent` whose events
// are the agent's structured output (`message`, `toolCall`, `toolResult`,
// `approvalRequested` {approvalID, tool, arguments}, `state`). The full list
// is in AGENTS.md ▸ Decisions ▸ Agent sessions.
// Served by apelin-agent (Workers/Agent; Packages/ApelinAgent) through the host.

/// What a run is allowed to do, as the composer's pill sets it. Sent with
/// every prompt, because it can change between messages; the approval mode
/// answers when the user is asked, this one answers whether the work happens.
public enum AgentRunMode: String, Codable, Sendable, CaseIterable {
    /// Read and answer: no edit, no build, no install.
    case plan
    /// Work as the approval mode allows.
    case build
    /// A build run that stops asking.
    case auto

    /// What the agent is told this run may do, written into the message's
    /// `<system-state>`.
    public var instruction: String {
        switch self {
        case .plan:
            "This run is a plan: read what you need — the files, the log, the read-only commands of shell_run's presets (ls, cat, head, tail, wc, file, stat, plutil -p, and git status, git diff, git log) — write the steps with apelin_todo_write, and answer with what you would change and why. Do not edit, create or delete a file, and do not build, install or run anything that changes the device."
        case .build:
            "This run is a build: make the change the user asked for, as the approval mode allows."
        case .auto:
            "This run is automatic: make the change the user asked for without stopping to ask, except where a rule below still asks."
        }
    }
}

public enum ApprovalMode: String, Codable, Sendable {
    /// Everything runs, except a shell_run as root, which asks every time.
    case relaxed
    /// Project edits and the preset list run; anything else is confirmed.
    case confirm
    /// Everything Relaxed runs, and shell_run as root too, without asking.
    case full

    /// Whether the session asks before the risky steps Relaxed and Full
    /// let through: only Strict (`confirm`) does.
    public var asks: Bool {
        self == .confirm
    }
}

public enum ApprovalDecision: String, Codable, Sendable {
    case approve
    case deny
}

/// How far an approval reaches.
public enum ApprovalScope: String, Codable, Sendable {
    /// The call that asked, once.
    case once
    /// Identical calls for the rest of the session, where the request
    /// offered it (`allowsSessionScope`); for shell_run the host records a
    /// grant for that command in that working directory.
    case session
}

public struct AgentSessionSummary: Codable, Sendable, Equatable {
    public var sessionID: String
    public var task: TaskHandle
    public var projectID: String?
    /// The project's folder under `Projects/`; nil for a temporary chat.
    public var projectName: String?
    public var title: String?
    public var state: TaskState
    public var updatedAt: Date
    /// The session whose agent opened this one (`agentOpen` from an agent);
    /// nil for one the app opened.
    public var parentSessionID: String?
    /// 仅供新接管会话初始化，不跟随父会话的后续变化。
    public var initialModelGroupID: String?
    /// What opened it besides the app or an agent: `wechat` for a
    /// conversation a chat channel opened (`AgentOpenRequest.origin`). The
    /// app takes one of these in even though no chat of its own opened it,
    /// so a conversation held from a phone can be read here too.
    public var origin: String?

    public init(
        sessionID: String,
        task: TaskHandle,
        projectID: String? = nil,
        projectName: String? = nil,
        title: String? = nil,
        state: TaskState,
        updatedAt: Date,
        parentSessionID: String? = nil,
        origin: String? = nil,
        initialModelGroupID: String? = nil,
    ) {
        self.initialModelGroupID = initialModelGroupID
        self.sessionID = sessionID
        self.task = task
        self.projectID = projectID
        self.projectName = projectName
        self.title = title
        self.state = state
        self.updatedAt = updatedAt
        self.parentSessionID = parentSessionID
        self.origin = origin
    }
}

/// Conversations an agent opens and talks to (2026-10-22).
///
/// An agent may call `agentOpen`, `agentPrompt`, `agentList` and
/// `agentAttach`, and `agentAbort` and `agentClose` for the sessions it
/// opened. The host decides what it may not: a new session is in the
/// caller's own project, or in another one the request names (never a
/// temporary one), under the caller's current approval mode, with a first
/// prompt; a prompt goes to another session as the user's message marked
/// `fromSessionID`, with no approval mode, provider, model or attachment of
/// the caller's; a list names one project's sessions and an attach reads
/// only a session's of a project the caller may reach. Under Confirm,
/// reaching another project takes the user's approval: an open or a prompt
/// one the app gave for exactly it, a list or an attach one the app gave
/// this session for that project. `agentApprove`, `agentSteer` and
/// `agentCompact` stay the app's. At most `maximumOpenChildren` sessions an
/// agent opened run in a project at once, and a chain of openings is at
/// most `maximumDepth` deep.
public enum AgentConversations {
    public static let maximumOpenChildren = 6
    /// A conversation the app opened is depth 0; one it opens is 1.
    public static let maximumDepth = 2
    /// The event the host appends to the opener's task when an agent opens
    /// a session: {sessionID, task: {taskID, kind}, title?, prompt,
    /// projectID, projectName}. The app adopts it as a conversation of that
    /// project, which may be another than the opener's.
    public static let openedEventKind = "conversationOpened"
}

/// Links the app opens (`apelin://`), which an agent hands the user beside
/// a conversation or project it opened or points to.
public enum ApelinLink {
    public static let scheme = "apelin"

    /// `apelin://conversation/<session ID>`: that conversation, its project selected.
    public static func conversation(_ sessionID: String) -> String {
        "\(scheme)://conversation/\(sessionID)"
    }

    /// `apelin://project/<projectID>`: that project.
    public static func project(_ projectID: String) -> String {
        "\(scheme)://project/\(projectID)"
    }
}

/// Which provider a session talks to, and what Settings ▸ Model Providers
/// signs in to: every login kwwk offers, each kept under one kwwk store id
/// (in brackets). Credentials are never part of a request: the agent reads
/// them from the keychain by that id. The first four are the original
/// names; a case is never renamed on the wire.
///
/// On the wire a provider is one string, its case's name. A further
/// OpenAI-compatible endpoint is `openAICompatible.<number>`, so whatever
/// is kept by provider (a sign-in, its enabled models, the composer's
/// model) is kept for each endpoint by itself.
public enum AgentProvider: Hashable, Sendable {
    /// GitHub Copilot (kwwk's `github-copilot` credential).
    case githubCopilot
    /// Anthropic's Messages API with an API key (`anthropic-api-key`).
    case anthropic
    /// Anthropic with an OAuth sign-in (`anthropic`).
    case anthropicOAuth
    /// An OpenAI-compatible endpoint (`openai-compatible`; the base URL is
    /// stored with the key).
    case openAICompatible

    // Subscriptions kwwk signs in to (`OAuthSubscriptions.providers`).

    /// ChatGPT Plus or Pro through Codex (`openai-codex`).
    case openAICodex
    /// Cursor (`cursor`).
    case cursor
    /// Devin, Windsurf's and Cognition's (`devin`).
    case devin
    /// Kiro, through AWS Builder ID, Google or GitHub (`kiro`).
    case kiro
    /// Qoder, qoder.com (`qoder`).
    case qoder
    /// Qoder CN, qoder.cn (`qoder-cn`).
    case qoderCN
    /// WorkBuddy, Tencent's CodeBuddy plan, China build (`workbuddy`).
    case workBuddy
    /// WorkBuddy AI, the international build (`workbuddy-ai`).
    case workBuddyAI
    /// Trae CN, ByteDance's IDE, China build (`trae`).
    case trae
    /// Trae, the international build (`trae-intl`).
    case traeIntl
    /// Raccoon, SenseTime's office assistant, signed in to through its
    /// portal (`raccoon`).
    case raccoon
    /// Kimi For Coding, Moonshot's coding plan (`kimi-coding`).
    case kimiCoding
    /// Kimi For Coding Global, the kimi.ai coding plan (`kimi-coding-ai`).
    case kimiCodingGlobal
    /// xAI Grok, SuperGrok or X Premium (`xai`).
    case xai
    /// Google AI Ultra plan, signed in with Google OAuth (`google-ai-ultra`).
    case googleAIUltra
    /// Z.ai's GLM Coding Plan (`zai`).
    case zai
    /// BigModel's GLM Coding Plan, bigmodel.cn (`zai-coding-cn`).
    case zaiCodingCN
    /// OpenRouter, by a browser sign-in that mints a key or by a typed key
    /// (`openrouter`).
    case openRouter

    // Keys kwwk keeps in its API-key shape.

    /// OpenAI's API with an API key (`openai-api-key`).
    case openAI
    /// Google AI Studio's Gemini API with an API key (`google-api-key`).
    case google
    /// DeepSeek's API with its own API key (`deepseek-api-key`).
    case deepSeek
    /// OpenCode Go, opencode.ai's coding subscription, with an OpenCode
    /// Console key (`opencode-go`).
    case openCodeGo
    /// OpenCode Zen, opencode.ai's pay-as-you-go gateway, with an OpenCode
    /// Console key (`opencode`).
    case openCodeZen

    /// One more OpenAI-compatible endpoint beside the first, with a key,
    /// base URL and models of its own (`openai-compatible.<number>`). They
    /// are numbered from 2 as the user adds them (#60: there was one
    /// endpoint, and adding another replaced it).
    case openAICompatibleEndpoint(Int)
}

extension AgentProvider: RawRepresentable, Codable {
    /// The numbers a further endpoint takes: the first is `openAICompatible`.
    public static let endpointNumbers = 2 ... 99

    private static let endpointPrefix = "openAICompatible."

    public var rawValue: String {
        switch self {
        case .githubCopilot: "githubCopilot"
        case .anthropic: "anthropic"
        case .anthropicOAuth: "anthropicOAuth"
        case .openAICompatible: "openAICompatible"
        case .openAICodex: "openAICodex"
        case .cursor: "cursor"
        case .devin: "devin"
        case .kiro: "kiro"
        case .qoder: "qoder"
        case .qoderCN: "qoderCN"
        case .workBuddy: "workBuddy"
        case .workBuddyAI: "workBuddyAI"
        case .trae: "trae"
        case .traeIntl: "traeIntl"
        case .raccoon: "raccoon"
        case .kimiCoding: "kimiCoding"
        case .kimiCodingGlobal: "kimiCodingGlobal"
        case .xai: "xai"
        case .googleAIUltra: "googleAIUltra"
        case .zai: "zai"
        case .zaiCodingCN: "zaiCodingCN"
        case .openRouter: "openRouter"
        case .openAI: "openAI"
        case .google: "google"
        case .deepSeek: "deepSeek"
        case .openCodeGo: "openCodeGo"
        case .openCodeZen: "openCodeZen"
        case let .openAICompatibleEndpoint(number): Self.endpointPrefix + String(number)
        }
    }

    public init?(rawValue: String) {
        if let fixed = Self.byName[rawValue] {
            self = fixed
            return
        }
        // Digits alone, with no sign, space or leading zero: one spelling a number.
        guard rawValue.hasPrefix(Self.endpointPrefix),
              let number = Int(rawValue.dropFirst(Self.endpointPrefix.count)),
              Self.endpointNumbers.contains(number),
              Self.endpointPrefix + String(number) == rawValue
        else { return nil }
        self = .openAICompatibleEndpoint(number)
    }

    private static let byName = Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, $0) })

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let name = try container.decode(String.self)
        guard let provider = Self(rawValue: name) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "unknown provider \(name)")
        }
        self = provider
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension AgentProvider: CaseIterable {
    /// Every provider there is to sign in to. A further OpenAI-compatible
    /// endpoint is not one of them: it exists once the user adds it.
    public static let allCases: [AgentProvider] = [
        .githubCopilot,
        .anthropic,
        .anthropicOAuth,
        .openAICompatible,
        .openAICodex,
        .cursor,
        .devin,
        .kiro,
        .qoder,
        .qoderCN,
        .workBuddy,
        .workBuddyAI,
        .trae,
        .traeIntl,
        .raccoon,
        .kimiCoding,
        .kimiCodingGlobal,
        .xai,
        .googleAIUltra,
        .zai,
        .zaiCodingCN,
        .openRouter,
        .openAI,
        .google,
        .deepSeek,
        .openCodeGo,
        .openCodeZen,
    ]
}

/// 已不再提供的服务商；旧 wire 名称和凭据存储 ID 仅供升级清理残留数据。
public struct RetiredAgentProvider: Sendable, Equatable {
    public var name: String
    public var storeID: String

    public init(name: String, storeID: String) {
        self.name = name
        self.storeID = storeID
    }
}

public extension AgentProvider {
    /// Antigravity 曾在 0.3.7–0.4.11 提供；kwwk 0.1.139 移除了仅依赖 AirRelay 的 `agy` 集成。
    static let retired: [RetiredAgentProvider] = [
        RetiredAgentProvider(name: "antigravity", storeID: "antigravity"),
        RetiredAgentProvider(name: "antigravity", storeID: "agy"),
    ]

    /// The provider whose sign-in form, transport and name this one has:
    /// itself, and `openAICompatible` for a further endpoint.
    var kind: AgentProvider {
        if case .openAICompatibleEndpoint = self {
            .openAICompatible
        } else {
            self
        }
    }
}

/// A provider/model pair used by an auxiliary agent operation.
public struct AgentModelSelection: Codable, Sendable, Equatable, Hashable {
    public var provider: AgentProvider
    public var accountID: String?
    public var model: String

    public init(provider: AgentProvider, accountID: String? = nil, model: String) {
        self.provider = provider
        self.accountID = accountID
        self.model = model
    }
}

/// App-wide model defaults. Missing entries follow the conversation model.
public struct AgentModelDefaults: Codable, Sendable, Equatable, Hashable {
    public var promptRewrite: AgentModelSelection?
    public var compression: AgentModelSelection?
    public var title: AgentModelSelection?
    public var vision: AgentModelSelection?
    public var imageGeneration: AgentModelSelection?
    /// The model a conversation an agent opens starts with
    /// (`apelin_conversation_create`). Absent leaves it on the model of the
    /// conversation that opened it.
    public var derivedConversation: AgentModelSelection?
    /// Nil preserves the worker's defaults for requests from older clients.
    /// Zero asks the app to try after each completed turn.
    public var automaticCompressionThreshold: Double?
    public var automaticCompressionEnabled: Bool?
    public var compressionRetention: Double?

    public init(
        promptRewrite: AgentModelSelection? = nil,
        compression: AgentModelSelection? = nil,
        title: AgentModelSelection? = nil,
        vision: AgentModelSelection? = nil,
        imageGeneration: AgentModelSelection? = nil,
        derivedConversation: AgentModelSelection? = nil,
        automaticCompressionThreshold: Double? = nil,
        automaticCompressionEnabled: Bool? = nil,
        compressionRetention: Double? = nil,
    ) {
        self.promptRewrite = promptRewrite
        self.compression = compression
        self.title = title
        self.vision = vision
        self.imageGeneration = imageGeneration
        self.derivedConversation = derivedConversation
        self.automaticCompressionThreshold = automaticCompressionThreshold
        self.automaticCompressionEnabled = automaticCompressionEnabled
        self.compressionRetention = compressionRetention
    }
}

public enum AgentReasoningEffort: String, Codable, Sendable, CaseIterable {
    case off, minimal, low, medium, high, xhigh, max
}

/// The processing tiers Apelin offers above the provider's standard one,
/// by kwwk's `ServiceTier` names: `priority` (Codex's Fast) and
/// `ultrafast`. A model is offered only those its provider's catalog lists
/// for it (`AgentAccount.serviceTiers`); absent is the standard tier.
public enum AgentServiceTier: String, Codable, Sendable, CaseIterable {
    case priority, ultrafast
}

/// What the app's model settings say a model's own record does not, or says
/// better: the two figures a conversation is read against, and what the model
/// itself takes.
public struct AgentModelParameters: Codable, Sendable, Equatable, Hashable {
    /// Tokens the conversation may take before the agent compacts it: the
    /// window the composer's ring is drawn against.
    public var contextWindow: Int?
    /// The most a reply may be.
    public var maxTokens: Int?
    /// Whether the model takes images. Absent leaves what the catalog says;
    /// `false` is a model a relay serves as text only, `true` one whose own
    /// record does not say so.
    public var acceptsImages: Bool?
    /// Whether the model thinks before it answers. Absent leaves what the
    /// catalog says.
    public var reasoning: Bool?
    /// Whether the catalog's figures apply at all. Absent is on; `false` is an
    /// endpoint that refuses a figure it does not honour, and leaves the model
    /// with nothing its entry says.
    public var followsCatalog: Bool?
    /// 未指定或空列表沿用模型支持的推理档位。
    public var reasoningEfforts: [AgentReasoningEffort]?
    /// 未指定时自动选择，空列表明确关闭可选的加速档位。
    public var serviceTiers: [AgentServiceTier]?
    /// 仅对当前账号的这个模型生效。留空时沿用账号接口格式。
    public var wireAPI: String?

    public init(
        contextWindow: Int? = nil,
        maxTokens: Int? = nil,
        acceptsImages: Bool? = nil,
        reasoning: Bool? = nil,
        followsCatalog: Bool? = nil,
        reasoningEfforts: [AgentReasoningEffort]? = nil,
        serviceTiers: [AgentServiceTier]? = nil,
        wireAPI: String? = nil,
    ) {
        self.contextWindow = contextWindow
        self.maxTokens = maxTokens
        self.acceptsImages = acceptsImages
        self.reasoning = reasoning
        self.followsCatalog = followsCatalog
        self.reasoningEfforts = reasoningEfforts
        self.serviceTiers = serviceTiers
        self.wireAPI = wireAPI
    }

    /// Whether anything here overrides the model's own record.
    public var hasAnythingToSay: Bool {
        contextWindow != nil || maxTokens != nil || acceptsImages != nil
            || reasoning != nil || followsCatalog != nil
            || reasoningEfforts?.isEmpty == false || serviceTiers != nil || wireAPI?.isEmpty == false
    }
}

/// What a model was read as: the catalog entry a conversation found for it,
/// and the figures that entry gave, so the settings page can show them beside
/// the app's own.
public struct AgentModelCapabilities: Codable, Sendable, Equatable, Hashable {
    /// The window the entry names.
    public var contextWindow: Int?
    /// The reply ceiling the entry names.
    public var maxTokens: Int?
    /// Whether it takes images.
    public var acceptsImages: Bool?
    /// Whether it thinks before it answers.
    public var reasoning: Bool?
    /// Input modalities the catalog names, in models.dev's own words:
    /// `text`, `image`, `pdf`, `audio`, `video`. Absent when the catalog did
    /// not say; `acceptsImages` stays for callers that only need that one bit.
    public var inputModalities: [String]?
    /// The entry's own name, as the catalog spells it: `deepseek-v4.1-flash`.
    public var catalogName: String?
    /// What the catalog calls the model in words, where that is not the id
    /// again: `DeepSeek V4.1 Flash`. The name a list shows; the id stays what a
    /// conversation sends.
    public var catalogTitle: String?
    /// The catalog it came from: a provider key of the one kwwk bundles
    /// (`deepseek`), or `models.dev`'s (`anthropic`).
    public var catalogProvider: String?
    /// 可来自实时列表、同系列继承、内置目录或 models.dev。
    public var source: String?
    /// 仅供显示，不能据此替换用户在账号选定的格式。
    public var wireAPI: String?

    public init(
        contextWindow: Int? = nil,
        maxTokens: Int? = nil,
        acceptsImages: Bool? = nil,
        reasoning: Bool? = nil,
        inputModalities: [String]? = nil,
        catalogName: String? = nil,
        catalogTitle: String? = nil,
        catalogProvider: String? = nil,
        source: String? = nil,
        wireAPI: String? = nil,
    ) {
        self.contextWindow = contextWindow
        self.maxTokens = maxTokens
        self.acceptsImages = acceptsImages
        self.reasoning = reasoning
        self.inputModalities = inputModalities
        self.catalogName = catalogName
        self.catalogTitle = catalogTitle
        self.catalogProvider = catalogProvider
        self.source = source
        self.wireAPI = wireAPI
    }
}

public enum WorkflowAction: String, Codable, Sendable, CaseIterable {
    case start, approve, revise, repair, accept, retry, cancel, status
}

public struct WorkflowStatus: Codable, Sendable {
    public let phase: String
    public let revision: UUID
    public let choices: WorkflowRequest
    public let checkpoint: String?
    public let issues: [String]

    public init(phase: String, revision: UUID, choices: WorkflowRequest, checkpoint: String?, issues: [String]) {
        self.phase = phase
        self.revision = revision
        self.choices = choices
        self.checkpoint = checkpoint
        self.issues = issues
    }
}

public struct WorkflowModel: Codable, Sendable, Hashable {
    public var provider: AgentProvider
    public var model: String
    public var accountID: String?
    /// 只冻结本账号、本模型的显式覆盖；没有覆盖时继续沿用账号配置。
    public var parameters: AgentModelParameters?

    public init(provider: AgentProvider, model: String, accountID: String? = nil) {
        self.provider = provider
        self.model = model
        self.accountID = accountID
    }
}

/// 每次发送都携带独立快照，不随编辑器里的排序变化。
public struct AgentModelGroup: Codable, Hashable, Sendable, Identifiable {
    public typealias Member = WorkflowModel
    public enum Strategy: String, Codable, Hashable, Sendable { case fallback, roundRobin }
    public enum FallbackPolicy: String, Codable, Hashable, Sendable { case `default`, always }

    public var id: String
    public var name: String
    public var members: [Member]
    public var strategy: Strategy
    public var fallbackPolicy: FallbackPolicy

    public init(
        id: String = UUID().uuidString, name: String, members: [Member],
        strategy: Strategy = .fallback, fallbackPolicy: FallbackPolicy = .default,
    ) {
        self.id = id
        self.name = name
        self.members = members
        self.strategy = strategy
        self.fallbackPolicy = fallbackPolicy
    }
}

public struct WorkflowRequest: Codable, Sendable, Equatable {
    public var action: WorkflowAction
    public var revision: UUID?
    public var changeModels: Bool?
    public var design, implementation, review: WorkflowModel

    public init(action: WorkflowAction, design: WorkflowModel, implementation: WorkflowModel, review: WorkflowModel) {
        self.action = action
        self.design = design
        self.implementation = implementation
        self.review = review
    }
}

public struct AgentOpenRequest: OperationRequest {
    public var modelGroup: AgentModelGroup?
    public var workflowOnly: Bool?
    public typealias Response = AgentOpenResponse
    public static let operation = AppOperation.agentOpen
    /// The project's `projectID`; or name it with `projectName`.
    public var projectID: String?
    /// `Projects/<name>`, when the caller knows the name rather than the id.
    public var projectName: String?
    /// A UUID-named workspace under Temporary, when this chat has no project.
    public var temporaryID: String?
    /// Reopen the same persisted conversation after its worker has ended.
    public var sessionID: String?
    /// The provider; nil is GitHub Copilot.
    public var provider: AgentProvider?
    /// 会话使用的凭据存储 ID；未提供时沿用首账号。
    public var accountID: String?
    /// A model identifier from the app's model settings; nil is the default.
    public var model: String?
    /// Defaults for auxiliary operations in this session.
    public var modelDefaults: AgentModelDefaults?
    public var approvalMode: ApprovalMode
    /// Ask Before Using the Screen (`ScreenConsent`): nil is on. An agent's
    /// open takes its opener's, whatever it sends.
    public var asksBeforeScreen: Bool?
    /// 独立解锁授权：未传时关闭；代理子会话继承发起会话的值。
    public var allowsUnlock: Bool?
    public var reasoningEffort: AgentReasoningEffort?
    public var serviceTier: AgentServiceTier?
    /// The model's own figures for this choice, as the app's model settings
    /// have them: nil leaves what the model's record says.
    public var modelParameters: AgentModelParameters?
    /// The reader's standing instructions, from Settings ▸ Agent ▸ Prompt
    /// Injection: the text the system prompt carries before anything else.
    /// The app sends it; a conversation an agent opens has its opener's. An
    /// open of a session that is already running answers with its task and
    /// reaches no worker, so a chat opened before the setting changed hears it
    /// through every prompt instead (`AgentPromptRequest.promptInjection`).
    public var promptInjection: String?
    /// The MCP servers from Settings at this session's open. Existing
    /// sessions keep their connections; a new session uses later edits.
    public var mcpServers: [MCPConnection]?
    /// The model's context window and largest reply as the user set them
    /// (`AgentModelLimits`); absent, or a field of it, is automatic.
    public var modelLimits: AgentModelLimits?
    /// The reader enabled automatic continuation after a network failure for this conversation.
    public var continueOnNetworkFailure: Bool?
    /// A first prompt, submitted as soon as the session is open.
    public var prompt: String?
    /// 会话打开时携带的首条消息，其运行模式应用于本轮。
    public var runMode: AgentRunMode?
    /// App 为首条消息生成的本地消息 ID。代理子会话留空；有值时，
    /// worker 会回传此 ID，使 App 用真实事件替换乐观显示的消息，避免重复。
    public var messageID: UUID?
    /// End the session (its task) when the first run finishes: `succeeded`
    /// when it completed, `failed` or `cancelled` otherwise. For headless
    /// runs that follow the session task until it ends.
    public var closeWhenFinished: Bool?
    /// A name for the conversation, from an agent's apelin_conversation_create;
    /// the host keeps it as the session's title and puts it on
    /// `conversationOpened`.
    public var title: String?
    /// Written by the host, never the caller's (it drops what a caller
    /// sends): the app is continuing a conversation no message has reached
    /// since this session host started, so the device may have rebooted and
    /// roothide may have renamed the bootstrap's root since it last ran. The
    /// worker says so in the next message's `<system-state>` when the
    /// conversation has history.
    public var hostRestarted: Bool?
    /// What opened the conversation besides the app: a chat channel names
    /// itself (`"wechat"`), and the host records it so the app lists the
    /// conversation and can read it. An agent's open carries none.
    public var origin: String?
    /// Written by the host for a conversation an agent opened, never the
    /// caller's: the conversation whose agent opened this one. The worker
    /// keeps it and names it in the next message's `<system-state>`, so the
    /// agent knows which conversation its turns are reported back to
    /// (`AgentTurnReport`). Nil for one the app opened.
    public var openerSessionID: String?

    /// The delegation contract the host committed for a conversation an
    /// agent opened, written by the host, never the caller's: the objective,
    /// the acceptance criteria and the steps that bound this conversation's
    /// work. The worker keeps it and offers it to its agent as the snapshot
    /// it works to; holding it grants nothing — every mutation is still the
    /// host's to enforce. Nil for a conversation with no delegation.
    public var delegationBrief: AgentDelegationBrief?

    public init(
        projectID: String? = nil,
        projectName: String? = nil,
        temporaryID: String? = nil,
        sessionID: String? = nil,
        provider: AgentProvider? = nil,
        accountID: String? = nil,
        model: String? = nil,
        modelDefaults: AgentModelDefaults? = nil,
        approvalMode: ApprovalMode = .confirm,
        asksBeforeScreen: Bool? = nil,
        allowsUnlock: Bool? = nil,
        reasoningEffort: AgentReasoningEffort? = nil,
        serviceTier: AgentServiceTier? = nil,
        modelParameters: AgentModelParameters? = nil,
        promptInjection: String? = nil,
        mcpServers: [MCPConnection]? = nil,
        modelLimits: AgentModelLimits? = nil,
        continueOnNetworkFailure: Bool? = nil,
        prompt: String? = nil,
        runMode: AgentRunMode? = nil,
        messageID: UUID? = nil,
        closeWhenFinished: Bool? = nil,
        title: String? = nil,
        hostRestarted: Bool? = nil,
        origin: String? = nil,
        openerSessionID: String? = nil,
        delegationBrief: AgentDelegationBrief? = nil,
    ) {
        self.projectID = projectID
        self.projectName = projectName
        self.temporaryID = temporaryID
        self.sessionID = sessionID
        self.provider = provider
        self.accountID = accountID
        self.model = model
        self.modelDefaults = modelDefaults
        self.approvalMode = approvalMode
        self.asksBeforeScreen = asksBeforeScreen
        self.allowsUnlock = allowsUnlock
        self.reasoningEffort = reasoningEffort
        self.serviceTier = serviceTier
        self.modelParameters = modelParameters
        self.promptInjection = promptInjection
        self.mcpServers = mcpServers
        self.modelLimits = modelLimits
        self.continueOnNetworkFailure = continueOnNetworkFailure
        self.prompt = prompt
        self.runMode = runMode
        self.messageID = messageID
        self.closeWhenFinished = closeWhenFinished
        self.title = title
        self.hostRestarted = hostRestarted
        self.origin = origin
        self.openerSessionID = openerSessionID
        self.delegationBrief = delegationBrief
    }
}

public struct AgentOpenResponse: Codable, Sendable, Equatable {
    public var sessionID: String
    public var task: TaskHandle

    public init(sessionID: String, task: TaskHandle) {
        self.sessionID = sessionID
        self.task = task
    }
}

/// Input files travel as descriptors; names are display metadata, never paths.
/// Ties a video the user attached to the frames taken from it, which travel as attachments of their own (issue #121).
public struct AgentVideoPart: Codable, Sendable, Hashable {
    public static let maximumFrames = 8
    /// Shared by the video file and its frames within one message.
    public var id: String
    public var name: String
    public var duration: Double?
    /// Where this frame sits in the video, in seconds; nil for the video file itself.
    public var time: Double?

    public init(id: String, name: String, duration: Double? = nil, time: Double? = nil) {
        self.id = id; self.name = name; self.duration = duration; self.time = time
    }

    /// Leaves frames out across the whole video instead of cutting off one end.
    public static func evenly<Item>(_ items: [Item], keeping count: Int) -> [Item] {
        guard count > 0 else { return [] }
        guard items.count > count else { return items }
        return (0 ..< count).map { items[(2 * $0 + 1) * items.count / (2 * count)] }
    }
}

public struct AgentInputAttachment: Codable, Sendable, Equatable {
    public var descriptor: DescriptorSlot
    public var name: String
    public var mimeType: String
    public var video: AgentVideoPart?
    public init(descriptor: DescriptorSlot, name: String, mimeType: String, video: AgentVideoPart? = nil) {
        self.descriptor = descriptor; self.name = name; self.mimeType = mimeType; self.video = video
    }
}

public struct AgentAttachment: Codable, Sendable, Hashable {
    public var path: String
    public var name: String
    public var mimeType: String
    public var video: AgentVideoPart?
    public init(path: String, name: String, mimeType: String, video: AgentVideoPart? = nil) {
        self.path = path; self.name = name; self.mimeType = mimeType; self.video = video
    }
}

public enum AgentMessageDelivery: String, Codable, Sendable, CaseIterable {
    /// A complete new run after the active run succeeds.
    case queue
    /// Guide the active run at its next input boundary; idle falls back to queue.
    case steer
}

public struct AgentPromptRequest: OperationRequest {
    public var modelGroup: AgentModelGroup?
    public var workflow: WorkflowRequest?
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentPrompt
    public var sessionID: String
    /// 发送方已打开的任务。旧客户端未提供时仍按当前会话投递。
    public var expectedTask: TaskID?
    public var text: String
    public var messageID: UUID?
    public var provider: AgentProvider?
    /// 会话使用的凭据存储 ID；未提供时沿用首账号。
    public var accountID: String?
    public var model: String?
    /// Updated app-wide auxiliary model defaults for this session.
    public var modelDefaults: AgentModelDefaults?
    public var reasoningEffort: AgentReasoningEffort?
    public var serviceTier: AgentServiceTier?
    /// The model's own figures for this choice, as the app's model settings
    /// have them: nil leaves what the model's record says.
    public var modelParameters: AgentModelParameters?
    /// The model's limits as the user set them, read with the provider and
    /// model as effort and tier are; absent is automatic.
    public var modelLimits: AgentModelLimits?
    /// Current per-chat policy; the host drops it from prompts sent by agents.
    public var continueOnNetworkFailure: Bool?
    public var attachments: [AgentInputAttachment]?
    public var approvalMode: ApprovalMode?
    /// Ask Before Using the Screen (`ScreenConsent`), as the app has it now;
    /// nil leaves the session's as it is, as a nil `approvalMode` does. The
    /// host drops it from an agent's prompt.
    public var asksBeforeScreen: Bool?
    /// 独立解锁授权：新会话未传时关闭；已有会话未传时保留原值。
    public var allowsUnlock: Bool?
    /// What this run is allowed to do, from the composer's pill: `plan` reads
    /// and answers without changing anything, `build` works as the approval
    /// mode allows, `auto` is a build run that stops asking. Not the approval
    /// mode under another name: that one says when the user is asked, this one
    /// says whether the work happens at all. The worker writes it into the
    /// message's `<system-state>`, which is where a setting that can change
    /// between messages belongs (the system prompt is the session's snapshot).
    public var runMode: AgentRunMode?
    /// The reader's standing instructions (Settings ▸ Agent ▸ Prompt
    /// Injection), as the app has them now, carried by every prompt so a
    /// conversation that is already open hears the switch too: the text while
    /// it is on, "" while it is off or nothing is written, which withdraws
    /// instructions that session opened with. nil leaves the session's as it
    /// is, as a nil `approvalMode` does; an agent's prompt carries none.
    public var promptInjection: String?
    /// The session whose agent sent this, written by the host for an
    /// agent's prompt and cleared for the app's; the worker records it on
    /// the `prompt` event as `from`.
    public var fromSessionID: String?
    /// What sent this prompt besides the app: a chat channel names itself
    /// (`ChatChannel.weChat`). The worker tells the model in this message's
    /// `<system-state>`, so it knows the reader is in another app, and
    /// records it on the `prompt` event as `source`, which the app shows over
    /// the bubble. A prompt from a conversation's agent carries none.
    public var source: String?
    /// Absent on older callers means queue. Only an explicit steer guides a live run.
    public var delivery: AgentMessageDelivery?
    /// Turns of conversations this session opened that ended, reported by
    /// the host (`AgentTurnReport`). A host fact about other conversations,
    /// never a command: the message keeps its sender, a report never wakes a
    /// stopped queue and never names the chat, and a redelivered one is
    /// dropped rather than read twice (its `key`). The batch travels with the
    /// message (`PendingMessage.reports`) so a reopened worker still holds it.
    public var reports: [AgentTurnReport]?

    public init(
        sessionID: String,
        text: String,
        messageID: UUID? = nil,
        attachments: [AgentInputAttachment]? = nil,
        provider: AgentProvider? = nil,
        accountID: String? = nil,
        model: String? = nil,
        modelDefaults: AgentModelDefaults? = nil,
        reasoningEffort: AgentReasoningEffort? = nil,
        serviceTier: AgentServiceTier? = nil,
        modelLimits: AgentModelLimits? = nil,
        continueOnNetworkFailure: Bool? = nil,
        approvalMode: ApprovalMode? = nil,
        asksBeforeScreen: Bool? = nil,
        allowsUnlock: Bool? = nil,
        runMode: AgentRunMode? = nil,
        promptInjection: String? = nil,
        fromSessionID: String? = nil,
        source: String? = nil,
        delivery: AgentMessageDelivery? = nil,
        modelParameters: AgentModelParameters? = nil,
        reports: [AgentTurnReport]? = nil,
        expectedTask: TaskID? = nil,
    ) {
        self.sessionID = sessionID
        self.expectedTask = expectedTask
        self.text = text
        self.messageID = messageID
        self.provider = provider
        self.accountID = accountID
        self.model = model
        self.modelDefaults = modelDefaults
        self.reasoningEffort = reasoningEffort
        self.serviceTier = serviceTier
        self.modelParameters = modelParameters
        self.modelLimits = modelLimits
        self.continueOnNetworkFailure = continueOnNetworkFailure
        self.attachments = attachments
        self.approvalMode = approvalMode
        self.asksBeforeScreen = asksBeforeScreen
        self.allowsUnlock = allowsUnlock
        self.runMode = runMode
        self.promptInjection = promptInjection
        self.fromSessionID = fromSessionID
        self.source = source
        self.delivery = delivery
        self.reports = reports
    }

    /// Attachments one message carries, counting a video and its frames once.
    public static let maximumAttachments = 8

    /// How many attachments the user sees, given the `video` of every file sent.
    public static func attachmentCount(_ videos: [AgentVideoPart?]) -> Int {
        videos.filter { $0 == nil }.count + Set(videos.compactMap { $0?.id }).count
    }

    public var isWithinAttachmentLimits: Bool {
        let videos = (attachments ?? []).map(\.video)
        guard videos.count <= WorkerChannel.maximumDescriptors, Self.attachmentCount(videos) <= Self.maximumAttachments else { return false }
        return Dictionary(grouping: videos.compactMap { $0 }, by: \.id).values.allSatisfy { parts in
            let files = parts.filter { $0.time == nil }.count
            return files <= 1 && parts.count - files <= AgentVideoPart.maximumFrames
        }
    }
}


/// Generates one standalone image using the configured auxiliary image model.
/// Providers with a native image endpoint return real image bytes (PNG/JPEG,
/// usually as Base64); providers without one retain the session's compatibility
/// SVG fallback.
public struct AgentGenerateImageRequest: OperationRequest {
    public typealias Response = AgentGenerateImageResponse
    public static let operation = AppOperation.agentGenerateImage
    public var sessionID: String
    public var prompt: String
    public var modelDefaults: AgentModelDefaults?

    public init(sessionID: String, prompt: String, modelDefaults: AgentModelDefaults? = nil) {
        self.sessionID = sessionID
        self.prompt = prompt
        self.modelDefaults = modelDefaults
    }
}

public struct AgentGeneratedImage: Codable, Sendable, Equatable, Hashable {
    /// Base64-encoded image bytes.
    public var data: String
    public var mimeType: String

    public init(data: String, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
}

public struct AgentGenerateImageResponse: Codable, Sendable, Equatable, Hashable {
    public var image: AgentGeneratedImage

    public init(image: AgentGeneratedImage) {
        self.image = image
    }
}

public struct AgentSteerRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentSteer
    public var sessionID: String
    public var text: String

    public init(sessionID: String, text: String) {
        self.sessionID = sessionID
        self.text = text
    }
}

public struct AgentAbortRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentAbort
    public var sessionID: String
    /// 旧客户端可以省略，带编号的停止请求只对原任务有效。
    public var expectedTask: TaskID?
    public init(sessionID: String, expectedTask: TaskID? = nil) {
        self.sessionID = sessionID
        self.expectedTask = expectedTask
    }
}

/// Compacts the conversation now, as the session does on its own when its
/// context fills: the earlier messages become a summary the model reads,
/// natively where the provider can, and the recent ones stay as they are.
/// The app's alone, between runs: refused `conflict` while a run goes or
/// another compaction does. The answer comes once it has started; the
/// session's task says how it went, `compactionStarted` then
/// `compactionFinished` {outcome, messagesCompacted?, message?, summary?},
/// and `agentAbort` stops it.
public struct AgentCompactRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentCompact
    public var sessionID: String
    public var modelDefaults: AgentModelDefaults?
    public init(sessionID: String, modelDefaults: AgentModelDefaults? = nil) {
        self.sessionID = sessionID
        self.modelDefaults = modelDefaults
    }
}

/// How a compaction ended: the payload of `compactionFinished`.
public struct AgentCompactionResult: Codable, Sendable, Hashable {
    public enum Outcome: String, Codable, Sendable, Hashable {
        /// The earlier messages are a summary now.
        case compacted
        /// Everything is still recent enough to be kept as it is.
        case tooShort
        case cancelled
        case failed
    }

    public var outcome: Outcome
    /// How many messages the summary took the place of, when compacted.
    public var messagesCompacted: Int?
    /// Why it failed, in the provider's words where it gave any.
    public var message: String?
    /// When compacted, the summary the conversation now goes on from, as
    /// the reader sees it: kwwk's recap without its markup. Bounded by the
    /// recap's own budget, about 1,800 tokens. Absent from events recorded
    /// before it was kept.
    public var summary: String?

    public init(outcome: Outcome, messagesCompacted: Int? = nil, message: String? = nil, summary: String? = nil) {
        self.outcome = outcome
        self.messagesCompacted = messagesCompacted
        self.message = message
        self.summary = summary
    }
}

/// Operations on reader input not yet dispatched to a model run.
public enum AgentQueueAction: String, Codable, Sendable {
    case steer, edit, delete, reorder, hold, resume
}

/// App-only management of input waiting for a new complete run.
public struct AgentQueueRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentQueue
    public var sessionID: String
    public var action: AgentQueueAction
    public var messageID: UUID?
    public var text: String?
    public var order: [UUID]?
    /// 停止后的恢复操作与原任务绑定，避免重开后继续另一条队列。
    public var expectedTask: TaskID?

    public init(sessionID: String, action: AgentQueueAction, messageID: UUID? = nil, text: String? = nil,
                order: [UUID]? = nil, expectedTask: TaskID? = nil) {
        self.sessionID = sessionID
        self.action = action
        self.messageID = messageID
        self.text = text
        self.order = order
        self.expectedTask = expectedTask
    }
}

/// 仅主应用的展示标题同步。两个可选字段均为空时只读版本；均有值时
/// 比较版本再写入。随机版本避免超时请求、进程重启或状态修复的迟到写入。
public struct AgentSetTitleRequest: OperationRequest {
    public typealias Response = AgentSetTitleResponse
    public static let operation = AppOperation.agentSetTitle
    public var sessionID: String
    public var title: String?
    public var expectedRevision: UUID?

    public init(sessionID: String, title: String? = nil, expectedRevision: UUID? = nil) {
        self.sessionID = sessionID
        self.title = title
        self.expectedRevision = expectedRevision
    }
}

public struct AgentSetTitleResponse: Codable, Sendable, Equatable {
    public var title: String?
    public var revision: UUID
    public var applied: Bool

    public init(title: String?, revision: UUID, applied: Bool) {
        self.title = title
        self.revision = revision
        self.applied = applied
    }
}

/// The model the next message will use, applied to an already-open session.
/// The next prompt still carries this choice if this update does not arrive.
public struct AgentConfigureRequest: OperationRequest {
    public var modelGroup: AgentModelGroup?
    public typealias Response = AgentConfigureResponse
    public static let operation = AppOperation.agentConfigure
    public var sessionID: String
    public var provider: AgentProvider
    public var accountID: String?
    public var model: String
    public var reasoningEffort: AgentReasoningEffort?
    public var serviceTier: AgentServiceTier?
    public var modelParameters: AgentModelParameters?

    public init(
        sessionID: String,
        provider: AgentProvider,
        accountID: String? = nil,
        model: String,
        reasoningEffort: AgentReasoningEffort? = nil,
        serviceTier: AgentServiceTier? = nil,
        modelParameters: AgentModelParameters? = nil,
    ) {
        self.sessionID = sessionID
        self.provider = provider
        self.accountID = accountID
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.serviceTier = serviceTier
        self.modelParameters = modelParameters
    }
}

public struct AgentConfigureResponse: Codable, Sendable, Equatable {
    /// False when a run was going: nothing changed, and the choice is the
    /// next prompt's to take.
    public var applied: Bool
    /// What the session measured after it applied the model, absent when it
    /// did not apply it.
    public var tokens: Int?
    public var window: Int?

    public init(applied: Bool, tokens: Int? = nil, window: Int? = nil) {
        self.applied = applied
        self.tokens = tokens
        self.window = window
    }
}

public struct AgentApproveRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentApprove
    public var sessionID: String
    public var approvalID: String
    /// 原卡片所属的工作任务；旧客户端不携带该字段。
    public var expectedTask: TaskID?
    public var decision: ApprovalDecision
    /// Absent is `.once`.
    public var scope: ApprovalScope?
    /// The app checked the device owner for this decision (Face ID, Touch
    /// ID or the passcode, or the device has no passcode). The host takes
    /// an approval of a shell_run as root only with it; the console never
    /// sends it, so a script file cannot approve one.
    public var ownerVerified: Bool?
    /// The reader's answer, with `approve`, to a request whose
    /// `detail.question` asked one (`AgentQuestion`); absent for any other.
    public var answer: AgentQuestionAnswer?
    /// What the reader added to their answer, when the card offered a field
    /// for it (a run mode switch does). With approve it is a word about the
    /// run that is starting; a denial carries its reason in the decision
    /// itself, which is what the model reads.
    public var note: String?

    public init(
        sessionID: String,
        approvalID: String,
        decision: ApprovalDecision,
        scope: ApprovalScope? = nil,
        ownerVerified: Bool? = nil,
        answer: AgentQuestionAnswer? = nil,
        note: String? = nil,
        expectedTask: TaskID? = nil,
    ) {
        self.expectedTask = expectedTask
        self.sessionID = sessionID
        self.approvalID = approvalID
        self.decision = decision
        self.scope = scope
        self.ownerVerified = ownerVerified
        self.answer = answer
        self.note = note
    }
}

public struct AgentAttachRequest: TaskAttachRequest {
    public static let operation = AppOperation.agentAttach
    public var taskID: TaskID
    public var afterSeq: EventSeq
    public var waitMilliseconds: Int

    public init(taskID: TaskID, afterSeq: EventSeq = .start, waitMilliseconds: Int = Self.defaultWaitMilliseconds) {
        self.taskID = taskID
        self.afterSeq = afterSeq
        self.waitMilliseconds = waitMilliseconds
    }
}

/// A main-app permission change applied to an already open session.
public struct AgentUpdatePolicyRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentUpdatePolicy
    public var sessionID: String
    public var approvalMode: ApprovalMode?
    public var asksBeforeScreen: Bool?
    public var allowsUnlock: Bool?

    public init(
        sessionID: String,
        approvalMode: ApprovalMode? = nil,
        asksBeforeScreen: Bool? = nil,
        allowsUnlock: Bool? = nil,
    ) {
        self.sessionID = sessionID
        self.approvalMode = approvalMode
        self.asksBeforeScreen = asksBeforeScreen
        self.allowsUnlock = allowsUnlock
    }
}

public struct AgentListRequest: OperationRequest {
    public typealias Response = AgentListResponse
    public static let operation = AppOperation.agentList
    /// Only this project's sessions, named by its `projectID` or its folder;
    /// absent, every project's for the app, the caller's own for an agent in
    /// a project, and every project's it may reach for one in General Chat.
    public var projectID: String?
    public var projectName: String?

    public init(projectID: String? = nil, projectName: String? = nil) {
        self.projectID = projectID
        self.projectName = projectName
    }
}

public struct AgentListResponse: Codable, Sendable, Equatable {
    /// For an agent, the sessions that have not run since the session host
    /// started too, each by its newest task, which has ended.
    public var sessions: [AgentSessionSummary]
    /// How many projects an agent in General Chat may not list without the
    /// user's approval (Strict), left out of a list that named none; absent
    /// when none was.
    public var unreachedProjects: Int?
    public init(sessions: [AgentSessionSummary] = [], unreachedProjects: Int? = nil) {
        self.sessions = sessions
        self.unreachedProjects = unreachedProjects
    }
}

public struct AgentCloseRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentClose
    public var sessionID: String
    /// The app is closing this conversation to delete it. The agent's own
    /// `apelin_conversation_stop(close:)` closes one the user may reopen, and
    /// leaves this nil: what the host still owed a closed conversation stays
    /// until the conversation itself goes.
    public var deleted: Bool?
    public init(sessionID: String, deleted: Bool? = nil) {
        self.sessionID = sessionID
        self.deleted = deleted
    }
}

public extension ApelinService {
    func agentOpen(_ request: AgentOpenRequest = AgentOpenRequest()) async throws -> AgentOpenResponse {
        try await send(request)
    }

    func agentPrompt(sessionID: String, text: String) async throws {
        _ = try await send(AgentPromptRequest(sessionID: sessionID, text: text))
    }

    func agentGenerateImage(sessionID: String, prompt: String, modelDefaults: AgentModelDefaults? = nil) async throws -> AgentGenerateImageResponse {
        try await send(AgentGenerateImageRequest(sessionID: sessionID, prompt: prompt, modelDefaults: modelDefaults))
    }

    func agentSteer(sessionID: String, text: String) async throws {
        _ = try await send(AgentSteerRequest(sessionID: sessionID, text: text))
    }

    @discardableResult
    func agentQueue(_ request: AgentQueueRequest) async throws -> Acknowledged {
        try await send(request)
    }

    func agentAbort(sessionID: String, expectedTask: TaskID? = nil) async throws {
        _ = try await send(AgentAbortRequest(sessionID: sessionID, expectedTask: expectedTask))
    }

    func agentCompact(sessionID: String, modelDefaults: AgentModelDefaults? = nil) async throws {
        _ = try await send(AgentCompactRequest(sessionID: sessionID, modelDefaults: modelDefaults))
    }

    func agentSetTitle(_ request: AgentSetTitleRequest) async throws -> AgentSetTitleResponse {
        try await send(request)
    }

    @discardableResult
    func agentConfigure(_ request: AgentConfigureRequest) async throws -> AgentConfigureResponse {
        try await send(request)
    }

    func agentApprove(
        sessionID: String,
        approvalID: String,
        decision: ApprovalDecision,
        scope: ApprovalScope? = nil,
        ownerVerified: Bool? = nil,
        answer: AgentQuestionAnswer? = nil,
        note: String? = nil,
        expectedTask: TaskID? = nil,
    ) async throws {
        _ = try await send(AgentApproveRequest(
            sessionID: sessionID,
            approvalID: approvalID,
            decision: decision,
            scope: scope,
            ownerVerified: ownerVerified,
            answer: answer,
            note: note,
            expectedTask: expectedTask,
        ))
    }

    func agentUpdatePolicy(
        sessionID: String,
        approvalMode: ApprovalMode? = nil,
        asksBeforeScreen: Bool? = nil,
        allowsUnlock: Bool? = nil,
    ) async throws {
        _ = try await send(AgentUpdatePolicyRequest(
            sessionID: sessionID,
            approvalMode: approvalMode,
            asksBeforeScreen: asksBeforeScreen,
            allowsUnlock: allowsUnlock,
        ))
    }

    func agentAttach(_ request: AgentAttachRequest) async throws -> TaskEventBatch {
        try await send(request)
    }

    func agentList(projectID: String? = nil, projectName: String? = nil) async throws -> AgentListResponse {
        try await send(AgentListRequest(projectID: projectID, projectName: projectName))
    }

    /// `deleted`: the app is deleting this conversation, not just closing it.
    func agentClose(sessionID: String, deleted: Bool? = nil) async throws {
        _ = try await send(AgentCloseRequest(sessionID: sessionID, deleted: deleted))
    }
}
