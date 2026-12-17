import ApelinProtocol
import Foundation

extension Notification.Name {
    /// Posted when a conversation's automatic-assistant settings change, so
    /// the menu that shows them and an open conversation both refresh.
    static let autoAssistantPolicyChanged = Notification.Name("wiki.qaq.apelin.autoAssistantPolicyChanged")
}

/// The automatic assistant as a conversation's own setting rather than the
/// app's: the reader turns it on for the conversation they are in, from the
/// conversation's own menu, and it applies to that conversation's sends only.
///
/// A conversation an agent opened — a subagent's, or one started from another
/// conversation — follows the conversation that opened it unless it was given
/// settings of its own: switching the reader's conversation is the whole point
/// of the switch, and a subagent of it must not keep failing on the model that
/// failed.
enum AutoAssistantPolicy {
    /// The two automatic behaviours, each off until the reader turns it on.
    struct Settings: Codable, Equatable, Sendable {
        /// 失败（额度、限流、服务端错误、超时）后换一个模型重发。
        var switchOnFailure = false
        /// 失败后切换模型前，先用当前模型立即重试的次数，范围 0...10；0 表示失败后立即切换。
        var retriesBeforeSwitch = 0
        /// 超时后等一会儿用同一个模型重试。
        var retryOnTimeout = false
        /// 网络错误导致整轮失败后，保留上下文自动续接。
        var continueOnNetworkFailure = false
        /// 超时重试前的等待秒数。只有开了重试才起作用，默认 20 秒。
        var retryDelaySeconds = AutoAssistantPolicy.RetryDelay.twenty.rawValue

        private enum CodingKeys: String, CodingKey {
            case switchOnFailure, retriesBeforeSwitch, retryOnTimeout, continueOnNetworkFailure, retryDelaySeconds
        }

        init(switchOnFailure: Bool = false, retriesBeforeSwitch: Int = 0,
             retryOnTimeout: Bool = false,
             continueOnNetworkFailure: Bool = false,
             retryDelaySeconds: Int = AutoAssistantPolicy.RetryDelay.twenty.rawValue) {
            self.switchOnFailure = switchOnFailure
            self.retriesBeforeSwitch = max(0, min(10, retriesBeforeSwitch))
            self.retryOnTimeout = retryOnTimeout
            self.continueOnNetworkFailure = continueOnNetworkFailure
            self.retryDelaySeconds = retryDelaySeconds
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            switchOnFailure = try values.decodeIfPresent(Bool.self, forKey: .switchOnFailure) ?? false
            retriesBeforeSwitch = max(0, min(10,
                try values.decodeIfPresent(Int.self, forKey: .retriesBeforeSwitch) ?? 0))
            retryOnTimeout = try values.decodeIfPresent(Bool.self, forKey: .retryOnTimeout) ?? false
            continueOnNetworkFailure = try values.decodeIfPresent(Bool.self, forKey: .continueOnNetworkFailure) ?? false
            retryDelaySeconds = try values.decodeIfPresent(Int.self, forKey: .retryDelaySeconds)
                ?? AutoAssistantPolicy.RetryDelay.twenty.rawValue
        }

        /// Nothing automatic: what a conversation that never turned one on has.
        static let off = Settings()
    }

    /// 超时重试前等待的档位：10–60 秒。rawValue 就是秒数，存的和读的都是它。
    enum RetryDelay: Int, Codable, CaseIterable, Sendable {
        case ten = 10
        case twenty = 20
        case thirty = 30
        case sixty = 60

        var title: String {
            String(localized: "Retry After \(rawValue) Seconds")
        }
    }

    private static let prefix = "autoAssistant.conversation."

    private static func key(_ id: UUID) -> String {
        prefix + id.uuidString
    }

    /// `id`'s own settings: its own when it has any written, else the ones of
    /// the conversation that opened it, followed up the chain. A conversation
    /// nothing was ever set for has them off.
    static func settings(for id: UUID, parents: [UUID: UUID?] = [:], defaults: UserDefaults = .standard) -> Settings {
        var seen: Set<UUID> = []
        var current: UUID? = id
        while let conversation = current, seen.insert(conversation).inserted {
            if let data = defaults.data(forKey: key(conversation)),
               let stored = try? JSONDecoder().decode(Settings.self, from: data)
            {
                return stored
            }
            current = parents[conversation] ?? nil
        }
        return .off
    }

    static func set(_ settings: Settings, for id: UUID, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: key(id))
        NotificationCenter.default.post(name: .autoAssistantPolicyChanged, object: id)
    }

    /// A conversation copied into another — a branch — is that conversation
    /// continued, so it keeps what it was set to.
    static func inherit(from parent: UUID, into child: UUID, defaults: UserDefaults = .standard) {
        guard let data = defaults.data(forKey: key(parent)) else { return }
        defaults.set(data, forKey: key(child))
        NotificationCenter.default.post(name: .autoAssistantPolicyChanged, object: child)
    }

    /// The conversation shown and never written in keeps nothing: started
    /// again it is a new one and takes its opener's settings, if any.
    static func forget(_ id: UUID, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(id))
        NotificationCenter.default.post(name: .autoAssistantPolicyChanged, object: id)
    }

    /// 是否有任意会话开启了自动切换。自动测速只在有人需要它时才跑。
    /// 与 `current(for:)` 一样是非隔离入口，读主角的运行时要先切到主角。
    nonisolated static func anySwitchEnabled() -> Bool {
        MainActor.assumeIsolated {
            guard let runtime = ChatRuntime.active else { return false }
            return runtime.records.keys.contains { current(for: $0).switchOnFailure }
        }
    }

    // MARK: - The chain a conversation inherits along

    /// Which conversation opened which, for the ones the app holds. Reads each
    /// record's `parentChatID`, which is the conversation, not the host
    /// session: a subagent opened from a chat points back at it.
    static func parents(of chats: [ChatSummary]) -> [UUID: UUID?] {
        var parents: [UUID: UUID?] = [:]
        for chat in chats {
            parents[chat.id] = chat.parentChatID
        }
        return parents
    }

    /// `id`'s settings, looked up along the chain the open conversations
    /// describe. A chat whose opener the app holds inherits from it.
    ///
    /// `ChatRuntime.active` is main-actor state, but every caller already runs
    /// there: the chat page, the conversation's runtime (itself `@MainActor`)
    /// and the menu built on the main thread. Marking the lookup itself
    /// nonisolated keeps it callable from a menu, whose action and deferred
    /// builder closures are synchronous and not main-actor isolated — the
    /// isolated call inside is still checked, and one made off the main thread
    /// traps rather than reading the runtime unsafely.
    nonisolated static func current(for id: UUID) -> Settings {
        MainActor.assumeIsolated {
            let records = ChatRuntime.active?.records ?? [:]
            return settings(for: id, parents: parents(of: records.values.map(\.summary)))
        }
    }
}
