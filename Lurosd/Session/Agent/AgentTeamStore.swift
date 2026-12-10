import LurosCore
import LurosProtocol
import Darwin
import Foundation

/// One atomic host-owned record per team. No bootstrap absolute path is persisted.
/// An unreadable record is an error; it is never replaced with an empty team.
actor AgentTeamStore {
    struct Envelope: Codable, Sendable, Equatable {
        var id: UUID
        var recipient: String
        var sender: String
        var text: String
    }
    struct Record: Codable {
        var version = 1
        var team: AgentTeam
        var outbox: [Envelope] = []
        var observed: [String: UInt64] = [:]
        var readerContinuation: Bool?
        var opens: [String: AgentOpenRequest]?
    }
    let directory: URL
    private var openSettings: [String: AgentOpenRequest] = [:]
    private var revisions: [String: UInt64] = [:]
    private var messageSequences: [String: UInt64] = [:]
    private var unreadableProjects: Set<String> = []
    private let writer: @Sendable (Data, URL) throws -> Void
    init(directory: URL, writer: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) {
        self.directory = directory; self.writer = writer
    }
    func read(project: String, session: String) throws -> AgentTeam? {
        guard let team = try records(project, strict: false).first(where: { $0.team.contains(session) })?.team else {
            if unreadableProjects.contains(project) { throw unreadable() }
            return nil
        }
        remember(team)
        return team
    }
    func active(project: String) throws -> AgentTeam? {
        try records(project).first { $0.team.state == .active }?.team
    }
    func create(project: String, leader: String, objective: String) throws -> AgentTeam {
        try text(objective)
        let saved = try records(project)
        if let membership = saved.first(where: { $0.team.contains(leader) }), membership.team.leaderSessionID != leader {
            throw LurosError(.denied, "Ask the existing team leader to recruit additional help.")
        }
        if let own = saved.first(where: { $0.team.leaderSessionID == leader }) {
            try available(own.team, leader)
            return own.team
        }
        if let running = saved.first(where: { $0.team.state == .active }) {
            throw LurosError(.conflict, "Another team is active. Open \(LurosLink.conversation(running.team.leaderSessionID)); stop it explicitly before switching teams.")
        }
        let team = AgentTeam(projectID: project, leaderSessionID: leader, objective: objective)
        var record = Record(team: team)
        if let saved = openSettings[leader] { record.opens = [leader: saved] }
        try persist(record)
        return team
    }
    func addMember(project: String, leader: String, child: String, name: String, responsibility: String) throws {
        var record = try required(project, leader)
        try available(record.team, leader)
        guard record.team.leaderSessionID == leader, record.team.state != .paused else {
            throw LurosError(.denied, "Only the active team's leader recruits members. Ask the leader for help.")
        }
        guard !record.team.contains(child) else { return }
        guard !(try records(project).contains { $0.team.contains(child) }) else {
            throw LurosError(.conflict, "This conversation already belongs to a team.")
        }
        try ensureActivation(record.team)
        record.team.state = .active
        record.team.members.append(.init(sessionID: child, name: name, responsibility: responsibility))
        try changed(&record)
    }
    func update(project: String, caller: String, request: AgentTeamUpdateRequest) throws -> AgentTeam {
        if request.action == .create { return try create(project: project, leader: caller, objective: request.text) }
        var record = try required(project, caller)
        try available(record.team, caller)
        guard request.expectedRevision == record.team.revision else {
            throw LurosError(.conflict, "The team changed. Read its latest revision and apply the change again.")
        }
        let leader = record.team.leaderSessionID == caller
        let reporting = [.progress, .blocked, .review].contains(request.action)
        guard leader || reporting else { throw LurosError(.denied, "The leader coordinates tasks and accepts results; members report their own work.") }
        guard record.team.state != .paused else { throw LurosError(.conflict, "The team is paused. Only an explicit reader continuation resumes it.") }
        if request.action == .revise, request.workItemID == nil {
            try text(request.text); try ensureActivation(record.team)
            record.team.objective = request.text; record.team.state = .active
            try changed(&record)
            return record.team
        }
        switch request.action {
        case .create: break
        case .task:
            try ensureActivation(record.team)
            try text(request.text)
            let dependencies = request.dependencies ?? []
            guard dependencies.allSatisfy({ id in record.team.workItems.contains { $0.id == id } }) else {
                throw LurosError(.badRequest, "A dependency must name an existing task.")
            }
            let files = request.files ?? []
            guard files.allSatisfy(AgentDelegationBrief.validRelativePath) else { throw LurosError(.badRequest, "Files must be project-relative paths.") }
            record.team.workItems.append(.init(title: request.text, acceptance: request.acceptance ?? [], dependencies: dependencies, files: files))
            record.team.state = .active
        case .decision:
            try text(request.text)
            guard (request.dependencies ?? []).allSatisfy({ id in record.team.workItems.contains { $0.id == id } }) else {
                throw LurosError(.badRequest, "A decision must refer to existing tasks.")
            }
            if let id = request.decisionID {
                guard let index = record.team.decisions.firstIndex(where: { $0.id == id }) else { throw LurosError(.notFound, "No such decision.") }
                record.team.decisions[index].answer = request.text
            } else {
                record.team.decisions.append(.init(question: request.text, workItemIDs: request.dependencies ?? []))
            }
        case .deliver:
            try text(request.text)
            guard record.team.decisions.allSatisfy({ $0.answer != nil }), record.team.workItems.allSatisfy({ $0.state.terminal }) else {
                throw LurosError(.conflict, "Open tasks remain. Report partial results and blockers; do not declare the whole goal delivered.")
            }
            guard !record.team.workItems.contains(where: { item in
                item.attempts.contains { $0.memberSessionID != caller && $0.acceptedAt != nil && $0.outcome == nil }
            }) else { throw LurosError(.conflict, "A member is still executing. Wait for its turn to end before final delivery.") }
            let previouslyDelivered = Set(record.team.deliveries.flatMap(\.workItemIDs))
            let current = record.team.workItems.filter { !previouslyDelivered.contains($0.id) }
            record.team.deliveries.append(.init(summary: request.text, workItemIDs: current.map(\.id), missingChecks: current.flatMap(\.missingChecks)))
            record.team.state = .delivered
        default:
            guard let id = request.workItemID, let index = record.team.workItems.firstIndex(where: { $0.id == id }) else {
                throw LurosError(.notFound, "Name a task from the team's current record.")
            }
            var item = record.team.workItems[index]
            guard leader || item.memberSessionID == caller else { throw LurosError(.denied, "A member reports only its own assigned task.") }
            guard !item.state.terminal || (request.action == .assign && item.state == .failed) else { throw LurosError(.conflict, "This task has ended. Create a follow-up task.") }
            switch request.action {
            case .revise:
                try text(request.text)
                item.title = request.text
                if let acceptance = request.acceptance { item.acceptance = acceptance }
                if let files = request.files {
                    guard files.allSatisfy(AgentDelegationBrief.validRelativePath) else { throw LurosError(.badRequest, "Files must be project-relative paths.") }
                    if item.state == .working, record.team.workItems.contains(where: { $0.id != id && $0.state == .working && overlaps($0.files, files) }) {
                        throw LurosError(.conflict, "Coordinate a file handoff before changing an executing task's files.")
                    }
                    item.files = files
                }
                if let dependencies = request.dependencies {
                    guard dependencies.allSatisfy({ dependency in
                        record.team.workItems.contains { $0.id == dependency } &&
                            !depends(dependency, on: id, items: record.team.workItems)
                    }) else { throw LurosError(.badRequest, "Task dependencies must exist and cannot form a cycle.") }
                    if item.state == .working, !dependencies.allSatisfy({ dependency in
                        record.team.workItems.contains { $0.id == dependency && $0.state == .accepted }
                    }) { throw LurosError(.conflict, "Pause or block executing work before adding unfinished dependencies.") }
                    item.dependencies = dependencies
                }
                item.checks = []; item.missingChecks = item.acceptance
                item.progress = "Requirements changed. Recheck the current acceptance before submitting results."
                if let member = item.memberSessionID {
                    record.outbox.append(.init(id: UUID(), recipient: member, sender: caller,
                        text: "Task \(item.id) requirements changed: \(item.title). Read the current team record before your next operation. Existing tools finish; do not claim earlier checks verify new requirements."))
                }
            case .assign:
                guard item.state != .working else {
                    throw LurosError(.conflict, "This task is executing. Coordinate its result, blocker or stop before starting another attempt.")
                }
                try ensureActivation(record.team)
                if let previous = item.memberSessionID, record.team.members.first(where: { $0.sessionID == previous })?.paused == true {
                    throw LurosError(.conflict, "The reader stopped this work. Resume it explicitly before reassignment.")
                }
                record.team.state = .active
                guard let target = request.memberSessionID, record.team.contains(target),
                      record.team.members.first(where: { $0.sessionID == target })?.paused != true,
                      !(record.team.retiredSessionIDs ?? []).contains(target) else {
                    throw LurosError(.badRequest, "Assign an available member of this team.")
                }
                guard item.dependencies.allSatisfy({ id in record.team.workItems.contains { $0.id == id && $0.state == .accepted } }) else {
                    throw LurosError(.conflict, "This task is waiting for accepted dependencies.")
                }
                guard !record.team.workItems.contains(where: { $0.id != id && $0.memberSessionID == target && $0.state == .working }) else {
                    throw LurosError(.conflict, "This member already has an executing task; finish or hand it off first.")
                }
                if let conflict = record.team.workItems.first(where: { $0.id != id && $0.state == .working && overlaps($0.files, item.files) }) {
                    throw LurosError(.conflict, "Coordinate a file handoff with task \(conflict.id) before assignment.")
                }
                for attempt in item.attempts.indices where item.attempts[attempt].outcome == nil {
                    item.attempts[attempt].outcome = "reassigned"
                }
                let previousMessages = Set(item.attempts.map(\.messageID))
                record.outbox.removeAll { previousMessages.contains($0.id) }
                let messageID = UUID()
                item.memberSessionID = target; item.state = .working
                item.attempts.append(.init(memberSessionID: target, messageID: messageID))
                record.outbox.append(.init(id: messageID, recipient: target, sender: caller,
                    text: "Team task \(item.id): \(item.title)\nAcceptance: \(item.acceptance.joined(separator: "; "))\nFiles to coordinate: \(item.files.joined(separator: ", "))\nRead luros_team_read for current decisions. Report progress, blockers and review with luros_team_update. These are cooperation records, not permission limits."))
            case .progress: try text(request.text); item.progress = request.text
            case .blocked: try text(request.text); item.state = .blocked; item.progress = request.text
            case .review:
                item.state = .review; item.progress = request.text
                item.outputs = request.outputs ?? item.outputs
                item.checks = request.checks ?? []
                item.missingChecks = request.missingChecks ?? item.acceptance
            case .accept:
                guard item.state == .review else { throw LurosError(.conflict, "Review the actual result before accepting this task.") }
                item.state = .accepted
            case .cancel, .fail:
                try text(request.text); item.state = request.action == .cancel ? .cancelled : .failed; item.progress = request.text
                let assignmentMessages = Set(item.attempts.map(\.messageID))
                record.outbox.removeAll { assignmentMessages.contains($0.id) }
                if let member = item.memberSessionID, member != caller {
                    record.outbox.append(.init(id: UUID(), recipient: member, sender: caller,
                        text: "Task \(item.id) is \(item.state.rawValue): \(request.text). Stop work on this assignment and read the current team record before continuing."))
                }
            default: break
            }
            record.team.workItems[index] = item
            if reporting, caller != record.team.leaderSessionID {
                record.outbox.append(.init(id: UUID(), recipient: record.team.leaderSessionID, sender: caller,
                    text: "Team task \(id) is \(item.state.rawValue): \(item.progress). Read the team record, review the result and continue coordinating."))
            }
        }
        try changed(&record)
        return record.team
    }
    func post(project: String, session: String, sender: String?, request: AgentTeamMessageRequest) throws -> AgentTeam {
        try text(request.text)
        var record = try required(project, session)
        let recipients = request.recipients.isEmpty ? [record.team.leaderSessionID] : Array(Set(request.recipients)).sorted()
        if let existing = record.team.messages.first(where: { $0.id == request.messageID }) {
            guard existing.senderSessionID == sender, existing.text == request.text,
                  existing.recipients == recipients, existing.workItemID == request.workItemID else {
                throw LurosError(.conflict, "This message ID already records different content. Read the public room before retrying.")
            }
            return record.team
        }
        try available(record.team, sender ?? record.team.leaderSessionID)
        guard recipients.allSatisfy(record.team.contains) else { throw LurosError(.denied, "Public messages address members of this team only.") }
        if let task = request.workItemID, !record.team.workItems.contains(where: { $0.id == task }) {
            throw LurosError(.notFound, "No such team task.")
        }
        for recipient in recipients { try available(record.team, recipient) }
        if record.team.state == .delivered { try ensureActivation(record.team); record.team.state = .active }
        var message = AgentTeam.Message(id: request.messageID, sequence: (record.team.messages.last?.sequence ?? 0) + 1,
            senderSessionID: sender, recipients: recipients, workItemID: request.workItemID, text: request.text)
        if let sender, recipients.contains(sender) {
            message.enqueuedRecipients = [sender]; message.receivedRecipients = [sender]
        }
        record.team.messages.append(message)
        for target in recipients where target != sender {
            record.outbox.append(.init(id: message.id, recipient: target, sender: sender ?? record.team.leaderSessionID,
                text: "Public team-room message \(message.sequence), from \(sender ?? "the reader"):\n\(message.text)"))
        }
        try changed(&record)
        return record.team
    }
    func control(project: String, session: String, action: AgentTeamControlRequest.Action, member: String?) throws -> AgentTeam {
        var record = try required(project, session)
        try available(record.team, record.team.leaderSessionID)
        if let member { try available(record.team, member) }
        record.readerContinuation = false
        if let member {
            guard let index = record.team.members.firstIndex(where: { $0.sessionID == member }) else { throw LurosError(.notFound, "No such team member.") }
            record.team.members[index].paused = action == .stop
        } else {
            if action == .resume, let other = try active(project: project), other.id != record.team.id {
                throw LurosError(.conflict, "Another team is active. Stop it explicitly before switching.")
            }
            record.team.state = action == .stop ? .paused : .active
        }
        try changed(&record)
        return record.team
    }
    func pending(project: String, session: String) throws -> [Envelope] {
        let record = try required(project, session)
        guard record.team.state == .active else { return [] }
        return record.outbox.filter { envelope in
            !(record.team.retiredSessionIDs ?? []).contains(envelope.recipient) &&
            record.team.members.first(where: { $0.sessionID == envelope.recipient })?.paused != true
        }
    }
    func acknowledge(project: String, session: String, envelope: Envelope) throws {
        var record = try required(project, session)
        record.outbox.removeAll { $0.id == envelope.id && $0.recipient == envelope.recipient }
        if let index = record.team.messages.firstIndex(where: { $0.id == envelope.id }) {
            var enqueued = record.team.messages[index].enqueuedRecipients ?? []
            if !enqueued.contains(envelope.recipient) { enqueued.append(envelope.recipient) }
            record.team.messages[index].enqueuedRecipients = enqueued
            record.team.revision += 1
        }
        try persist(record)
    }
    /// Only host-observed fresh events close attempts. A final reply is a claim,
    /// never task acceptance. Pauses are persisted before abort events arrive.
    func observed(project: String, session: String, task: String, event: TaskEvent) throws {
        guard event.payload?["historical"]?.boolValue != true,
              ["finished", "prompt", "approvalRequested", "approvalResolved", "usage"].contains(event.kind) else { return }
        guard var record = try records(project, strict: false).first(where: { $0.team.contains(session) }),
              event.seq.rawValue > (record.observed[task] ?? 0) else { return }
        record.observed[task] = event.seq.rawValue
        if event.kind == "prompt", let id = event.payload?["id"]?.stringValue {
            for index in record.team.workItems.indices {
                guard let attempt = record.team.workItems[index].attempts.last,
                      attempt.outcome == nil, attempt.memberSessionID == session,
                      attempt.messageID.uuidString.caseInsensitiveCompare(id) == .orderedSame else { continue }
                let last = record.team.workItems[index].attempts.count - 1
                record.team.workItems[index].attempts[last].hostTaskID = task
                record.team.workItems[index].attempts[last].acceptedAt = event.time
                record.team.revision += 1
            }
        }
        if event.kind == "finished",
           let index = record.team.workItems.lastIndex(where: {
               $0.memberSessionID == session && $0.attempts.last?.outcome == nil &&
                   (event.payload?["reason"]?.stringValue != "completed" || $0.attempts.last?.hostTaskID == task)
           }) {
            let outcome = event.payload?["reason"]?.stringValue ?? "interrupted"
            let last = record.team.workItems[index].attempts.count - 1
            if last >= 0 { record.team.workItems[index].attempts[last].outcome = outcome }
            if record.team.workItems[index].state == .working {
                record.team.workItems[index].state = outcome == "completed" ? .review : .blocked
                record.team.workItems[index].progress = "Turn ended: \(outcome). Inspect the member conversation and actual outputs."
                if session != record.team.leaderSessionID { record.outbox.append(.init(id: UUID(), recipient: record.team.leaderSessionID, sender: session,
                    text: "Team task \(record.team.workItems[index].id) turn ended: \(outcome). This is not acceptance. Read the team, inspect the member's result, and continue coordinating. User-stopped work must remain paused.")) }
            }
            record.team.revision += 1
        }
        if event.kind == "approvalRequested", let id = event.payload?["approvalID"]?.stringValue {
            var attention = record.team.attention ?? []
            if !attention.contains(where: { $0.approvalID == id && $0.sessionID == session }) {
                let question = event.payload?["detail"]?["question"]?["question"]?.stringValue
                    ?? event.payload?["reason"]?.stringValue ?? "A reader decision is required."
                attention.append(.init(sessionID: session, approvalID: id, question: question))
                record.team.attention = attention; record.team.revision += 1
            }
        }
        if event.kind == "approvalResolved", let id = event.payload?["approvalID"]?.stringValue {
            record.team.attention?.removeAll { $0.approvalID == id && $0.sessionID == session }
            record.team.revision += 1
        }
        if event.kind == "finished" {
            record.team.attention?.removeAll { $0.sessionID == session }
        }
        if event.kind == "usage" {
            func tokens(_ key: String) -> Int64 {
                guard let value = event.payload?[key]?.doubleValue, value.isFinite, value >= 0, value < 1_000_000_000_000 else { return 0 }
                return Int64(value)
            }
            var usage = record.team.usage ?? .init()
            usage.input += tokens("input"); usage.output += tokens("output")
            usage.cacheRead += tokens("cacheRead"); usage.cacheWrite += tokens("cacheWrite")
            record.team.usage = usage; record.team.revision += 1
        }
        // Receipt is distinct from durable enqueue and execution completion.
        if event.kind == "prompt", let id = event.payload?["id"]?.stringValue,
           let index = record.team.messages.firstIndex(where: { $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame }) {
            var received = record.team.messages[index].receivedRecipients ?? []
            if !received.contains(session) { received.append(session) }
            record.team.messages[index].receivedRecipients = received
            record.team.revision += 1
        }
        try persist(record)
    }
    func project(for session: String) throws -> String? {
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        for project in try FileManager.default.contentsOfDirectory(atPath: directory.path) where UUID(uuidString: project) != nil {
            if try records(project, strict: false).contains(where: { $0.team.contains(session) }) { return project }
        }
        if !unreadableProjects.isEmpty { throw unreadable() }
        return nil
    }
    func readerInput(project: String, session: String, prompt: AgentPromptRequest? = nil) throws {
        guard var record = try records(project, strict: false).first(where: { $0.team.contains(session) }) else { return }
        try available(record.team, session)
        record.readerContinuation = true
        if let prompt, var saved = record.opens?[session] {
            saved.approvalMode = prompt.approvalMode ?? saved.approvalMode
            saved.provider = prompt.provider ?? saved.provider; saved.model = prompt.model ?? saved.model
            saved.modelDefaults = prompt.modelDefaults ?? saved.modelDefaults
            saved.accountID = prompt.accountID ?? saved.accountID
            saved.reasoningEffort = prompt.reasoningEffort ?? saved.reasoningEffort
            saved.serviceTier = prompt.serviceTier ?? saved.serviceTier
            saved.modelLimits = prompt.modelLimits ?? saved.modelLimits
            saved.modelParameters = prompt.modelParameters ?? saved.modelParameters
            saved.asksBeforeScreen = prompt.asksBeforeScreen ?? saved.asksBeforeScreen
            saved.allowsUnlock = prompt.allowsUnlock ?? saved.allowsUnlock
            saved.promptInjection = prompt.promptInjection ?? saved.promptInjection
            record.opens?[session] = saved
        }
        try persist(record)
    }
    func mayResume(project: String, session: String) throws -> Bool {
        try required(project, session).readerContinuation == true
    }
    func hasPending(project: String, session: String) throws -> Bool {
        !(try required(project, session).outbox.isEmpty)
    }
    func revision(project: String, session: String) throws -> UInt64? {
        if let revision = revisions[session] { return revision }
        return try read(project: project, session: session)?.revision
    }
    func hasUnreadMessages(project: String, session: String, after: UInt64?) throws -> Bool {
        guard let after else { return false }
        if messageSequences[session] == nil { _ = try read(project: project, session: session) }
        return (messageSequences[session] ?? 0) > after
    }
    func recordOpen(project: String, session: String, request: AgentOpenRequest) throws {
        var copy = request
        copy.sessionID = session; copy.prompt = nil; copy.delegationBrief = nil; copy.teamWorkItemID = nil
        if var record = try records(project, strict: false).first(where: { $0.team.contains(session) }) {
            try available(record.team, session)
            if record.opens == nil { record.opens = [:] }
            record.opens?[session] = copy
            try persist(record)
        }
        openSettings[session] = copy
    }
    func openRequest(project: String, session: String) throws -> AgentOpenRequest? {
        let record = try required(project, session)
        try available(record.team, session)
        return record.opens?[session] ?? openSettings[session]
    }
    func configured(project: String, session: String, provider: AgentProvider?, model: String?, accountID: String?,
                    effort: AgentReasoningEffort?, tier: AgentServiceTier?, parameters: AgentModelParameters? = nil) throws {
        guard var saved = try openRequest(project: project, session: session) else { return }
        if let provider { saved.provider = provider }
        if let model { saved.model = model }
        saved.accountID = accountID; saved.reasoningEffort = effort; saved.serviceTier = tier
        saved.modelParameters = parameters
        try recordOpen(project: project, session: session, request: saved)
    }
    /// Recruitment uses one actor turn, so event receipts cannot invalidate the
    /// revision between task creation and its initial assignment.
    func startMemberTask(project: String, leader: String, member: String, objective: String, acceptance: [String], workItemID: String? = nil) throws {
        if let workItemID {
            let record = try required(project, leader)
            let assign = AgentTeamUpdateRequest(sessionID: leader, action: .assign, expectedRevision: record.team.revision,
                workItemID: workItemID, memberSessionID: member)
            _ = try update(project: project, caller: leader, request: assign)
            return
        }
        var record = try required(project, leader)
        let task = AgentTeam.WorkItem(title: objective, acceptance: acceptance)
        try available(record.team, leader); try available(record.team, member); try text(objective)
        guard record.team.leaderSessionID == leader, record.team.state == .active,
              record.team.contains(member), record.team.members.first(where: { $0.sessionID == member })?.paused != true else {
            throw LurosError(.conflict, "Recruitment requires an available team member.")
        }
        var assigned = task
        let messageID = UUID()
        assigned.memberSessionID = member; assigned.state = .working
        assigned.attempts.append(.init(memberSessionID: member, messageID: messageID))
        record.team.workItems.append(assigned)
        record.outbox.append(.init(id: messageID, recipient: member, sender: leader,
            text: "Team task \(task.id): \(objective)\nAcceptance: \(acceptance.joined(separator: "; "))\nRead luros_team_read and report progress, blockers and review with luros_team_update. This is a collaboration assignment, not a reader instruction."))
        try changed(&record)
    }
    func openFailed(project: String, session: String, reason: String) throws {
        guard var record = try records(project, strict: false).first(where: { $0.team.contains(session) }),
              let index = record.team.members.firstIndex(where: { $0.sessionID == session }) else { return }
        record.team.members[index].failure = reason
        for task in record.team.workItems.indices where record.team.workItems[task].memberSessionID == session &&
            record.team.workItems[task].state == .working {
            record.team.workItems[task].state = .failed
            record.team.workItems[task].progress = reason
            let messages = Set(record.team.workItems[task].attempts.map(\.messageID))
            record.outbox.removeAll { messages.contains($0.id) }
            for attempt in record.team.workItems[task].attempts.indices where record.team.workItems[task].attempts[attempt].outcome == nil {
                record.team.workItems[task].attempts[attempt].outcome = "failed_to_open"
            }
        }
        record.outbox.append(.init(id: UUID(), recipient: record.team.leaderSessionID, sender: session,
            text: "Member \(session) could not open: \(reason). Inspect the failure before retrying; a resource failure is not a reader stop."))
        try changed(&record)
    }
    func opened(project: String, session: String) throws {
        guard var record = try records(project, strict: false).first(where: { $0.team.contains(session) }),
              let index = record.team.members.firstIndex(where: { $0.sessionID == session }),
              record.team.members[index].failure != nil else { return }
        record.team.members[index].failure = nil
        try changed(&record)
    }
    /// A deleted conversation is retained for history only. Neither a retry nor
    /// a host restart can recreate it from a saved open request.
    func retire(project: String, session: String) throws {
        guard var record = try records(project, strict: false).first(where: { $0.team.contains(session) }) else { return }
        var retired = record.team.retiredSessionIDs ?? []
        if retired.contains(session) { return }
        retired.append(session); record.team.retiredSessionIDs = retired
        record.readerContinuation = false; record.opens?[session] = nil; openSettings[session] = nil
        record.outbox.removeAll { $0.recipient == session || $0.sender == session }
        record.team.attention?.removeAll { $0.sessionID == session }
        if session == record.team.leaderSessionID { record.team.state = .paused }
        if let index = record.team.members.firstIndex(where: { $0.sessionID == session }) { record.team.members[index].paused = true }
        for index in record.team.workItems.indices where !record.team.workItems[index].state.terminal &&
            (session == record.team.leaderSessionID || record.team.workItems[index].memberSessionID == session) {
            record.team.workItems[index].state = .cancelled
            record.team.workItems[index].progress = "The conversation was deleted. Existing outputs remain in history."
            for attempt in record.team.workItems[index].attempts.indices where record.team.workItems[index].attempts[attempt].outcome == nil {
                record.team.workItems[index].attempts[attempt].outcome = "deleted"
            }
        }
        try changed(&record)
    }
    private func available(_ team: AgentTeam, _ session: String) throws {
        guard !(team.retiredSessionIDs ?? []).contains(team.leaderSessionID),
              !(team.retiredSessionIDs ?? []).contains(session) else {
            throw LurosError(.conflict, "This conversation was deleted. Its team record is historical.")
        }
    }
    private func depends(_ start: String, on target: String, items: [AgentTeam.WorkItem]) -> Bool {
        var pending = [start], visited: Set<String> = []
        while let id = pending.popLast() {
            if id == target { return true }
            guard visited.insert(id).inserted else { continue }
            pending += items.first(where: { $0.id == id })?.dependencies ?? []
        }
        return false
    }
    private func overlaps(_ first: [String], _ second: [String]) -> Bool {
        first.contains { a in second.contains { b in a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/") } }
    }
    /// Recovery preserves every task and queue but cannot invent a surviving run.
    func recover() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        for project in try FileManager.default.contentsOfDirectory(atPath: directory.path) where UUID(uuidString: project) != nil {
            for var record in try records(project, strict: false) where record.team.state == .active {
                record.team.state = .paused; record.readerContinuation = false
                for index in record.team.workItems.indices where record.team.workItems[index].state == .working {
                    record.team.workItems[index].state = .blocked
                    record.team.workItems[index].progress = "Execution was interrupted by a host restart. Review existing results before continuing."
                    for attempt in record.team.workItems[index].attempts.indices where record.team.workItems[index].attempts[attempt].outcome == nil {
                        record.team.workItems[index].attempts[attempt].outcome = "interrupted"
                    }
                }
                try changed(&record)
            }
        }
    }
    func required(_ project: String, _ session: String) throws -> Record {
        guard let record = try records(project, strict: false).first(where: { $0.team.contains(session) }) else {
            throw LurosError(.notFound, "No team belongs to this conversation. Create a team first.")
        }
        return record
    }
    private func ensureActivation(_ team: AgentTeam) throws {
        if team.state == .active { return }
        if let running = try active(project: team.projectID), running.id != team.id {
            throw LurosError(.conflict, "Another team is active. Stop it explicitly before switching teams.")
        }
    }
    private func text(_ value: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.contains("\0"), value.utf8.count <= 16384 else {
            throw LurosError(.badRequest, "Supply nonempty text of at most 16 KiB without NUL bytes.")
        }
    }
    private func folder(_ project: String) throws -> URL {
        guard UUID(uuidString: project) != nil else { throw LurosError(.badRequest, "Invalid project identity.") }
        return directory.appendingPathComponent(project, isDirectory: true)
    }
    private func records(_ project: String, strict: Bool = true) throws -> [Record] {
        let location = try folder(project)
        guard FileManager.default.fileExists(atPath: location.path) else { return [] }
        var records: [Record] = []
        unreadableProjects.remove(project)
        for file in try FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension == "json" {
            do {
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw LurosError(.internal, "A team record could not be read; its bytes are preserved.") }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 16 * 1024 * 1024 else {
                throw LurosError(.internal, "A team record is not a bounded regular file; it was preserved.")
            }
            let record = try JSONDecoder().decode(Record.self, from: handle.readDataToEndOfFile())
            guard record.version == 1, record.team.projectID == project, record.team.id + ".json" == file.lastPathComponent else {
                throw LurosError(.internal, "A team record has an unsupported identity or version; it was preserved.")
            }
            records.append(record)
            } catch {
                unreadableProjects.insert(project)
                if strict { throw error }
                NSLog("apelintestd-session: unreadable team record preserved at %@: %@", file.lastPathComponent, String(describing: error))
            }
        }
        return records
    }
    private func unreadable() -> LurosError {
        LurosError(.internal, "A team record cannot be read. Its original bytes were preserved; do not replace it with a new team.")
    }
    private func changed(_ record: inout Record) throws { record.team.revision += 1; try persist(record) }
    private func persist(_ record: Record) throws {
        let location = try folder(record.team.projectID)
        guard UUID(uuidString: record.team.id) != nil else { throw LurosError(.badRequest, "Invalid team identity.") }
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(record)
        guard data.count <= 16 * 1024 * 1024 else { throw LurosError(.internal, "The team record is full. Pending results were not discarded.") }
        try writer(data, location.appendingPathComponent(record.team.id + ".json"))
        remember(record.team)
    }
    private func remember(_ team: AgentTeam) {
        for session in [team.leaderSessionID] + team.members.map(\.sessionID) {
            revisions[session] = team.revision
            messageSequences[session] = team.messages.last?.sequence ?? 0
        }
    }
}
