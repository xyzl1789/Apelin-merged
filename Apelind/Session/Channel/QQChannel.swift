import ApelinCore
import ApelinProtocol
import Foundation
import Darwin

/// QQ has its own binding and connection. Unpaired senders are opt-in and
/// get isolated temporary turns. Approvals stay in Apelin.
actor QQChannel {
    private struct Record: Codable {
        var enabled = false
        var credential: QQBotTransport.Credential?
        var signedInAt: Date?
        var projectName: String?
        var sessionID: String?
        var temporaryID: String?
        var language: String?
        // Older records have no mode; keep their Strict behavior.
        var approvalMode: ApprovalMode?
        var allowsUnpairedDMs: Bool?
        var ownerSessions: [String: Destination]?
        var modelProvider: AgentProvider?
        var modelName: String?
        var effort: AgentReasoningEffort?
    }

    private struct Destination: Codable {
        var project: String?
        var temporaryID: String?
    }

    private var ownerSessions: [String: Destination] {
        var sessions = record.ownerSessions ?? [:]
        if let id = record.sessionID {
            sessions[id] = Destination(project: record.projectName, temporaryID: record.temporaryID)
        }
        return sessions
    }

    private var approvalMode: ApprovalMode { record.approvalMode ?? .confirm }

    private struct Turn {
        let messageID: UUID
        let replyID: String
        let sender: String
        var sessionID: String?
        var taskID: TaskID?
        var started = false
        var text = ""
    }

    private let file: URL
    private let home: String
    private let transport = QQBotTransport()
    private let route: @Sendable (WireRequest) async -> WireReply
    private let selectModel: @Sendable (String?, String?, Bool) async -> ChannelModel?
    private let listModels: @Sendable () async -> [ChannelModel]
    private var record: Record
    private let unreadable: Bool
    private var lifecycle: Task<Void, Never>?
    private var submission: Task<Void, Never>?
    private var turnTimeout: Task<Void, Never>?
    private var deliveries: [UUID: Task<Void, Never>] = [:]
    private var pushDelivery: Task<ChannelSendResult, Never>?
    private var ownerInbox: (sender: String, messageID: String, expiresAt: Date)?
    private var socket: URLSessionWebSocketTask?
    private var generation = UUID()
    private var phase: ChannelPhase = .off
    private var qr: String?
    private var pairing: (command: String, expiresAt: Date)?
    private var listening = false
    private var lastMessageAt: Date?
    private var turn: Turn?
    private var recentIDs: [String] = []
    private var token: (String, Date)?
    private var sequence: Int?
    private var awaitingHeartbeat = false

    init(file: URL, home: String,
         selectModel: @escaping @Sendable (String?, String?, Bool) async -> ChannelModel?,
         listModels: @escaping @Sendable () async -> [ChannelModel],
         route: @escaping @Sendable (WireRequest) async -> WireReply) {
        self.file = file
        self.home = home
        self.selectModel = selectModel
        self.listModels = listModels
        self.route = route
        do {
            let data = try Data(contentsOf: file)
            record = try JSONDecoder().decode(Record.self, from: data)
            unreadable = false
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            record = Record()
            unreadable = false
        } catch {
            record = Record()
            unreadable = UnreadableFile.setAside(file) == nil
            phase = .failed
        }
    }

    var isHolding: Bool { lifecycle != nil || (record.enabled && record.credential != nil) }

    func state() -> ChannelState {
        if record.allowsUnpairedDMs != true, phase == .signedIn, let credential = record.credential, credential.owner == nil,
           (pairing?.expiresAt ?? .distantPast) <= Date() {
            pairing = ("/pair \(UUID().uuidString.lowercased())", Date().addingTimeInterval(300))
        }
        return ChannelState(kind: .qqClawBot, phase: phase, enabled: record.enabled, qrContent: qr,
                            account: record.credential?.appID, projectName: record.projectName,
                            approvalMode: approvalMode, listening: listening, signedInAt: record.signedInAt,
                            lastMessageAt: lastMessageAt, qqPairingCommand: pairing?.command,
                            qqAllowsUnpairedDMs: record.allowsUnpairedDMs == true,
                            qqOpenID: record.credential?.owner)
    }

    func resume() {
        guard lifecycle == nil, record.enabled, record.credential != nil else { return }
        start()
    }

    func signIn() throws -> ChannelState {
        if record.credential == nil {
            guard !unreadable else { throw ApelinError(.internal, "Could not read QQ ClawBot settings.") }
            stop()
            start()
        } else {
            resume()
        }
        return state()
    }

    func signIn(appID: String, secret: String) async throws -> ChannelState {
        guard !unreadable else { throw ApelinError(.internal, "Could not read QQ ClawBot settings.") }
        guard record.credential == nil else { throw ApelinError(.badRequest, "Sign out of QQ ClawBot first.") }
        let appID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appID.isEmpty, appID.utf8.count <= 64, appID.utf8.allSatisfy({ (48...57).contains($0) }),
              !secret.isEmpty, secret.utf8.count <= 512 else {
            throw ApelinError(.badRequest, line("Enter a valid AppID and AppSecret.", "请输入有效的 AppID 和 AppSecret。"))
        }
        stop()
        let current = generation
        phase = .starting
        let credential = QQBotTransport.Credential(appID: appID, secret: secret, owner: nil)
        do {
            let fetched: (String, Date)
            do {
                fetched = try await transport.token(credential)
            } catch {
                throw ApelinError(.badRequest, line("QQ authentication failed. Check your AppID, AppSecret and connection.",
                                                  "QQ 鉴权失败，请检查 AppID、AppSecret 和网络连接。"))
            }
            try check(current)
            var next = record
            next.credential = credential
            next.enabled = true
            try save(next)
            token = fetched
            resume()
            return state()
        } catch {
            guard current == generation else { return state() }
            phase = .failed
            if let error = error as? ApelinError { throw error }
            throw ApelinError(.internal, "QQ ClawBot sign-in was interrupted.")
        }
    }

    func configure(
        enabled: Bool?, project: String?, clearsProject: Bool, language: String?, approvalMode: ApprovalMode?,
        qqAllowsUnpairedDMs: Bool? = nil
    ) throws -> ChannelState {
        var next = record
        if let enabled { next.enabled = enabled && record.credential != nil }
        if let language { next.language = language }
        if let approvalMode { next.approvalMode = approvalMode }
        let revokesGuestAccess = record.allowsUnpairedDMs == true && qqAllowsUnpairedDMs == false
        if let qqAllowsUnpairedDMs { next.allowsUnpairedDMs = qqAllowsUnpairedDMs }
        let project = clearsProject ? nil : project ?? next.projectName
        if project != next.projectName {
            next.ownerSessions = ownerSessions
            next.projectName = project
            next.sessionID = nil
            next.temporaryID = nil
        }
        try save(next)
        if qqAllowsUnpairedDMs == true {
            pairing = nil
            if phase == .signedIn { listening = true }
        }
        if enabled == false || (revokesGuestAccess && record.credential != nil) { stop() }
        if enabled != false { resume() }
        return state()
    }

    func signOut() throws -> ChannelState {
        var next = Record()
        next.projectName = record.projectName
        next.language = record.language
        next.approvalMode = record.approvalMode
        try save(next)
        stop()
        recentIDs.removeAll()
        lastMessageAt = nil
        return state()
    }

    func stop() {
        generation = UUID()
        lifecycle?.cancel()
        lifecycle = nil
        submission?.cancel()
        submission = nil
        turnTimeout?.cancel()
        turnTimeout = nil
        for delivery in deliveries.values { delivery.cancel() }
        deliveries.removeAll()
        pushDelivery?.cancel()
        pushDelivery = nil
        ownerInbox = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        listening = false
        phase = .off
        qr = nil
        pairing = nil
        turn = nil
        token = nil
    }

    private func save(_ next: Record) throws {
        guard !unreadable else { throw ApelinError(.internal, "Could not read QQ ClawBot settings.") }
        // This is the host's 0700 state directory, not the app's shared data folder.
        do {
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
            record = next
        } catch {
            throw ApelinError(.internal, "Could not save QQ ClawBot settings.")
        }
    }

    private func start() {
        phase = .starting
        let current = generation
        lifecycle = Task { await run(current) }
    }

    private func run(_ current: UUID) async {
        defer {
            if current == generation {
                lifecycle = nil
                qr = nil
                listening = false
            }
        }
        if record.credential == nil {
            do {
                try await bind(current)
            } catch {
                if current == generation {
                    phase = .failed
                }
                return
            }
        }
        guard let credential = record.credential else { return }
        var delay: UInt64 = 2
        while current == generation, !Task.isCancelled {
            do {
                phase = .starting
                try await connect(credential, generation: current)
            } catch {
                guard current == generation, !Task.isCancelled else { return }
                if listening { delay = 2 }
                listening = false
                ownerInbox = nil
                pushDelivery?.cancel()
                pairing = nil
                phase = .starting
                token = nil
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                delay = min(delay * 2, 60)
            }
        }
    }

    private func bind(_ current: UUID) async throws {
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            let binding = try await transport.createBinding()
            try check(current)
            qr = binding.qr
            phase = .waitingForScan
            var expired = false
            while !expired, Date() < deadline {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                let result: QQBotTransport.Poll
                do { result = try await transport.poll(binding) }
                catch let error as URLError where error.code != .cancelled { continue }
                try check(current)
                switch result {
                case .pending: break
                case .expired:
                    qr = nil
                    expired = true
                case let .bound(credential):
                    var next = record
                    next.credential = credential
                    next.enabled = true
                    next.signedInAt = Date()
                    try save(next)
                    qr = nil
                    return
                }
            }
        }
        throw QQBotTransport.Failure.binding
    }

    private func check(_ current: UUID) throws {
        try Task.checkCancellation()
        guard current == generation else { throw CancellationError() }
    }

    private func accessToken(_ credential: QQBotTransport.Credential, generation current: UUID) async throws -> String {
        try check(current)
        if let token, token.1 > Date() { return token.0 }
        let fetched = try await transport.token(credential)
        try check(current)
        token = fetched
        return fetched.0
    }

    private func connect(_ credential: QQBotTransport.Credential, generation current: UUID) async throws {
        let token = try await accessToken(credential, generation: current)
        let connection = try await transport.gateway(token: token)
        defer { connection.cancel(with: .goingAway, reason: nil) }
        try check(current)
        socket = connection
        sequence = nil
        awaitingHeartbeat = false
        connection.resume()
        let handshake = Task {
            try await Task.sleep(nanoseconds: 20_000_000_000)
            if socket === connection, phase != .signedIn { connection.cancel(with: .goingAway, reason: nil) }
        }
        defer {
            handshake.cancel()
            if socket === connection { socket = nil }
        }
        let hello = try await QQBotTransport.receive(connection)
        guard hello.op == 10, let interval = hello.d?.heartbeat_interval, (1000...120_000).contains(interval) else {
            throw QQBotTransport.Failure.response
        }
        try await QQBotTransport.sendFrame(connection, op: 2, data: [
            "token": "QQBot \(token)", "intents": 1 << 25, "shard": [0, 1],
        ])
        let heartbeat = Task {
            do {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000)
                    guard socket === connection, !awaitingHeartbeat else { break }
                    try await beat(connection)
                }
            } catch { }
            connection.cancel(with: .goingAway, reason: nil)
        }
        defer { heartbeat.cancel() }
        while !Task.isCancelled {
            let frame = try await QQBotTransport.receive(connection)
            try check(current)
            sequence = frame.s ?? sequence
            switch frame.op {
            case 0:
                if frame.t == "READY" {
                    listening = record.credential?.owner != nil || record.allowsUnpairedDMs == true
                    phase = .signedIn
                } else if phase == .signedIn, let message = frame.privateMessage() {
                    if message.text.hasPrefix("/pair ") {
                        if record.credential?.owner == nil, record.allowsUnpairedDMs != true {
                            try pair(message, credential: credential)
                        }
                    } else if canReply(to: message.owner) {
                        receive(id: message.id, text: message.text, sender: message.owner, generation: current)
                    }
                }
            case 1: try await beat(connection)
            case 7, 9: throw QQBotTransport.Failure.disconnected
            case 11: awaitingHeartbeat = false
            default: break
            }
        }
    }

    private func pair(_ message: (owner: String, id: String, text: String),
                      credential: QQBotTransport.Credential) throws {
        guard let pairing, pairing.expiresAt > Date(), message.text == pairing.command else { return }
        var bound = credential
        bound.owner = message.owner
        var next = record
        next.credential = bound
        next.signedInAt = Date()
        try save(next)
        self.pairing = nil
        listening = true
        sendReply(line("QQ ClawBot paired. Send /help to see what you can do.",
                       "QQ ClawBot 已配对。发送 /help 查看使用说明。"), to: message.id, sender: message.owner)
    }

    private func beat(_ connection: URLSessionWebSocketTask) async throws {
        awaitingHeartbeat = true
        let value: Any = sequence.map { $0 as Any } ?? NSNull()
        try await QQBotTransport.sendFrame(connection, op: 1, data: value)
    }

    static func allowsDM(from sender: String, owner: String?, unpaired: Bool?) -> Bool {
        sender == owner || unpaired == true
    }

    private func canReply(to sender: String) -> Bool {
        guard record.enabled, let credential = record.credential else { return false }
        return Self.allowsDM(from: sender, owner: credential.owner, unpaired: record.allowsUnpairedDMs)
    }

    static func helpReply(to text: String, language: String?) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Some QQ keyboards insert a full-width slash or question mark.
        let command = trimmed.precomposedStringWithCompatibilityMapping
        guard case .help? = ChannelCommands.parse(command) else { return nil }
        let guide: String
        if language == "zh-Hant" {
            guide = "/help、/?  顯示本說明\n\n直接傳送私聊文字即可與 Apelin 對話。如需核准，請在 Apelin App 中處理。排程任務推播僅傳送給已配對的 QQ 帳號。"
        } else if language?.hasPrefix("zh") == true {
            guide = "/help、/?  显示本帮助\n\n直接发送私聊文字即可与 Apelin 对话。如需审批，请在 Apelin App 中处理。定时任务推送只发送给已配对的 QQ 账号。"
        } else {
            guide = "/help, /?  Show this guide\n\nSend a private text message to chat with Apelin. Respond to approvals in the Apelin app. Scheduled task notifications go only to the paired QQ account."
        }
        let syntax = "/sessions · /use <number|new> · /current\n/workspace [number] · /model [number|auto] · /effort [lo|mid|hi]\n/send <path>"
        let note: String
        switch language {
        case "zh-Hant": note = "以下命令須配對。/send 僅支援專案內的相對路徑，檔案上限為 3 MiB。"
        case let language? where language.hasPrefix("zh"): note = "以下命令须配对。/send 仅支持项目内的相对路径，文件上限为 3 MiB。"
        default: note = "The commands below require pairing. /send accepts project-relative file paths up to 3 MiB."
        }
        return guide + "\n\n" + note + "\n" + syntax
    }

    private func receive(id: String, text: String, sender: String, generation current: UUID) {
        guard !recentIDs.contains(id) else { return }
        recentIDs.append(id)
        if recentIDs.count > 256 { recentIDs.removeFirst() }
        lastMessageAt = Date()
        // Guest chats may receive their own replies, never task results.
        if sender == record.credential?.owner {
            ownerInbox = (sender, id, Date().addingTimeInterval(240))
        }
        if let help = Self.helpReply(to: text, language: record.language) {
            sendReply(help, to: id, sender: sender)
            return
        }
        // One outstanding prompt; a second cannot change which turn a reply belongs to.
        guard turn == nil, submission == nil else {
            sendReply(line("Apelin is busy. Try again later.", "Apelin 正忙，请稍后再试。"), to: id, sender: sender)
            return
        }
        if let command = ChannelCommands.parse(text) {
            guard sender == record.credential?.owner else {
                sendReply(line("Pair your QQ account to use this command.", "请先配对 QQ 账号，再使用此命令。"), to: id, sender: sender)
                return
            }
            submission = Task {
                defer { if current == generation { submission = nil } }
                let result = await run(command, sender: sender, replyID: id, generation: current)
                if current == generation, sender == record.credential?.owner, let result {
                    sendReply(result, to: id, sender: sender)
                }
            }
            return
        }
        let messageID = UUID()
        turn = Turn(messageID: messageID, replyID: id, sender: sender)
        turnTimeout = Task {
            do {
                try await Task.sleep(nanoseconds: 240_000_000_000)
                try check(current)
                guard turn?.messageID == messageID else { return }
                submission?.cancel()
                finishTurn(line("This turn is taking longer than QQ can wait. Continue in Apelin.",
                                "这轮会话已超过 QQ 回复等待时间，请在 Apelin 中继续。"))
            } catch { }
        }
        submission = Task { await submit(text, messageID: messageID, generation: current) }
    }

    private func run(_ command: ChannelCommand, sender: String, replyID: String, generation current: UUID) async -> String? {
        do {
            try check(current)
            guard sender == record.credential?.owner, canReply(to: sender) else { return nil }
            switch command {
            case .help:
                return Self.helpReply(to: "/help", language: record.language)
            case .sessions:
                let sessions = ownerSessions
                let ids = sessions.keys.sorted()
                guard !ids.isEmpty else { return line("No QQ conversations. Use /use new.", "还没有 QQ 会话。可用 /use 新 新建。") }
                return ids.enumerated().map { index, id in
                    "\(index + 1). \(id.prefix(8)) · \(sessions[id]?.project ?? line("Temporary", "临时会话"))\(id == record.sessionID ? " *" : "")"
                }.joined(separator: "\n")
            case .current:
                let id = record.sessionID.map { String($0.prefix(8)) } ?? "—"
                let project = record.projectName ?? line("Temporary", "临时会话")
                let model = record.modelName ?? line("Automatic", "自动选择")
                let effort = record.effort.map(ChannelCommands.effortName) ?? line("Default", "默认")
                return line("Conversation: \(id) · \(project)\nModel: \(model) · Effort: \(effort)",
                            "当前会话：\(id) · \(project)\n模型：\(model) · 思考强度：\(effort)")
            case let .use(argument):
                let sessions = ownerSessions
                let ids = sessions.keys.sorted()
                var next = record
                next.ownerSessions = sessions
                if argument.lowercased() == "new" || argument == "新" {
                    next.sessionID = UUID().uuidString.lowercased()
                    next.temporaryID = next.projectName == nil ? UUID().uuidString.lowercased() : nil
                } else {
                    let matches = ids.filter { $0 == argument || (argument.count >= 6 && $0.hasPrefix(argument.lowercased())) }
                    let id = ChannelCommands.index(argument).flatMap { ids.indices.contains($0 - 1) ? ids[$0 - 1] : nil }
                        ?? (matches.count == 1 ? matches.first : nil)
                    guard let id, let destination = sessions[id] else {
                        return line("Use /sessions to find a QQ conversation, or /use new.", "请先发 /sessions 查看 QQ 会话，或发 /use 新 新建。")
                    }
                    next.sessionID = id
                    next.projectName = destination.project
                    next.temporaryID = destination.temporaryID
                }
                try save(next)
                return line("Selected QQ conversation \(next.sessionID?.prefix(8) ?? "—").", "已选中 QQ 会话 \(next.sessionID?.prefix(8) ?? "—")。")
            case let .workspace(argument):
                let projects = ChannelDirectory.projects(home: home)
                guard let argument else {
                    if projects.isEmpty { return line("No projects in Apelin.", "Apelin 中还没有项目。") }
                    return projects.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
                }
                let target = ChannelCommands.index(argument).flatMap { projects.indices.contains($0 - 1) ? projects[$0 - 1] : nil }
                    ?? projects.first { $0.caseInsensitiveCompare(argument) == .orderedSame }
                guard let target else { return line("Project not found. Send /workspace for the list.", "没有找到项目。请发 /workspace 查看列表。") }
                var next = record
                if target != next.projectName {
                    next.ownerSessions = ownerSessions
                    next.projectName = target
                    next.sessionID = nil
                    next.temporaryID = nil
                    try save(next)
                }
                return line("New QQ conversations will use \(target).", "新的 QQ 会话将使用项目 \(target)。")
            case let .model(argument, effort):
                if argument?.lowercased() == "auto" {
                    var next = record
                    next.modelProvider = nil
                    next.modelName = nil
                    next.effort = nil
                    try save(next)
                    return line("QQ model selection is automatic again.", "QQ 已恢复自动选择模型。")
                }
                let models = await listModels()
                try check(current)
                guard sender == record.credential?.owner else { return nil }
                guard let argument else {
                    if models.isEmpty { return line("No enabled models in Apelin.", "Apelin 中没有已启用的模型。") }
                    return models.enumerated().map { "\($0.offset + 1). \($0.element.label)" }.joined(separator: "\n")
                }
                guard let index = ChannelCommands.index(argument), models.indices.contains(index - 1) else {
                    return line("Use /model to find a model number.", "请发 /model 查看模型序号。")
                }
                let strength = effort.flatMap(ChannelCommands.effort)
                guard effort == nil || strength != nil else { return line("Unknown effort.", "不支持的思考强度。") }
                let model = models[index - 1]
                var next = record
                next.modelProvider = model.provider
                next.modelName = model.model
                next.effort = strength
                try save(next)
                return line("QQ model: \(model.label).", "QQ 模型已设为 \(model.label)。")
            case let .effort(argument):
                guard let argument else {
                    let effort = record.effort.map(ChannelCommands.effortName) ?? line("Default", "默认")
                    return line("Effort: \(effort). Use /effort lo, mid, or hi.", "思考强度：\(effort)。可用 /effort lo、mid 或 hi。")
                }
                guard let effort = ChannelCommands.effort(argument) else { return line("Unknown effort.", "不支持的思考强度。") }
                var next = record
                next.effort = effort
                try save(next)
                return line("QQ effort: \(ChannelCommands.effortName(effort)).", "QQ 思考强度已设为 \(ChannelCommands.effortName(effort))。")
            case let .send(path):
                return try await sendFile(path, to: sender, replyID: replyID, generation: current)
            }
        } catch is CancellationError {
            return nil
        } catch let error as QQBotTransport.APIError {
            let code = error.code.map { String($0) } ?? "HTTP \(error.status)"
            return line("QQ rejected the file: \(code).", "QQ 拒绝发送文件：\(code)。")
        } catch {
            return line("The QQ command could not be completed.", "未能完成 QQ 命令。")
        }
    }

    static let fileLimit = 3 * 1024 * 1024 // Keep the Base64 payload below QQ's 5 MB direct-upload limit.

    static func readProjectFile(_ path: String, in root: URL) throws -> (name: String, data: Data) {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last, !path.hasPrefix("/"), !CanonicalPath.containsNUL(path),
              !parts.contains(".."), !parts.contains(".") else { throw QQBotTransport.Failure.response }
        // Walk from the filesystem root without following links, even if a
        // workspace directory is replaced between validation and the read.
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw QQBotTransport.Failure.response }
        defer { Darwin.close(fd) }
        for component in CanonicalPath.components(root.path).map(String.init) + Array(parts.dropLast()) {
            let child = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw QQBotTransport.Failure.response }
            Darwin.close(fd)
            fd = child
        }
        let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw QQBotTransport.Failure.response }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == 501, info.st_nlink == 1, info.st_size <= Self.fileLimit else {
            throw QQBotTransport.Failure.response
        }
        var data = Data()
        while data.count <= Self.fileLimit {
            guard let chunk = try handle.read(upToCount: min(65536, Self.fileLimit + 1 - data.count)), !chunk.isEmpty else { break }
            data.append(chunk)
        }
        guard data.count <= Self.fileLimit else { throw QQBotTransport.Failure.response }
        return (name, data)
    }

    private func sendFile(_ path: String, to sender: String, replyID: String, generation current: UUID) async throws -> String? {
        guard let credential = record.credential, credential.owner == sender, let sessionID = record.sessionID,
              let project = record.projectName, ProjectName.validate(project) == nil,
              let canonicalHome = CanonicalPath.resolve(home) else {
            return line("Select a QQ project conversation before sending a file.", "请先选择一个绑定项目的 QQ 会话，再发送文件。")
        }
        let root = DataFolder(home: canonicalHome).projects.appendingPathComponent(project, isDirectory: true)
        let file: (name: String, data: Data)
        do {
            file = try Self.readProjectFile(path, in: root)
        } catch {
            return line("Use /send with a regular project-relative file up to 3 MiB. Links are not allowed.",
                        "请用 /send 指定项目内不超过 3 MiB 的普通文件相对路径，不支持链接。")
        }
        let token = try await accessToken(credential, generation: current)
        try check(current)
        guard record.credential?.owner == sender, record.projectName == project, record.sessionID == sessionID else { return nil }
        let info = try await transport.uploadFile(file.data, name: file.name, owner: sender, token: token)
        try check(current)
        guard record.credential?.owner == sender, record.projectName == project, record.sessionID == sessionID else { return nil }
        try await transport.sendFile(info, owner: sender, replyTo: replyID, token: token)
        return nil
    }

    private func submit(_ text: String, messageID: UUID, generation current: UUID) async {
        defer { if current == generation { submission = nil } }
        var stage = "select model"
        do {
            guard let active = turn, active.messageID == messageID, canReply(to: active.sender) else { return }
            let isOwner = active.sender == record.credential?.owner
            let approvalMode: ApprovalMode = isOwner ? self.approvalMode : .confirm
            let savedSessionID = isOwner ? record.sessionID : nil
            let sessionID = savedSessionID ?? UUID().uuidString.lowercased()
            let project = isOwner ? record.projectName : nil
            let savedTemporaryID = isOwner ? record.temporaryID : nil
            let temporaryID = project == nil ? (savedTemporaryID ?? UUID().uuidString.lowercased()) : nil
            let effort = isOwner ? record.effort : nil
            let model: ChannelModel?
            if isOwner, let provider = record.modelProvider, let name = record.modelName {
                model = await listModels().first { $0.provider == provider && $0.model == name }
            } else {
                model = await selectModel(project, savedSessionID, isOwner)
            }
            try check(current)
            guard let model else {
                guard turn?.messageID == messageID else { return }
                finishTurn(line("No signed-in model is available. Sign in to a model provider in Apelin and try again.",
                                "没有可用的已登录模型。请在 Apelin 登录模型提供商后重试。"))
                return
            }
            stage = "prepare workspace"
            if let temporaryID {
                let folder = DataFolder(home: home)
                try folder.makeLevels(to: folder.root.appendingPathComponent("Temporary/" + temporaryID, isDirectory: true))
            }
            stage = "open conversation"
            let opened: AgentOpenResponse = try await send(AgentOpenRequest(
                projectName: project, temporaryID: temporaryID, sessionID: sessionID,
                provider: model.provider, model: model.model, approvalMode: approvalMode,
                asksBeforeScreen: true, allowsUnlock: false, reasoningEffort: effort,
                title: AgentConversationRules.title(text), origin: ChatChannel.qq
            ))
            try check(current)
            if isOwner, project == record.projectName {
                stage = "save conversation"
                var next = record
                next.sessionID = opened.sessionID
                next.temporaryID = temporaryID
                try save(next)
            }
            stage = "submit prompt"
            turn?.sessionID = opened.sessionID
            turn?.taskID = opened.task.taskID
            _ = try await send(AgentPromptRequest(
                sessionID: opened.sessionID, text: text, messageID: messageID,
                provider: model.provider, model: model.model, reasoningEffort: effort,
                approvalMode: approvalMode, asksBeforeScreen: true, allowsUnlock: false,
                source: ChatChannel.qq
            ))
        } catch {
            guard current == generation, turn?.messageID == messageID else { return }
            let code = (error as? ApelinError)?.code.rawValue ?? String(describing: type(of: error))
            NSLog("apelind-session: QQ ClawBot could not %@ (%@)", stage, code)
            finishTurn(line("Apelin couldn't start this turn. Check the conversation and model settings in Apelin.",
                            "Apelin 无法开始这轮会话，请在 Apelin 中检查会话和模型设置。"))
        }
    }

    private func send<Request: OperationRequest>(_ request: Request) async throws -> Request.Response {
        let response = try await route(WireRequest(request))
        return try JSONCoding.decode(Request.Response.self, from: response.result.get())
    }

    func relayed(sessionID: String?, taskID: TaskID, kind: String, payload: JSONValue?) {
        guard payload?["historical"]?.boolValue != true, var active = turn,
              active.sessionID == sessionID, active.taskID == taskID else { return }
        if kind == "prompt" {
            active.started = payload?["id"]?.stringValue == active.messageID.uuidString
                && payload?["source"]?.stringValue == ChatChannel.qq
            turn = active
            return
        }
        let terminal = kind == TaskEvent.stateKind
            && payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:))?.isTerminal == true
        if terminal || (active.started && kind == "finished") {
            let text = active.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let answer = text.isEmpty ? line("The turn ended without a text reply. See Apelin for details.",
                                             "这轮会话没有文字回复，请在 Apelin 中查看详情。") : text
            finishTurn(answer)
            return
        }
        guard active.started else { return }
        switch kind {
        case "text": active.text = String((active.text + (payload?["text"]?.stringValue ?? "")).prefix(6001))
        case "message":
            if let text = payload?["text"]?.stringValue { active.text = String(text.prefix(6001)) }
        case "approvalRequested":
            let note = line("This turn needs your input in Apelin.", "这轮会话需要你在 Apelin 中确认。")
            sendReply(note, to: active.replyID, sender: active.sender)
        default: break
        }
        turn = active
    }

    private func finishTurn(_ text: String) {
        guard let active = turn else { return }
        turn = nil
        turnTimeout?.cancel()
        turnTimeout = nil
        sendReply(text, to: active.replyID, sender: active.sender)
    }

    private func sendReply(_ text: String, to id: String, sender: String) {
        guard deliveries.count < 8 else { return }
        let delivery = UUID()
        let current = generation
        deliveries[delivery] = Task {
            await reply(text, to: id, sender: sender, generation: current)
            deliveries[delivery] = nil
        }
    }

    private func reply(_ text: String, to id: String, sender: String, generation current: UUID) async {
        guard current == generation, canReply(to: sender) else { return }
        do {
            try await deliver(text, to: id, sender: sender, generation: current)
        } catch {
            if current == generation { NSLog("QQ ClawBot: unable to deliver a reply") }
        }
    }

    private func deliver(_ text: String, to id: String, sender: String, generation current: UUID) async throws {
        try check(current)
        guard canReply(to: sender), let credential = record.credential else { throw CancellationError() }
        let token = try await accessToken(credential, generation: current)
        try check(current)
        guard canReply(to: sender) else { throw CancellationError() }
        try await transport.send(text, owner: sender, replyTo: id, token: token)
    }

    static func pushMarkdown(title: String, text: String, content: String?) -> String? {
        let full = (content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = full.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : full
        guard !body.isEmpty else { return nil }
        let head = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return head.isEmpty ? body : head + "\n" + body
    }

    func sendPush(_ push: ChannelSendRequest) async -> ChannelSendResult {
        guard record.enabled else {
            return .failed(line("The QQ channel is off. Enable it in Settings.", "QQ 通道未开启，请在设置中开启。"))
        }
        guard let owner = record.credential?.owner else {
            return .failed(line("Connect QQ and pair your account in Apelin first.", "请先在 Apelin 连接 QQ 并配对账号。"))
        }
        guard pushDelivery == nil else {
            return .failed(line("QQ is busy sending a reply or notification. Try again shortly.",
                                "QQ 正在处理回复或通知，请稍后重试。"))
        }
        let body = WeChatChannel.pushBody(title: push.title, text: push.text, content: push.content)
        let hasImage = push.imageData != nil || push.image != nil || push.imageReadFailed == true
        guard !body.isEmpty || hasImage else {
            return .failed(line("There is nothing to send.", "没有要发送的内容。"))
        }
        // Keep the existing one-message text fallback, but don't cut a Markdown link in half.
        let text = body.count > 1500 ? String(body.prefix(1499)) + "…" : body
        let markdown = Self.pushMarkdown(title: push.title, text: push.text, content: push.content)
        let current = generation
        // A recent private message from the paired account is the safest
        // route: a passive reply carries its msg_id. Without one — or while a
        // turn is running — the bot sends a proactive message of its own,
        // which QQ counts separately and a bot with the permission may send
        // outside the reply window. A paired OpenID is all either needs.
        let replyTo: (messageID: String, expiresAt: Date)?
        if let inbox = ownerInbox, inbox.sender == owner, inbox.expiresAt > Date() {
            replyTo = (messageID: inbox.messageID, expiresAt: inbox.expiresAt)
        } else {
            replyTo = nil
        }
        let passive = replyTo != nil && phase == .signedIn && listening
            && turn == nil && submission == nil && deliveries.isEmpty
        let useChinese = record.language?.hasPrefix("zh") == true
        let delivery = Task<ChannelSendResult, Never> {
            var passiveFailure: QQBotTransport.APIError?
            var imageFailure: String?
            func sentText(_ id: String?) -> ChannelSendResult {
                let detail: String
                if let imageFailure {
                    detail = useChinese ? "图片发送失败（\(imageFailure)），已改发文字"
                        : "Image failed (\(imageFailure)); sent text instead."
                } else {
                    detail = useChinese ? "已发送" : "Sent"
                }
                return ChannelSendResult(ok: true, detail: detail, messageID: id)
            }
            func failedText(_ reason: String) -> ChannelSendResult {
                guard let imageFailure else { return .failed(reason) }
                return .failed(useChinese ? "图片发送失败（\(imageFailure)），文字也未发送（\(reason)）"
                               : "Image failed (\(imageFailure)); text failed (\(reason)).")
            }
            do {
                guard let credential = record.credential else { throw CancellationError() }
                let token = try await accessToken(credential, generation: current)
                try check(current)
                guard record.credential?.owner == owner else { throw CancellationError() }
                if hasImage {
                    do {
                        let id = try await transport.sendImage(push.imageData, url: push.image, owner: owner, token: token)
                        return ChannelSendResult(ok: true, detail: line("Image sent", "已发送图片"), messageID: id)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        try check(current)
                        imageFailure = imageFailureReason(error, localReadFailed: push.imageReadFailed == true)
                        guard !body.isEmpty else {
                            return failedText(line("No fallback text was provided.", "未提供备用文字"))
                        }
                    }
                }
                if let replyTo, passive, phase == .signedIn, listening,
                   replyTo.expiresAt > Date(), ownerInbox?.messageID == replyTo.messageID,
                   turn == nil, submission == nil, deliveries.isEmpty {
                    do {
                        let id = try await transport.sendPush(text, markdown: markdown, owner: owner,
                                                              replyTo: replyTo.messageID, token: token)
                        return sentText(id)
                    } catch let error as QQBotTransport.APIError where error.isRejection {
                        passiveFailure = error
                    }
                }
                // The passive window can close while fetching the token. A
                // proactive notification needs no window or message ID.
                try check(current)
                let id = try await transport.sendPush(text, markdown: markdown, owner: owner, token: token)
                return sentText(id)
            } catch is CancellationError {
                return failedText(line("The QQ settings changed while sending. Try again.",
                                       "QQ 设置在发送过程中发生了变化，请重试。"))
            } catch let error as QQBotTransport.APIError {
                return failedText(error.detail)
            } catch {
                if let passiveFailure { return failedText(passiveFailure.detail) }
                return failedText(line("QQ could not deliver the notification. Check the connection and try again.",
                                       "QQ 未能送达通知，请检查连接后重试。"))
            }
        }
        pushDelivery = delivery
        let result = await delivery.value
        if current == generation { pushDelivery = nil }
        return result
    }

    private func imageFailureReason(_ error: Error, localReadFailed: Bool) -> String {
        if let refusal = error as? QQBotTransport.APIError { return refusal.detail }
        if let imageError = error as? QQBotTransport.ImageError {
            switch imageError {
            case .noSource:
                return localReadFailed
                    ? line("The plugin PNG could not be read and no valid HTTPS image URL was available.", "无法读取插件 PNG，也没有有效的 HTTPS 图片直链")
                    : line("A valid HTTPS image URL is required.", "需要有效的 HTTPS 图片直链")
            case .missingFileInfo:
                return line("QQ did not return file_info.", "QQ 未返回 file_info")
            }
        }
        if let network = error as? URLError {
            // The URL error's description can contain request metadata.
            return line("Network error \(network.errorCode)", "网络错误 \(network.errorCode)")
        }
        return line("QQ could not send the image.", "QQ 未能发送图片")
    }

    private func line(_ english: String, _ chinese: String) -> String {
        record.language?.hasPrefix("zh") == true ? chinese : english
    }
}
