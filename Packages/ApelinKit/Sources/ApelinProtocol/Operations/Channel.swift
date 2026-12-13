import ApelinCore
import Foundation

// The chat channels Apelin can be reached through: Settings ▸ Other signs
// them in, and the session host owns their credentials and connections.
// An absent selector means WeChat for compatibility with older clients.
// QQ uses a separate binding and accepts private text from its bound owner by default.
// Manual QQ credentials are sent only in sign-in requests from the app.

public enum ChannelKind: String, Codable, Sendable, CaseIterable {
    /// WeChat's ClawBot plugin, text in and out.
    case weChatClawBot
    case qqClawBot
}

/// The names a channel writes into the protocol: `AgentOpenRequest.origin`
/// for the conversation it opens, and `AgentPromptRequest.source` for each
/// message it sends there. One spelling, read by the host, the worker and the
/// app alike.
public enum ChatChannel: Sendable {
    public static let weChat = "wechat"
    public static let qq = "qq"
}

/// Where a channel is in its life.
public enum ChannelPhase: String, Codable, Sendable {
    /// Turned off, or signed out: nothing is read and nothing is sent.
    case off
    /// Asking WeChat for a code to scan.
    case starting
    /// A code is on screen, waiting for the reader's phone.
    case waitingForScan
    /// The phone scanned the code.
    case scanned
    /// WeChat showed a number on the phone and wants it typed in.
    case needsCode
    /// Signed in: messages are read and answered.
    case signedIn
    /// The last attempt failed; `ChannelState.message` says what happened.
    case failed
}

/// A channel as the app sees it: what it is doing and what it is waiting for.
public struct ChannelState: Codable, Sendable, Equatable {
    public var kind: ChannelKind
    public var phase: ChannelPhase
    /// Whether the reader wants this channel on. Off stops the reading and
    /// the answering, and keeps the sign-in.
    public var enabled: Bool
    /// The string to draw as a QR code while signing in.
    public var qrContent: String?
    /// Command shown to the local reader while a manually connected QQ bot awaits pairing.
    public var qqPairingCommand: String?
    /// Nil on older hosts and other channels; only true permits unpaired QQ senders.
    public var qqAllowsUnpairedDMs: Bool?
    /// The paired QQ account's OpenID, shown on the page read-only: a plugin
    /// that talks to the bot with its own AppID and AppSecret needs it, and
    /// there is nowhere else on the device to read it. Nil until paired.
    public var qqOpenID: String?
    /// The bot it is signed in as (`ilink_bot_id`), shown on the page.
    public var account: String?
    /// `Projects/<name>` the conversations live in; nil for a temporary chat.
    public var projectName: String?
    /// What the conversations run under: an approval that is needed is
    /// answered in Apelin, never in WeChat.
    public var approvalMode: ApprovalMode
    /// Why the phase is what it is, in words the page can show. Nil when
    /// there is nothing to say.
    public var message: String?
    /// Whether messages are being read right now.
    public var listening: Bool
    public var signedInAt: Date?
    /// The last message a peer sent, for the page's one line of recent use.
    public var lastMessageAt: Date?

    public init(
        kind: ChannelKind = .weChatClawBot,
        phase: ChannelPhase = .off,
        enabled: Bool = false,
        qrContent: String? = nil,
        account: String? = nil,
        projectName: String? = nil,
        approvalMode: ApprovalMode = .confirm,
        message: String? = nil,
        listening: Bool = false,
        signedInAt: Date? = nil,
        lastMessageAt: Date? = nil,
        qqPairingCommand: String? = nil,
        qqAllowsUnpairedDMs: Bool? = nil,
        qqOpenID: String? = nil
    ) {
        self.kind = kind
        self.phase = phase
        self.enabled = enabled
        self.qrContent = qrContent
        self.qqPairingCommand = qqPairingCommand
        self.qqAllowsUnpairedDMs = qqAllowsUnpairedDMs
        self.qqOpenID = qqOpenID
        self.account = account
        self.projectName = projectName
        self.approvalMode = approvalMode
        self.message = message
        self.listening = listening
        self.signedInAt = signedInAt
        self.lastMessageAt = lastMessageAt
    }
}

/// Reads the channel: its phase, the code to scan when it is waiting for
/// one, and how it is configured. The page polls this while it is showing.
public struct ChannelStatusRequest: OperationRequest {
    public typealias Response = ChannelState
    public static let operation = AppOperation.channelStatus
    /// Absent on older clients; defaults to WeChat in the host.
    public var kind: ChannelKind?
    public init(kind: ChannelKind? = nil) { self.kind = kind }
}

/// Starts (or restarts) the sign-in: a code to scan, and the poll behind it.
/// Turning the channel on is part of it.
public struct ChannelSignInRequest: OperationRequest {
    public typealias Response = ChannelState
    public static let operation = AppOperation.channelSignIn
    /// Absent on older clients; defaults to WeChat in the host.
    public var kind: ChannelKind?
    public var qqCredentials: QQCredentials?

    public struct QQCredentials: Codable, Sendable {
        public let appID: String
        public let appSecret: String

        public init(appID: String, appSecret: String) {
            self.appID = appID
            self.appSecret = appSecret
        }
    }

    public init(kind: ChannelKind? = nil, qqCredentials: QQCredentials? = nil) {
        self.kind = kind
        self.qqCredentials = qqCredentials
    }
}

/// The number WeChat showed on the phone, typed in while signing in.
public struct ChannelVerifyCodeRequest: OperationRequest {
    public typealias Response = ChannelState
    public static let operation = AppOperation.channelVerifyCode
    public var code: String
    public init(code: String) {
        self.code = code
    }
}

/// Changes how the channel behaves. A field that is nil stays as it is;
/// `clearsProject` puts the conversations back in a temporary chat.
public struct ChannelConfigureRequest: OperationRequest {
    public typealias Response = ChannelState
    public static let operation = AppOperation.channelConfigure
    public var kind: ChannelKind?
    public var enabled: Bool?
    public var projectName: String?
    public var approvalMode: ApprovalMode?
    /// The models the app offers, by provider id (`AgentProvider.rawValue`):
    /// what Settings ▸ Models has enabled, read by `/model` so a phone is
    /// offered those and nothing the reader never added. Nil leaves what the
    /// channel was last told.
    public var enabledModels: [String: [String]]?
    /// The language the app's own interface is in, as a tag (`zh-Hans`,
    /// `zh-Hant`, `en`, …): what every reply the channel writes follows, so
    /// a WeChat answer reads the way the app does rather than the way the
    /// daemon's own locale happens to. Nil leaves what it was last told.
    public var language: String?
    public var clearsProject: Bool?
    public var qqAllowsUnpairedDMs: Bool?

    public init(
        enabled: Bool? = nil,
        projectName: String? = nil,
        approvalMode: ApprovalMode? = nil,
        enabledModels: [String: [String]]? = nil,
        language: String? = nil,
        clearsProject: Bool? = nil,
        kind: ChannelKind? = nil,
        qqAllowsUnpairedDMs: Bool? = nil
    ) {
        self.enabled = enabled
        self.projectName = projectName
        self.approvalMode = approvalMode
        self.enabledModels = enabledModels
        self.language = language
        self.clearsProject = clearsProject
        self.qqAllowsUnpairedDMs = qqAllowsUnpairedDMs
        self.kind = kind
    }
}

/// Signs out: tells WeChat this client is stopping, and forgets the
/// credential. The conversations it made stay.
public struct ChannelSignOutRequest: OperationRequest {
    public typealias Response = ChannelState
    public static let operation = AppOperation.channelSignOut
    /// Absent on older clients; defaults to WeChat in the host.
    public var kind: ChannelKind?
    public init(kind: ChannelKind? = nil) { self.kind = kind }
}

/// One plugin notification to the signed-in bot's latest eligible thread.
/// WeChat requires a thread token. QQ answers with a passive reply carrying
/// the latest private message's id when there is one, and with a proactive
/// message of the bot's own otherwise, so a bot allowed to send one is not
/// held to a recent chat. The result reports when delivery was not possible.
public struct ChannelSendRequest: OperationRequest {
    public typealias Response = ChannelSendResult
    public static let operation = AppOperation.channelSend

    /// `ChatChannel.weChat` (default) or `ChatChannel.qq`.
    public var channel: String
    public var title: String
    /// The short body, at most a few hundred characters: what a
    /// notification reads.
    public var text: String
    /// The whole message in Markdown, sent when `text` is empty.
    public var content: String?
    /// The task the push is about, for the channel's own log.
    public var task: String?
    /// `ok` or `failed`, as the plugin records it.
    public var status: String?
    /// Milliseconds since 1970, as the plugin keeps its times.
    public var at: Double?
    /// Optional QQ rich media. The app passes bytes, never a filesystem path.
    public var image: String?
    public var imageData: Data?
    public var imageReadFailed: Bool?
    public static let imageByteLimit = 3 * 1024 * 1024

    public init(
        channel: String = ChatChannel.weChat,
        title: String,
        text: String,
        content: String? = nil,
        task: String? = nil,
        status: String? = nil,
        at: Double? = nil,
        image: String? = nil,
        imageData: Data? = nil,
        imageReadFailed: Bool? = nil
    ) {
        self.channel = channel
        self.title = title
        self.text = text
        self.content = content
        self.task = task
        self.status = status
        self.at = at
        self.image = image
        self.imageData = imageData
        self.imageReadFailed = imageReadFailed
    }

    private enum CodingKeys: String, CodingKey {
        case channel, title, text, content, task, status, at
        case image, imageData, imageReadFailed
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        channel = try container.decodeIfPresent(String.self, forKey: .channel) ?? ChatChannel.weChat
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        content = try container.decodeIfPresent(String.self, forKey: .content)
        task = try container.decodeIfPresent(String.self, forKey: .task)
        status = try container.decodeIfPresent(String.self, forKey: .status)
        at = try container.decodeIfPresent(Double.self, forKey: .at)
        image = try container.decodeIfPresent(String.self, forKey: .image)
        imageData = try container.decodeIfPresent(Data.self, forKey: .imageData)
        imageReadFailed = try container.decodeIfPresent(Bool.self, forKey: .imageReadFailed)
    }
}

/// What became of a push: whether it went, and why not when it did not.
public struct ChannelSendResult: Codable, Sendable, Equatable {
    public var ok: Bool
    /// A sentence the plugin can show or log.
    public var detail: String
    /// The server's id for the message, when it went.
    public var messageID: String?

    public init(ok: Bool, detail: String, messageID: String? = nil) {
        self.ok = ok
        self.detail = detail
        self.messageID = messageID
    }

    /// A push that did not go, with the reason in `detail`.
    public static func failed(_ detail: String) -> ChannelSendResult {
        ChannelSendResult(ok: false, detail: detail)
    }
}

public extension ApelinService {
    func channelStatus(kind: ChannelKind? = nil) async throws -> ChannelState {
        try await send(ChannelStatusRequest(kind: kind))
    }

    /// Starts the sign-in; the page then polls the code's state.
    func channelSignIn(kind: ChannelKind? = nil) async throws -> ChannelState {
        try await send(ChannelSignInRequest(kind: kind))
    }

    func channelSignInQQ(appID: String, appSecret: String) async throws -> ChannelState {
        try await send(ChannelSignInRequest(kind: .qqClawBot,
                                           qqCredentials: .init(appID: appID, appSecret: appSecret)))
    }

    func channelVerifyCode(_ code: String) async throws -> ChannelState {
        try await send(ChannelVerifyCodeRequest(code: code))
    }

    @discardableResult
    func channelConfigure(
        enabled: Bool? = nil,
        projectName: String? = nil,
        approvalMode: ApprovalMode? = nil,
        enabledModels: [String: [String]]? = nil,
        language: String? = nil,
        clearsProject: Bool? = nil,
        kind: ChannelKind? = nil,
        qqAllowsUnpairedDMs: Bool? = nil
    ) async throws -> ChannelState {
        try await send(ChannelConfigureRequest(
            enabled: enabled,
            projectName: projectName,
            approvalMode: approvalMode,
            enabledModels: enabledModels,
            language: language,
            clearsProject: clearsProject,
            kind: kind,
            qqAllowsUnpairedDMs: qqAllowsUnpairedDMs
        ))
    }

    func channelSignOut(kind: ChannelKind? = nil) async throws -> ChannelState {
        try await send(ChannelSignOutRequest(kind: kind))
    }

    /// Sends one message through Apelin's own WeChat sign-in, for a plugin's
    /// push. The answer says whether it went, and why not when it did not.
    @discardableResult
    func channelSend(
        channel: String = ChatChannel.weChat,
        title: String,
        text: String,
        content: String? = nil,
        task: String? = nil,
        status: String? = nil,
        at: Double? = nil,
        image: String? = nil,
        imageData: Data? = nil,
        imageReadFailed: Bool? = nil
    ) async throws -> ChannelSendResult {
        try await send(ChannelSendRequest(
            channel: channel,
            title: title,
            text: text,
            content: content,
            task: task,
            status: status,
            at: at,
            image: image,
            imageData: imageData,
            imageReadFailed: imageReadFailed
        ))
    }
}
