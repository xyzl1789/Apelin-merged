import ApelinCore
import ApelinProtocol
import Foundation
import UIKit

/// What the reader chose for the app as a whole, kept in the device's
/// defaults beside the composer's own behaviour.
enum Preferences {
    /// 备注只保存在本机，按账号区分，不进入凭据或请求。
    /// 键与账号名称用同一套 `storageKey`：首账号沿用旧键，额外账号各存各的。
    enum ProviderNotes {
        /// 备注所有服务商都能存；统计里只给兼容类显示（见 `UsageProviderPresentation`）。
        static func note(for provider: AgentProvider, storeID: String? = nil) -> String? {
            UserDefaults.standard.string(forKey: key(for: provider, storeID: storeID))
        }

        static func save(_ text: String, for provider: AgentProvider, storeID: String? = nil) {
            let text = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
            let key = key(for: provider, storeID: storeID)
            if text.isEmpty {
                UserDefaults.standard.removeObject(forKey: key)
            } else {
                UserDefaults.standard.set(String(text.prefix(120)), forKey: key)
            }
        }

        private static func key(for provider: AgentProvider, storeID: String?) -> String {
            "agent.providerNote.\(AccountPreferences.storageKey(provider: provider, storeID: storeID))"
        }
    }

    /// A model used by an agent operation that is not the conversation's main turn.
    enum DefaultModelKind: String, CaseIterable {
        case promptRewrite
        case compression
        case title
        case vision
        case imageGeneration
        /// A conversation an agent opens (`apelin_conversation_create`),
        /// listed in the sidebar under Delegated Chats.
        case derivedConversation

        var title: String {
            switch self {
            case .promptRewrite: String(localized: "Prompt Optimization")
            case .compression: String(localized: "Conversation Compression")
            case .title: String(localized: "Title Generation")
            case .vision: String(localized: "Image Understanding")
            case .imageGeneration: String(localized: "Image Generation")
            case .derivedConversation: String(localized: "Delegated Conversations")
            }
        }

        /// What the row says when nothing is chosen: an auxiliary operation
        /// follows the conversation's model, a delegated chat the one of the
        /// conversation that opened it.
        var followingTitle: String {
            switch self {
            case .derivedConversation: String(localized: "Follow the Opening Chat")
            default: String(localized: "Use Conversation Model")
            }
        }
    }

    struct DefaultModelSelection: Equatable {
        let provider: AgentProvider
        let model: String
        var storeID: String? = nil
    }

    /// The model defaults used by agent operations. An unset value means that
    /// operation follows the conversation's selected model.
    enum DefaultModels {
        static let changed = Notification.Name("wiki.qaq.apelin.defaultModelsChanged")

        static func selection(for kind: DefaultModelKind, defaults: UserDefaults = .standard) -> DefaultModelSelection? {
            guard let provider = defaults.string(forKey: providerKey(kind)).flatMap(AgentProvider.init(rawValue:)),
                  let model = defaults.string(forKey: modelKey(kind)),
                  !model.isEmpty
            else { return nil }
            return DefaultModelSelection(provider: provider, model: model, storeID: defaults.string(forKey: accountKey(kind)))
        }

        static func save(_ selection: DefaultModelSelection, for kind: DefaultModelKind, defaults: UserDefaults = .standard) {
            defaults.set(selection.provider.rawValue, forKey: providerKey(kind))
            defaults.set(selection.model, forKey: modelKey(kind))
            defaults.set(selection.storeID, forKey: accountKey(kind))
            NotificationCenter.default.post(name: changed, object: kind)
        }

        static func remove(for kind: DefaultModelKind, defaults: UserDefaults = .standard) {
            defaults.removeObject(forKey: providerKey(kind))
            defaults.removeObject(forKey: modelKey(kind))
            defaults.removeObject(forKey: accountKey(kind))
            NotificationCenter.default.post(name: changed, object: kind)
        }

        static func summary(for kind: DefaultModelKind, defaults: UserDefaults = .standard) -> String {
            guard let selection = selection(for: kind, defaults: defaults) else {
                return kind.followingTitle
            }
            return "\(selection.provider.displayName) · \(selection.model)"
        }

        static var summary: String {
            let count = DefaultModelKind.allCases.count { selection(for: $0) != nil }
            guard count > 0 else { return String(localized: "Use Conversation Model") }
            return String(localized: "\(count) configured")
        }

        static var wire: AgentModelDefaults {
            func convert(_ kind: DefaultModelKind) -> AgentModelSelection? {
                guard let value = selection(for: kind) else { return nil }
                return AgentModelSelection(provider: value.provider, accountID: value.storeID, model: value.model)
            }
            return AgentModelDefaults(
                promptRewrite: convert(.promptRewrite),
                compression: convert(.compression),
                title: convert(.title),
                vision: convert(.vision),
                imageGeneration: convert(.imageGeneration),
                derivedConversation: convert(.derivedConversation),
                automaticCompressionThreshold: Preferences.compressionThreshold,
                automaticCompressionEnabled: Preferences.automaticCompression,
                compressionRetention: Preferences.compressionRetention,
            )
        }

        private static func providerKey(_ kind: DefaultModelKind) -> String {
            "agent.defaultModel.\(kind.rawValue).provider"
        }

        private static func accountKey(_ kind: DefaultModelKind) -> String {
            "agent.defaultModel.\(kind.rawValue).accountID"
        }

        private static func modelKey(_ kind: DefaultModelKind) -> String {
            "agent.defaultModel.\(kind.rawValue).model"
        }
    }

    enum MCPServers {
        private static let store = MCPServerStore(root: DataFolder.app.root)

        /// Read at each use: an edit in Settings must reach a chat that is
        /// already open, just as a persona edit does. A bad file is shown as
        /// no servers instead of blocking every conversation.
        static var snapshot: MCPServerSnapshot {
            get { (try? store.read()) ?? MCPServerSnapshot() }
            set { try? store.save(newValue) }
        }

        /// Sent with an open. Reading a bad file yields nil, which the
        /// worker treats as no servers (safe degradation); no enabled
        /// server is an empty list, the same result.
        static var wire: [MCPConnection]? {
            (try? store.enabledConnections()).map { $0 }
        }

        static func save(_ snapshot: MCPServerSnapshot) throws {
            try store.save(snapshot)
        }
    }

    /// The text the reader wants every conversation to start under: what the
    /// agent's system prompt carries before anything else. Now backed by the
    /// persona collection; the single text/switch below is kept only as a
    /// one-time migration source for readers upgrading from the old page.
    enum PromptInjection {
        static let maximumCharacters = PersonaStore.maximumBodyCharacters
        private static let migratedKey = "agent.promptInjection.migratedToPersonas"
        // The store appends `Personas/` to its root itself; passing the folder
        // here would make it `Personas/Personas/personas.json`.
        private static let store = PersonaStore(root: DataFolder.app.root)

        /// The single-switch setting before personas. Never written again once
        /// the migration has run; kept so an upgrade carries the old prompt.
        static var legacyEnabled: Bool {
            get { UserDefaults.standard.bool(forKey: "agent.promptInjection.enabled") }
            set { UserDefaults.standard.set(newValue, forKey: "agent.promptInjection.enabled") }
        }

        static var legacyText: String {
            get { UserDefaults.standard.string(forKey: "agent.promptInjection.text") ?? "" }
            set {
                UserDefaults.standard.set(
                    String(newValue.prefix(maximumCharacters)),
                    forKey: "agent.promptInjection.text",
                )
            }
        }

        /// The persona collection, read straight from disk at each use: a
        /// change in Settings must reach a chat that is already open. The
        /// first read migrates the old single prompt into one manual persona.
        static var snapshot: PersonaSnapshot {
            get {
                migrateLegacyIfNeeded()
                return (try? store.read()) ?? PersonaSnapshot()
            }
            set {
                migrateLegacyIfNeeded()
                try? store.save(newValue)
            }
        }

        static var enabled: Bool {
            get { snapshot.enabled }
            set {
                var next = snapshot
                next.enabled = newValue
                snapshot = next
            }
        }

        /// Compatible surface for the settings summary and any code that only
        /// asks whether an injection is in force.
        static var wire: String? { wire(for: nil) }

        /// The body for the given model, nil when no persona is in force.
        static func wire(for model: String?, project: String? = nil) -> String? {
            let text = forPrompt(model: model, project: project)
            return text.isEmpty ? nil : text
        }

        /// Saves the collection, surfacing a failure (a corrupt file, a full
        /// disk, an unsafe path) to the caller rather than losing the edit.
        static func save(_ snapshot: PersonaSnapshot, replacing expected: PersonaSnapshot? = nil) throws {
            migrateLegacyIfNeeded()
            try store.createRootIfNeeded(folder: DataFolder.app)
            try store.save(snapshot, replacing: expected)
        }

        /// The body for the persona in force at the given model, or "", with
        /// the instructions `project` carries after it. The project's own say
        /// the same kind of thing for one project, so they come after the ones
        /// for every chat and read as the more specific of the two.
        static func forPrompt(model: String?, project: String? = nil) -> String {
            let everyChat = PersonaResolver.text(snapshot, model: model)
            guard let project, !project.isEmpty else { return everyChat }
            let own = projectText(project).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !own.isEmpty else { return everyChat }
            let heading = String(localized: "This project's own instructions, which come after those for every chat and apply to this project alone:")
            let block = heading + "\n" + own
            return everyChat.isEmpty ? block : everyChat + "\n\n" + block
        }

        /// The instructions saved for the project in folder `project` (its
        /// folder name, which never changes), or "".
        static func projectText(_ project: String) -> String {
            UserDefaults.standard.string(forKey: projectKey(project)) ?? ""
        }

        /// Saves `project`'s instructions, dropping them when `text` is blank.
        static func setProjectText(_ text: String, for project: String) {
            let clipped = String(text.prefix(maximumCharacters))
            guard !clipped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                removeProjectText(project)
                return
            }
            UserDefaults.standard.set(clipped, forKey: projectKey(project))
        }

        /// 编辑器从旧值保存时拒绝覆盖别的窗口；主线程内比较并写入，不引入新的存储。
        @MainActor static func setProjectText(_ text: String, for project: String, replacing previous: String) throws {
            guard projectText(project) == previous else { throw PersonaStoreError.changed }
            setProjectText(text, for: project)
        }

        /// Drops a project's instructions, as deleting the project does.
        static func removeProjectText(_ project: String) {
            UserDefaults.standard.removeObject(forKey: projectKey(project))
        }

        private static func projectKey(_ project: String) -> String {
            "agent.promptInjection.project." + project
        }

        private static func migrateLegacyIfNeeded() {
            guard !UserDefaults.standard.bool(forKey: migratedKey) else { return }
            let text = legacyText
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let persona = Persona(name: "Default", body: text, matchMode: .manual)
                let migrated = PersonaSnapshot(enabled: legacyEnabled, activeID: persona.id, personas: [persona])
                do {
                    try store.createRootIfNeeded(folder: DataFolder.app)
                    try store.save(migrated)
                } catch {
                    // Keep the old text and retry on the next read: marking the
                    // migration done here would lose the reader's only prompt.
                    return
                }
            }
            UserDefaults.standard.set(true, forKey: migratedKey)
        }
    }

    /// 应用深浅色外观。跟随系统时不写 `userInterfaceStyle`，
    /// 由系统随日夜切换；选定时写到每一个 window 上。
    enum Appearance: String, CaseIterable {
        case system
        case light
        case dark

        var title: String {
            switch self {
            case .system: String(localized: "Follow System")
            case .light: String(localized: "Light")
            case .dark: String(localized: "Dark")
            }
        }

        /// 写到 window 上的取值；跟随系统为 nil。
        var interfaceStyle: UIUserInterfaceStyle? {
            switch self {
            case .system: nil
            case .light: .light
            case .dark: .dark
            }
        }
    }

    static var appearance: Appearance {
        get {
            UserDefaults.standard.string(forKey: "app.appearance")
                .flatMap(Appearance.init(rawValue:)) ?? .system
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "app.appearance") }
    }

    /// What the next launch opens.
    enum Launch: String, CaseIterable {
        case lastConversation
        case newChat

        var title: String {
            switch self {
            case .lastConversation: String(localized: "Last Conversation")
            case .newChat: String(localized: "New Chat")
            }
        }
    }

    static var automaticCompression: Bool {
        get { UserDefaults.standard.object(forKey: "chat.automaticCompression") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "chat.automaticCompression") }
    }

    static let compressionThresholdRange = 0.0 ... 1.0
    static let compressionRetentionRange = 0.10 ... 0.80

    static var compressionThreshold: Double {
        get { compressionFraction("chat.compressionThreshold", fallback: 0.75, range: compressionThresholdRange) }
        set { UserDefaults.standard.set(steppedCompressionFraction(newValue, in: compressionThresholdRange), forKey: "chat.compressionThreshold") }
    }

    static var compressionRetention: Double {
        get { compressionFraction("chat.compressionRetention", fallback: 0.30, range: compressionRetentionRange) }
        set { UserDefaults.standard.set(steppedCompressionFraction(newValue, in: compressionRetentionRange), forKey: "chat.compressionRetention") }
    }

    static func steppedCompressionFraction(_ value: Double, in range: ClosedRange<Double>) -> Double {
        (value.clamped(to: range) * 20).rounded() / 20
    }

    private static func compressionFraction(_ key: String, fallback: Double, range: ClosedRange<Double>) -> Double {
        let stored = UserDefaults.standard.object(forKey: key) as? Double ?? fallback
        return steppedCompressionFraction(stored.isFinite ? stored : fallback, in: range)
    }

    /// `0.75` as "75%", in the reader's locale.
    static func percentText(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0)))
    }

    /// Whether the diff wraps its lines or scrolls them sideways.
    static var diffWraps: Bool {
        get { UserDefaults.standard.object(forKey: "git.diffWraps") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "git.diffWraps") }
    }

    static var launch: Launch {
        get {
            UserDefaults.standard.string(forKey: "chat.launch")
                .flatMap(Launch.init(rawValue:)) ?? .lastConversation
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "chat.launch") }
    }
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
