import ApelinCore
import ApelinProtocol
import Foundation

/// Agent sessions: one apelin-agent per session (instance = session ID).
/// The session is a task of kind `agent`; the worker emits its events. The
/// host resolves the project, keeps each session's approval mode and the
/// approvals the app gave, and re-decides `agentRunCode` itself — the agent's
/// evidence is checked, never believed.
///
/// An agent reaches other conversations too (`AgentConversations`,
/// `AgentConversationRules`): it opens one in its own project or another
/// under its own mode, sends one a message as the user's, lists and reads a
/// project's, and aborts or closes the ones it opened. Another project is
/// reached under Confirm only with the user's approval. Approving,
/// steering and compacting stay the app's.
enum AgentHandler: DomainHandler {
    /// The instance key of the agent worker that imports credentials, runs
    /// sign-ins, lists and forgets accounts; it serves no session. One
    /// executable writes and reads the keychain group the sessions use.
    static let credentialInstance = "credential-import"

    static func handle(_ request: HostRequest, host: SessionHost) async -> HostReply {
        switch request.operation {
        case .agentPluginCatalog, .agentPluginDispatch, .agentPluginSync, .agentPluginReply:
            return await AgentPluginHandler.handle(request, host: host)
        case .agentDelegation:
            return await AgentDelegationHandler.handle(request, host: host)
        case .agentOpen:
            return await open(request, host: host)
        case .agentPrompt:
            return await prompt(request, host: host)
        case .agentSteer:
            return await forward(request, AgentSteerRequest.self, host: host) { $0.sessionID }
        case .agentAbort:
            return await abort(request, host: host)
        case .agentCompact:
            return await forward(request, AgentCompactRequest.self, host: host) { $0.sessionID }
        // The composer's row picked another model: the session applies it
        // between runs, and records the total that model reads.
        case .agentQueue:
            return await forward(request, AgentQueueRequest.self, host: host) { $0.sessionID }
        case .agentSetTitle:
            return await request.serve(AgentSetTitleRequest.self) { update in
                guard request.caller == .app else {
                    throw ApelinError(.denied, "会话标题只能由主应用同步。")
                }
                return try await AgentSessionTable.shared.synchronizeTitle(update, state: host.stateDirectory)
            }
        case .agentConfigure:
            return await forward(request, AgentConfigureRequest.self, host: host) { $0.sessionID }
        case .agentSetRunMode:
            return await forward(request, AgentSetRunModeRequest.self, host: host) { $0.sessionID }
        case .agentUpdatePolicy:
            return await updatePolicy(request, host: host)
        // The reader's changes to the history, the app's alone (CallerPolicy):
        // the session's worker makes each one, between runs.
        case .agentRewind:
            return await forward(request, AgentRewindRequest.self, host: host) { $0.sessionID }
        case .agentEditMessage:
            return await forward(request, AgentEditMessageRequest.self, host: host) { $0.sessionID }
        case .agentDeleteReply:
            return await forward(request, AgentDeleteReplyRequest.self, host: host) { $0.sessionID }
        case .agentFork:
            return await fork(request, host: host)
        case .agentApprove:
            return await approve(request, host: host)
        case .agentAttach:
            return await attach(request, host: host)
        case .agentList:
            return await request.serve(AgentListRequest.self) { list in
                // An agent lists its own project's conversations, another
                // project's it may reach, or in General Chat every one's it
                // may reach, with those that have not run since the host
                // started.
                if let caller = try await callerSession(request, host: host) {
                    return try await AgentConversationList.list(
                        list,
                        caller: caller,
                        table: .shared,
                        registry: host.registry,
                        home: host.home,
                        state: host.stateDirectory
                    )
                }
                // The app's: the sessions it may follow, every project's or one's.
                var projectID: String?
                if list.projectID != nil || list.projectName != nil {
                    projectID = try AgentProjects.resolve(
                        home: host.home,
                        projectID: list.projectID,
                        projectName: list.projectName
                    ).id
                }
                return await AgentListResponse(sessions: AgentSessionTable.shared.summaries(
                    registry: host.registry,
                    projectID: projectID
                ))
            }
        case .agentClose:
            return await forward(request, AgentCloseRequest.self, host: host) { $0.sessionID }
        case .agentRunCode:
            return await runCode(request, host: host)
        // MCP tool discovery is app-only and reads the protected server config.
        case .agentCredentialImport, .agentAccountList, .agentSkillList, .agentRewritePrompt,
             .agentAPIConfiguration, .agentSetTraeCheckInDeviceID, .agentModelList, .agentSignOut, .agentProviderBalances, .agentProviderQuota, .agentCheckIn,
             .agentMCPTools:
            return await host.forward(request, to: .agent, instance: credentialInstance)
        // The probe runs for up to a minute: a task, so the page shows each
        // stage as it happens instead of only the report at the end.
        case .agentModelTest:
            do {
                _ = try request.decode(AgentModelTestRequest.self)
            } catch {
                return request.fail(error)
            }
            return await host.startTask(request, kind: .modelTest, role: .agent, instance: credentialInstance)
        case .agentModelTestCancel:
            do {
                let taskID = try request.decode(AgentModelTestCancelRequest.self).taskID
                guard let record = await host.registry.record(taskID), record.kind == .modelTest else {
                    throw ApelinError(.notFound, "This model test has ended.")
                }
            } catch {
                return request.fail(error)
            }
            return await host.cancel(request, AgentModelTestCancelRequest.self)
        case .agentModelActivate:
            do {
                _ = try request.decode(AgentModelActivateRequest.self)
            } catch {
                return request.fail(error)
            }
            return await host.startTask(request, kind: .signIn, role: .agent, instance: credentialInstance)
        case .agentSignIn:
            do {
                _ = try request.decode(AgentSignInRequest.self)
            } catch {
                return request.fail(error)
            }
            return await host.startTask(request, kind: .signIn, role: .agent, instance: credentialInstance)
        case .agentSignInRespond:
            return await respondToSignIn(request, host: host)
        case .agentSignInCancel:
            do {
                _ = try await signInTask(request.decode(AgentSignInCancelRequest.self).taskID, host: host)
            } catch {
                return request.fail(error)
            }
            return await host.cancel(request, AgentSignInCancelRequest.self)
        default:
            return request.fail(ApelinError(.badRequest, "\(request.operation.rawValue) is not an agent operation"))
        }
    }

    /// 仅在持有当前会话的打开顺序时清理，回复迟到不能重置新会话的权限。
    private static func forgetClosed(_ sessionID: String, task: TaskID, host: SessionHost) async {
        await host.approvals.forgetSession(sessionID)
        await host.pluginRelay.cancel(sessionID: sessionID, taskID: task.rawValue)
        await AgentSessionTable.shared.forgetGrants(sessionID)
        await AgentSessionTable.shared.stopCommands(in: sessionID, task: task)
    }

    /// 进程响应可能很慢，只让清理过程和重开互斥。断线清理已经持有顺序，直接调用 forgetClosed。
    private static func finishClose(_ sessionID: String, task: TaskID, deleted: Bool, host: SessionHost) async -> Bool {
        let cleared = await AgentOpenTurns.shared.run(for: sessionID) {
            guard await AgentSessionTable.shared.entry(sessionID)?.task.taskID == task else { return false }
            await forgetClosed(sessionID, task: task, host: host)
            if deleted { await retireDeleted(sessionID, host: host) }
            return true
        }
        return cleared == true
    }

    /// The conversation was deleted, not merely idle: its assignment is
    /// cancelled — a member left working would keep its group from ever
    /// closing — and what the report relay still owed it is retired. A
    /// cancellation states a reason and is reported, never painted as success.
    private static func retireDeleted(_ sessionID: String, host: SessionHost) async {
        let opener = AgentSessionLineage.load(session: sessionID, state: host.stateDirectory)?.parentSessionID
        if let opener, let member = try? await host.assignments.assignment(child: sessionID, opener: opener),
           !member.state.isTerminal {
            do {
                _ = try await host.assignments.cancel(child: sessionID, opener: opener,
                                                      reason: "The conversation was deleted.",
                                                      expectedRevision: member.revision)
            } catch {
                NSLog("apelind-session: a deleted conversation's assignment could not be cancelled: %@",
                      error.localizedDescription)
            }
        }
        await AgentReportRelay.shared.retired(session: sessionID)
        if let opener {
            await AgentReportRelay.shared.accountChanged(opener)
        }
    }

    /// A session nothing serves any more: a chat whose worker went with the
    /// process that ran it (the app was quit, the host restarted). Its open
    /// task is left `running` on disk, so every launch finds a row that says
    /// it is working with no way to stop it. Ending that task is what makes
    /// Stop mean something, and what the next `agentOpen` resumes from.
    private static func endDetachedSession(_ sessionID: String, task: TaskID, host: SessionHost) async {
        guard let entry = await AgentSessionTable.shared.entry(sessionID), entry.task.taskID == task else { return }
        await host.workers.endAgent(session: sessionID, task: task)
        if let record = await host.registry.record(entry.task.taskID), !record.state.isTerminal {
            await host.registry.finish(entry.task.taskID, .interrupted, message: "the process that ran it ended")
        }
        // The turn it was in ended with that process, and the conversation
        // that opened it is told so.
        if let ended = await host.registry.record(entry.task.taskID) {
            await AgentReportRelay.shared.interrupted(
                session: sessionID,
                task: entry.task.taskID,
                closing: ended.lastSeq.rawValue
            )
        }
        await forgetClosed(sessionID, task: task, host: host)
        await host.pluginRelay.ended(sessionID: sessionID, taskID: task.rawValue)
    }

    /// Closes every running session of a project, each as `agentClose`
    /// closes one, before the project's folder goes (`projectDelete`), as
    /// the app's Delete closes them first. One its worker will not close
    /// keeps the project.
    static func closeSessions(ofProject projectID: String, host: SessionHost) async throws {
        for entry in await AgentSessionTable.shared.running(project: projectID, registry: host.registry) {
            guard let worker = await host.workers.existing(.agent, instance: entry.sessionID),
                  worker.agentTaskID == entry.task.taskID, !worker.channel.isClosed else {
                if await AgentSessionTable.shared.entry(entry.sessionID)?.task.taskID != entry.task.taskID {
                    throw ApelinError(.conflict, "会话已重新打开，项目未删除。请重试。")
                }
                continue
            }
            do {
                let (reply, _) = try await worker.call(WireRequest(AgentCloseRequest(sessionID: entry.sessionID,
                                                                                     deleted: true)),
                                                       descriptors: [])
                // one that ended meanwhile is closed already
                if case let .failure(error) = reply.result, error.code != .notFound {
                    throw error
                }
            } catch {
                let reason = (error as? ApelinError)?.message ?? String(describing: error)
                throw ApelinError(
                    .conflict,
                    "the project's conversation “\(entry.title ?? entry.sessionID)” could not be closed (\(reason)), so the project was not deleted"
                )
            }
            guard await finishClose(entry.sessionID, task: entry.task.taskID, deleted: true, host: host) else {
                throw ApelinError(.conflict, "会话已更换或关闭被取消，项目未删除。请重试。")
            }
        }
    }

    /// A sign-in task of this host's, still running.
    private static func signInTask(_ taskID: TaskID, host: SessionHost) async throws -> TaskRegistry.Record {
        guard let record = await host.registry.record(taskID), record.kind == .signIn else {
            throw ApelinError(.notFound, "This sign-in has ended. Try again.")
        }
        return record
    }

    /// What the user typed or pasted goes to the worker running that sign-in
    /// and nowhere else: the host neither keeps nor logs it, and a worker
    /// that is gone has nothing to hand it to.
    private static func respondToSignIn(_ request: HostRequest, host: SessionHost) async -> HostReply {
        do {
            let record = try await signInTask(request.decode(AgentSignInRespondRequest.self).taskID, host: host)
            guard !record.state.isTerminal else {
                throw ApelinError(.conflict, "This sign-in has ended. Try again.")
            }
            guard let worker = await host.workers.existing(.agent, instance: credentialInstance),
                  !worker.channel.isClosed
            else {
                throw ApelinError(.notFound, "This sign-in has ended. Try again.")
            }
            return try await worker.call(request.request, descriptors: [])
        } catch {
            return request.fail(error)
        }
    }

    /// The session of the agent worker that sent `request`, still running;
    /// nil for the app. Any other caller is refused.
    private static func callerSession(
        _ request: HostRequest,
        host: SessionHost
    ) async throws -> AgentSessionTable.Entry? {
        switch request.caller {
        case .app:
            return nil
        case let .worker(.agent, instance?):
            guard let entry = await AgentSessionTable.shared.entry(instance),
                  request.workerTaskID == entry.task.taskID,
                  let record = await host.registry.record(entry.task.taskID), !record.state.isTerminal
            else {
                throw ApelinError(.denied, "this agent worker serves no open session")
            }
            return entry
        case .worker:
            throw ApelinError(.denied, "\(request.operation.rawValue) is not available to this caller")
        }
    }

    /// Opens the session in its turn (`AgentOpenTurns`): an open of a
    /// session that is already being opened waits for that one to answer,
    /// then makes every check of its own, so it answers the task the first
    /// one registered instead of registering another. The session is the
    /// one the app names to open again, else a new one; an agent's open is
    /// always of a new one (`AgentConversationRules.childOpen`).
    private static func open(_ request: HostRequest, host: SessionHost) async -> HostReply {
        let asked: AgentOpenRequest
        do {
            asked = try request.decode(AgentOpenRequest.self)
        } catch {
            return request.fail(error)
        }
        let sessionID = (request.caller == .app ? asked.sessionID : nil) ?? UUID().uuidString.lowercased()
        guard UUID(uuidString: sessionID) != nil else {
            return request.fail(ApelinError(.badRequest, "a session ID must be a UUID"))
        }
        let reply = await AgentOpenTurns.shared.run(for: sessionID) {
            await open(request, asked, sessionID: sessionID, host: host)
        }
        return reply ?? request.fail(ApelinError(.cancelled, "the chat was not opened: the request was cancelled"))
    }

    /// Resolves the project, registers the session's task, starts its worker
    /// and hands it the request with the project filled in by the host, and
    /// `hostRestarted` when the app continues a conversation no message has
    /// reached since this host started (`AgentHostRun`). An
    /// agent's open is rewritten first (`AgentConversationRules.childOpen`),
    /// in its own project or another one it names — which under Confirm
    /// spends the user's approval of exactly that open —, takes one of that
    /// project's places for agent-opened sessions, and is announced on the
    /// opener's own task as `conversationOpened`.
    private static func open(
        _ request: HostRequest,
        _ asked: AgentOpenRequest,
        sessionID: String,
        host: SessionHost
    ) async -> HostReply {
        let opener: AgentSessionTable.Entry?
        let open: AgentOpenRequest
        let project: ResolvedProject
        do {
            opener = try await callerSession(request, host: host)
            if let opener {
                let target = asked.projectID == nil && asked.projectName == nil
                    ? opener.project
                    : try AgentProjects.resolve(home: host.home, projectID: asked.projectID, projectName: asked.projectName)
                open = try AgentConversationRules.childOpen(asked, opener: opener, target: target)
                if target != opener.project, opener.mode.asks {
                    let approved = await AgentApprovals.spend(entry: opener, registry: host.registry) {
                        AgentConversationRules.coversOpen(open, target: target, asked: $0)
                    }
                    guard approved else {
                        throw ApelinError(
                            .denied,
                            "approval required: opening a conversation in \(target.name) needs the user's approval of this call"
                        )
                    }
                }
                project = try AgentProjects.resolve(home: host.home, projectID: open.projectID, projectName: open.projectName)
                if project != target {
                    throw ApelinError(.conflict, "the project moved while the conversation was being opened")
                }
            } else {
                guard asked.delegationBrief == nil else {
                    throw ApelinError(.denied, "Only a verified opener may supply a delegation brief.")
                }
                open = asked
                project = try AgentProjects.resolve(
                    home: host.home,
                    projectID: open.projectID,
                    projectName: open.projectName,
                    temporaryID: open.temporaryID
                )
            }
        } catch {
            return request.fail(error)
        }

        // No other open of this session runs until this one has answered
        // (`AgentOpenTurns`), so none registers it between this lookup and
        // the add below, however long the worker takes to open it.
        do {
            // 必须先于任何 worker 事件恢复；已运行的任务也只恢复展示值。
            try await AgentSessionTable.shared.restoreDisplayTitle(session: sessionID, state: host.stateDirectory)
        } catch { return request.fail(error) }
        let existing = await AgentSessionTable.shared.entry(sessionID)
        // A session an agent opened, opened again after the host restarted.
        let saved = existing == nil && opener == nil && open.sessionID != nil
            ? AgentSessionLineage.load(session: sessionID, state: host.stateDirectory)
            : nil
        let authority: AgentDelegationStore.Record?
        do {
            authority = try await host.delegations.record(sessionID)
            if let authority, authority.projectID != project.id {
                throw ApelinError(.conflict, "The saved assignment belongs to another project.")
            }
            // 只有「当初确实带过结构化 brief、如今记录又丢了」才拒绝重开。
            // 仅用 prompt 派生的普通子会话从未受过约束，lineage 里虽然记着
            // opener，仍应按普通会话重开。是否带过 brief 取自内存条目或磁盘
            // lineage；旧记录没有该字段，解码为 false，因此升级前打开的普通
            // 子会话不会被锁在外面。
            let wasBriefed = existing?.hasDelegationBrief ?? saved?.hasDelegationBrief ?? false
            if opener == nil, (existing?.parentSessionID ?? saved?.parentSessionID) != nil,
               wasBriefed, authority == nil {
                throw ApelinError(.denied, "This delegated chat has no saved brief. Start a new structured assignment; it cannot reopen unrestricted.")
            }
        } catch { return request.fail(error) }
        if let existing {
            guard existing.project == project else {
                return request.fail(ApelinError(.conflict, "This chat belongs to another project. Start a new chat."))
            }
            if let record = await host.registry.record(existing.task.taskID), !record.state.isTerminal, !record.cancelRequested,
               let worker = await host.workers.existing(.agent, instance: sessionID),
               worker.agentTaskID == existing.task.taskID, !worker.channel.isClosed {
                // 已运行的会话也接纳应用恢复的展示名称，不重开任务。
                await host.registry.petHUDMetadata(existing.task.taskID, title: open.title ?? existing.title,
                                                   project: project.isTemporary ? nil : project.name)
                // Nothing to open: the conversation runs already, and what its
                // children reported meanwhile is offered to it now.
                await AgentReportRelay.shared.reopened(sessionID)
                return (.success(request.requestID, AgentOpenResponse(sessionID: sessionID, task: existing.task)), [])
            }
            if let stale = await host.registry.record(existing.task.taskID), !stale.state.isTerminal {
                await host.registry.interrupt(existing.task.taskID)
            }
            await host.workers.endAgent(session: sessionID, task: existing.task.taskID)
            // 退出回调可能排在新任务登记之后，先收掉旧命令和仍在等待批准的启动。
            await AgentSessionTable.shared.stopCommands(in: sessionID, task: existing.task.taskID)
            await host.toolHosts.closeAll(ownedBy: .worker(.agent, instance: sessionID))
        }
        if open.sessionID != nil {
            let metadataPath = DataFolder(home: host.home).sessions
                .appendingPathComponent(sessionID)
                .appendingPathComponent("session.json")
                .path
            if let metadata = try? AgentProjects.readManifest(metadataPath),
               metadata["project"]?["id"]?.stringValue != project.id
            {
                return request.fail(ApelinError(.conflict, "This chat belongs to another project. Start a new chat."))
            }
        }
        if opener != nil {
            guard await AgentSessionTable.shared.reserveChild(project: project.id, registry: host.registry) else {
                return request.fail(ApelinError(
                    .conflict,
                    "\(AgentConversations.maximumOpenChildren) conversations agents opened are already running in this project; stop one first"
                ))
            }
        }
        if let opener, let brief = open.delegationBrief {
            do {
                _ = try await host.delegations.register(child: sessionID, opener: opener.sessionID,
                                                        projectID: project.id, brief: brief)
                _ = try await host.assignments.register(child: sessionID, opener: opener.sessionID,
                                                       brief: brief, request: request.requestID)
            } catch {
                await AgentSessionTable.shared.releaseChild(project: project.id)
                return request.fail(ApelinError(.denied, error.localizedDescription))
            }
        }
        // A child opened with no brief is an ordinary conversation: the child
        // reservation above still applies, but there is no confined assignment
        // to register, so no release is owed here either.
        // Whether the worker is told the host restarted is the host's
        // decision (`AgentHostRun`), never the caller's.
        var resolved = await AgentHostRun.shared.forwarded(open, sessionID: sessionID, byApp: opener == nil)
        resolved.projectID = project.id
        resolved.projectName = project.name
        // The opener the worker and the report relay read is the host's, never
        // the caller's: one the app or the child wrote itself is dropped.
        resolved.openerSessionID = opener?.sessionID ?? authority?.opener ?? existing?.parentSessionID ?? saved?.parentSessionID
        resolved.delegationBrief = opener == nil ? authority?.plan.brief : open.delegationBrief
        // Spelled out, so the worker and the host read it the same way.
        let asksBeforeScreen = ScreenConsent.asks(open.asksBeforeScreen)
        resolved.asksBeforeScreen = asksBeforeScreen
        let allowsUnlock = ScreenConsent.allowsUnlock(open.allowsUnlock)
        resolved.allowsUnlock = allowsUnlock
        let continueOnNetworkFailure = open.continueOnNetworkFailure ?? existing?.continueOnNetworkFailure ?? false
        resolved.continueOnNetworkFailure = continueOnNetworkFailure
        let title = open.title ?? open.prompt.map { String($0.prefix(AgentConversationRules.maximumTitleLength)) }
        // Who opened this conversation is on disk before its worker starts:
        // its first turn is read from its first event, and the report that
        // turn makes goes back along a line that already exists.
        if let opener {
            AgentSessionLineage.save(
                AgentSessionLineage.Record(
                    parentSessionID: opener.sessionID,
                    depth: opener.depth + 1,
                    hasDelegationBrief: open.delegationBrief != nil,
                    initialModelGroupID: resolved.modelGroup?.id
                ),
                session: sessionID,
                state: host.stateDirectory
            )
        }
        let handle = await host.registry.create(kind: .agent, owner: .agent, ownerKey: sessionID)
        await host.registry.petHUDMetadata(handle.taskID, title: title ?? existing?.title,
                                           project: project.isTemporary ? nil : project.name)
        await host.notices.opened(session: sessionID, task: handle.taskID, headless: open.closeWhenFinished == true)
        // The host's own Confirm decisions (builds, installs, removals) read
        // the mode from the ledger, keyed by the worker's instance.
        await host.approvals.setMode(open.approvalMode, session: sessionID)
        // Registered before the worker is handed the open: the child's events
        // arrive while that call is under way, and the turn its opening prompt
        // starts has to be read from its first one.
        await AgentReportRelay.shared.registered(
            child: sessionID,
            opener: resolved.openerSessionID,
            task: handle.taskID,
            title: title ?? existing?.title,
            openedByOpener: opener != nil && open.prompt?.isEmpty == false
        )
        // 在会话对外可见前交接邮箱，旧任务的迟到停止不能撤销新任务的请求。
        await host.pluginRelay.register(sessionID: sessionID, taskID: handle.taskID.rawValue)
        if resolved.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
           let record = await host.registry.record(handle.taskID) {
            await host.pluginRelay.beginInput(sessionID: sessionID, taskID: handle.taskID.rawValue, through: record.lastSeq.rawValue)
        }
        // Authenticate early callbacks against the task before its worker starts.
        // A failed open leaves a terminal task, which cannot mutate authority.
        await AgentSessionTable.shared.add(
            AgentSessionTable.Entry(
                sessionID: sessionID,
                task: handle,
                project: project,
                mode: open.approvalMode,
                asksBeforeScreen: asksBeforeScreen,
                allowsUnlock: allowsUnlock,
                promptInjection: resolved.promptInjection,
                continueOnNetworkFailure: continueOnNetworkFailure,
                mcpServers: resolved.mcpServers,
                title: title ?? existing?.title,
                createdAt: Date(),
                parentSessionID: resolved.openerSessionID,
                initialModelGroupID: opener == nil ? (existing?.initialModelGroupID ?? saved?.initialModelGroupID) : resolved.modelGroup?.id,
                hasDelegationBrief: open.delegationBrief != nil || authority != nil,
                origin: opener == nil ? resolved.origin : nil,
                depth: opener.map { $0.depth + 1 } ?? existing?.depth ?? saved?.depth ?? (authority == nil ? 0 : 1)
            ),
            releasingReservation: opener != nil
        )
        do {
            var wire = try WireRequest(resolved)
            wire.requestID = request.requestID
            let worker = try await host.workers.openAgent(session: sessionID, task: handle.taskID)
            let (reply, _) = try await worker.call(wire, descriptors: [], taskID: handle.taskID)
            if case let .failure(error) = reply.result {
                throw error
            }
        } catch {
            let failure = (error as? ApelinError)
                ?? ApelinError(.unavailable, "The chat could not be started. Try again.")
            await host.workers.endAgent(session: sessionID, task: handle.taskID)
            await host.pluginRelay.ended(sessionID: sessionID, taskID: handle.taskID.rawValue)
            await host.registry.finish(handle.taskID, .failed, message: failure.description)
            // This is safe even if accounting fails: only an untouched opening
            // seed is removed, never an observed turn or a pending report.
            await AgentReportRelay.shared.abandoned(child: sessionID, task: handle.taskID)
            let failureReason = failure.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "The delegated worker could not be started (\(failure.code.rawValue))." : failure.message
            if let opener {
                // Registration is already durable. Keep its lineage and record
                // the failed start in the global account; otherwise it remains
                // working forever and can prevent the sealed group closing.
                // The worker may also have emitted events before a lost reply,
                // so removing its lineage would strand genuine pending reports.
                do {
                    if let member = try await host.assignments.assignment(child: sessionID, opener: opener.sessionID),
                       !member.state.isTerminal {
                        _ = try await host.assignments.fail(child: sessionID, opener: opener.sessionID,
                                                            reason: failureReason,
                                                            expectedRevision: member.revision)
                    }
                } catch {
                    NSLog("apelind-session: failed start could not be recorded in the assignment ledger: %@", error.localizedDescription)
                    return request.fail(ApelinError(.unavailable,
                        "\(failureReason) Its assignment could not be marked failed: \(error.localizedDescription). Inspect the team account before retrying."))
                }
                await AgentReportRelay.shared.accountChanged(opener.sessionID)
            }
            return request.fail(failure)
        }
        // the worker took the open's prompt as the conversation's message
        if open.prompt?.isEmpty == false {
            await AgentHostRun.shared.messageReached(sessionID)
        }
        if let opener, let prompt = open.prompt {
            await host.registry.append(
                opener.task.taskID,
                kind: AgentConversations.openedEventKind,
                payload: AgentConversationRules.openedEvent(
                    sessionID: sessionID,
                    task: handle,
                    title: open.title,
                    prompt: prompt,
                    project: project,
                    initialModelGroupID: resolved.modelGroup?.id
                )
            )
        }
        // The conversation runs again: what its own children reported while it
        // was away is offered now.
        await AgentReportRelay.shared.reopened(sessionID)
        return (.success(request.requestID, AgentOpenResponse(sessionID: sessionID, task: handle)), [])
    }

    /// The app's prompt goes as it is, minus any `fromSessionID`, and sets
    /// the session's mode and Ask Before Using the Screen first; an agent's
    /// is rewritten as a message from its session
    /// (`AgentConversationRules.childPrompt`) and changes neither.
    /// Either one its worker took has reached the session in this host's
    /// run (`AgentHostRun`).
    private static func prompt(_ request: HostRequest, host: SessionHost) async -> HostReply {
        let prompt: AgentPromptRequest
        var wire: WireRequest
        var fromAgent = false
        do {
            let asked = try request.decode(AgentPromptRequest.self)
            if let sender = try await callerSession(request, host: host) {
                fromAgent = true
                let target = await AgentSessionTable.shared.entry(asked.sessionID)
                prompt = try AgentConversationRules.childPrompt(
                    asked,
                    sender: sender,
                    target: target,
                    descriptorCount: request.descriptors.count
                )
                // Another project's conversation: under Confirm, the user's
                // approval of exactly this message, spent here.
                if let target, target.project != sender.project, sender.mode.asks {
                    let approved = await AgentApprovals.spend(entry: sender, registry: host.registry) {
                        AgentConversationRules.coversSend(prompt, target: target, asked: $0)
                    }
                    guard approved else {
                        throw ApelinError(
                            .denied,
                            "approval required: a message to a conversation of \(target.project.name) needs the user's approval of this call"
                        )
                    }
                }
            } else {
                prompt = AgentConversationRules.appPrompt(asked)
            }
            wire = try WireRequest(prompt)
            wire.requestID = request.requestID
        } catch {
            return request.fail(error)
        }
        let reply = await deliver(wire, descriptors: request.descriptors, to: prompt.sessionID, host: host, expectedTask: prompt.expectedTask) { task in
            guard let record = await host.registry.record(task), !record.state.isTerminal, !record.cancelRequested else {
                return false
            }
            if !prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || prompt.attachments?.isEmpty == false {
                await host.pluginRelay.beginInput(sessionID: prompt.sessionID, taskID: task.rawValue, through: record.lastSeq.rawValue)
            }
            // Applied before forwarding: the worker can start tools before its reply arrives.
            if let asks = prompt.asksBeforeScreen {
                await AgentSessionTable.shared.setAsksBeforeScreen(asks, session: prompt.sessionID)
            }
            if let unlock = prompt.allowsUnlock {
                await AgentSessionTable.shared.setAllowsUnlock(unlock, session: prompt.sessionID)
            }
            // The reader's instructions as the app has them now: a
            // conversation an agent opens from here inherits these, not the
            // ones this session opened with.
            if let injection = prompt.promptInjection {
                await AgentSessionTable.shared.setPromptInjection(injection, session: prompt.sessionID)
            }
            if let continueOnNetworkFailure = prompt.continueOnNetworkFailure {
                await AgentSessionTable.shared.setContinueOnNetworkFailure(continueOnNetworkFailure, session: prompt.sessionID)
            }
            if let mode = prompt.approvalMode {
                await host.approvals.setMode(mode, session: prompt.sessionID)
                await AgentSessionTable.shared.setMode(mode, session: prompt.sessionID)
            }
            return true
        }
        if case .success = reply.0.result {
            await AgentHostRun.shared.messageReached(prompt.sessionID)
            // The reader is here: what their children reported while they were
            // away goes out behind their own message.
            if !fromAgent {
                await AgentReportRelay.shared.readerInput(prompt.sessionID)
            }
        }
        return reply
    }

    /// An agent reads its own project's conversations, and another
    /// project's it may reach (`AgentConversationList.mayAttach`).
    private static func attach(_ request: HostRequest, host: SessionHost) async -> HostReply {
        do {
            if let caller = try await callerSession(request, host: host) {
                let attach = try request.decode(AgentAttachRequest.self)
                try await AgentConversationList.mayAttach(
                    attach.taskID,
                    caller: caller,
                    table: .shared,
                    registry: host.registry,
                    home: host.home
                )
            }
        } catch {
            return request.fail(error)
        }
        return await host.attach(request, AgentAttachRequest.self)
    }

    /// A fork's new session is a UUID no session has yet: the source's
    /// worker writes its folder, and refuses one that is there already.
    private static func fork(_ request: HostRequest, host: SessionHost) async -> HostReply {
        do {
            let fork = try request.decode(AgentForkRequest.self)
            guard UUID(uuidString: fork.newSessionID) != nil, fork.newSessionID != fork.sessionID else {
                throw ApelinError(.badRequest, "a fork's session ID must be a new UUID")
            }
            if await AgentSessionTable.shared.entry(fork.newSessionID) != nil {
                throw ApelinError(.conflict, "a session \(fork.newSessionID) is open already")
            }
        } catch {
            return request.fail(error)
        }
        return await forward(request, AgentForkRequest.self, host: host) { $0.sessionID }
    }

    /// Hands a session request to that session's running worker: from the
    /// app for any session; from an agent only for a session it opened.
    private static func forward<R: OperationRequest>(
        _ request: HostRequest,
        _: R.Type,
        host: SessionHost,
        sessionID: (R) -> String
    ) async -> HostReply {
        do {
            let (id, input) = try await reachable(request, R.self, host: host, sessionID: sessionID)
            if let close = input as? AgentCloseRequest {
                guard let task = await AgentSessionTable.shared.entry(id)?.task.taskID else {
                    return request.fail(ApelinError(.notFound, "会话已结束。"))
                }
                let by: AgentTurnStoppedBy = request.caller == .app ? .user : .opener
                let reply = await deliver(request.request, descriptors: request.descriptors, to: id, host: host, stopping: by, expectedTask: task)
                if case .success = reply.0.result {
                    guard await finishClose(id, task: task, deleted: close.deleted == true, host: host) else {
                        return request.fail(ApelinError(.conflict, "会话已更换或关闭被取消，请重试。"))
                    }
                }
                return reply
            }
            if let rewind = input as? AgentRewindRequest {
                // 旧客户端没有传任务号时，也把回执绑定到本次转发的任务。
                guard let task = await AgentSessionTable.shared.entry(id)?.task.taskID,
                      rewind.expectedTask == nil || rewind.expectedTask == task else {
                    return request.fail(ApelinError(.conflict, "会话已更换，请重新选择要回退的消息。"))
                }
                let reply = await deliver(request.request, descriptors: request.descriptors, to: id, host: host, expectedTask: task)
                if case .success = reply.0.result,
                   await AgentSessionTable.shared.stopCommands(in: id, task: task) == false {
                    return request.fail(ApelinError(.conflict, "会话已重新打开，请核对回退后的历史。"))
                }
                return reply
            }
            let expectedTask = (input as? AgentQueueRequest)?.expectedTask ?? (input as? AgentApproveRequest)?.expectedTask
            return await deliver(request.request, descriptors: request.descriptors, to: id, host: host, expectedTask: expectedTask)
        } catch {
            return request.fail(error)
        }
    }

    /// 返回已核准的会话和同一次解码的请求，停止与队列操作共用这次权限检查。
    private static func reachable<R: OperationRequest>(
        _ request: HostRequest,
        _: R.Type,
        host: SessionHost,
        sessionID: (R) -> String,
    ) async throws -> (String, R) {
        let input = try request.decode(R.self)
        let id = sessionID(input)
        if let caller = try await callerSession(request, host: host) {
            try await AgentConversationRules.mayStop(
                AgentSessionTable.shared.entry(id),
                caller: caller,
                sessionID: id,
            )
        }
        return (id, input)
    }

    /// How long a session's worker has to take a stop before the host ends
    /// it: taking one only flags the run, so a worker that has not answered
    /// by then is not serving its session any more.
    static let stopPatience = 10.0

    /// Stops a session's run, and the shell_run calls it was waiting on
    /// with it. A worker that does not take the stop is ended (#59): its
    /// task ends there, which the app reads as the turn's end, and the
    /// conversation opens again on its next message with what its
    /// transcript kept. Left running, it could be neither stopped nor
    /// continued.
    private static func abort(_ request: HostRequest, host: SessionHost) async -> HostReply {
        let id: String
        let abort: AgentAbortRequest
        do {
            (id, abort) = try await reachable(request, AgentAbortRequest.self, host: host) { $0.sessionID }
        } catch {
            return request.fail(error)
        }
        // 旧请求可能在同一会话已经重新打开后才到达。先核对任务，再取消插件和转发停止。
        guard let target = await AgentSessionTable.shared.entry(id),
              abort.expectedTask == nil || abort.expectedTask == target.task.taskID else {
            return request.fail(ApelinError(.notFound, "This chat is no longer running."))
        }
        let by: AgentTurnStoppedBy = request.caller == .app ? .user : .opener
        return await stopTurn(request.request, descriptors: request.descriptors, in: id,
                              task: target.task.taskID, by: by, host: host)
    }

    /// 仅接受宿主验证后的桌宠票据。直接建立单轮停止请求，不使用主应用的调用身份。
    static func stopFromPetHUD(sessionID: String, taskID: TaskID, host: SessionHost) async throws {
        let wire = try WireRequest(AgentAbortRequest(sessionID: sessionID, expectedTask: taskID))
        let reply = await stopTurn(wire, descriptors: [], in: sessionID, task: taskID, by: .user, host: host)
        if case let .failure(error) = reply.0.result { throw error }
    }

    private static func stopTurn(
        _ wire: WireRequest, descriptors: [OwnedDescriptor], in id: String,
        task: TaskID, by: AgentTurnStoppedBy, host: SessionHost
    ) async -> HostReply {
        await host.pluginRelay.cancel(sessionID: id, taskID: task.rawValue)
        let taken = await Patience.answer(within: stopPatience) {
            await deliver(wire, descriptors: descriptors, to: id, host: host, stopping: by, expectedTask: task)
        }
        guard let reply = taken else {
            NSLog("apelind-session: 会话 %@ 未及时接收停止请求，正在结束原进程", id)
            _ = await host.registry.append(task, kind: "turnStopAccepted", payload: nil)
            await AgentSessionTable.shared.stopCommands(in: id, task: task)
            await host.workers.endAgent(session: id, task: task)
            return (.success(wire.requestID, Acknowledged()), [])
        }
        if case let .failure(error) = reply.0.result {
            // No worker serves it: the run ended with the process that had it,
            // and the task it was recorded under is the only thing still
            // saying otherwise. The reply says so, so the row stops.
            if error.code == .notFound {
                _ = await AgentOpenTurns.shared.run(for: id) {
                    await endDetachedSession(id, task: task, host: host)
                }
            }
        } else {
            _ = await host.registry.append(task, kind: "turnStopAccepted", payload: nil)
            await AgentSessionTable.shared.stopCommands(in: id, task: task)
        }
        return reply
    }

    /// Sends to a live worker. Stop attribution is confirmed by its reply, not
    /// by the request being authorized or by an event arriving first.
    /// `prepare` runs once the session is known to be live and before the
    /// worker is handed the request: the worker can start a tool before its
    /// reply arrives, so what that tool reads has to be set first.
    private static func deliver(
        _ wire: WireRequest,
        descriptors: [OwnedDescriptor],
        to id: String,
        host: SessionHost,
        stopping: AgentTurnStoppedBy? = nil,
        expectedTask: TaskID? = nil,
        prepare: ((TaskID) async -> Bool)? = nil
    ) async -> HostReply {
        func failure(_ error: ApelinError) -> HostReply { (.failure(wire.requestID, error), []) }
        guard let entry = await AgentSessionTable.shared.entry(id),
              expectedTask == nil || expectedTask == entry.task.taskID,
              let worker = await host.workers.existing(.agent, instance: id),
              worker.agentTaskID == entry.task.taskID, !worker.channel.isClosed else {
            return failure(ApelinError(.notFound, "会话已结束。"))
        }
        if let prepare {
            // 会话设置按会话号存放。只在准备期间阻止重开，等待进程回复时不占用顺序。
            let prepared = await AgentOpenTurns.shared.run(for: id) {
                guard await AgentSessionTable.shared.entry(id)?.task.taskID == entry.task.taskID,
                      !worker.channel.isClosed else { return false }
                return await prepare(entry.task.taskID)
            }
            guard prepared == true else {
                if prepared == nil { return failure(ApelinError(.cancelled, "已取消发送消息。")) }
                return failure(ApelinError(.notFound, "会话已结束，请重新发送。"))
            }
        }
        let token: UUID?
        if let stopping {
            token = await AgentReportRelay.shared.stopped(session: id, by: stopping, expectedTask: entry.task.taskID)
        } else {
            token = nil
        }
        do {
            let reply = try await worker.call(wire, descriptors: descriptors)
            await AgentReportRelay.shared.resolveStop(token, accepted: (try? reply.0.result.get()) != nil)
            return reply
        } catch {
            await AgentReportRelay.shared.resolveStop(token, accepted: false)
            return failure((error as? ApelinError) ?? ApelinError(.unavailable, "暂时无法连接会话，请重试。"))
        }
    }

    /// 唯一桌宠监督器的内部入口；不经 Dispatcher，不把 HUD 伪装成主应用 caller。
    /// 完整绑定从当前内存投影重取，仍复用原账本及 worker 的一次性 gate。
    static func submitPetHUDApproval(_ binding: PetHUDApprovalBinding, approve: AgentApproveRequest,
                                     host: SessionHost) async throws {
        guard approve.sessionID == binding.sessionID, approve.approvalID == binding.approvalID,
              approve.ownerVerified == nil, approve.note == nil,
              let entry = await AgentSessionTable.shared.entry(binding.sessionID), entry.task.taskID == binding.taskID,
              await host.registry.petHUDApprovalBinding(taskID: binding.taskID, sessionID: binding.sessionID,
                                                        approvalID: binding.approvalID) == binding,
              let worker = await host.workers.existing(.agent, instance: binding.sessionID),
              worker.agentTaskID == binding.taskID, !worker.channel.isClosed
        else { throw ApelinError(.denied, "这张桌宠审批卡片已经失效，请返回原会话处理。") }
        let decision: PetHUDApprovalDecision
        var mask: UInt32 = 0
        if approve.decision == .deny { decision = .deny }
        else if let answer = approve.answer, let question = binding.question {
            guard answer.other == nil else { throw ApelinError(.denied, "其他回答须在原会话填写。") }
            for (index, option) in question.options.enumerated() where answer.selected.contains(option.label) {
                mask |= 1 << index
            }
            decision = .answer
        } else { decision = approve.scope == .session ? .allowSession : .allowOnce }
        guard let expected = binding.request(decision: decision, optionMask: mask),
              try JSONCoding.encode(expected) == JSONCoding.encode(approve) else {
            throw ApelinError(.denied, "桌宠回复与原审批的范围或问题选项不一致。")
        }
        let wire = try WireRequest(approve)
        let reply: HostReply = try await AgentApprovals.relay(approve, registry: host.registry,
            ledger: host.approvals, forward: {
                guard let current = await AgentSessionTable.shared.entry(binding.sessionID), current.task.taskID == binding.taskID,
                      await host.registry.petHUDApprovalBinding(taskID: binding.taskID, sessionID: binding.sessionID,
                                                                approvalID: binding.approvalID) == binding,
                      !worker.channel.isClosed else {
                    return (.failure(wire.requestID, ApelinError(.denied, "原审批已结束或会话已被替换。")), [])
                }
                do { return try await worker.call(wire, descriptors: []) }
                catch { return (.failure(wire.requestID, ApelinError(.unavailable, "原会话未确认接纳桌宠回复，不会自动重试。")), []) }
            }, accepted: { (try? $0.0.result.get()) != nil })
        _ = try reply.0.result.get()
    }

    /// The app's decision is recorded here before the worker hears it, so
    /// the host knows which approvals it gave when the agent cites one, and
    /// taken back when the worker does not take it (`AgentApprovals.relay`).
    ///
    /// An approval of a changed build or packaging description goes into the
    /// host's ledger (`recordApproval`), so the host's own check lets that
    /// digest through from then on; an approved package removal is allowed
    /// once (`allowRemoval`). What was asked is read from the session's own
    /// `approvalRequested` event in the registry, never from the request.
    private static func approve(_ request: HostRequest, host: SessionHost) async -> HostReply {
        let relay = { await forward(request, AgentApproveRequest.self, host: host) { $0.sessionID } }
        do {
            let approve = try request.decode(AgentApproveRequest.self)
            noteApprovalSource(request, approve, host: host)
            return try await AgentApprovals.relay(
                approve,
                registry: host.registry,
                ledger: host.approvals,
                forward: relay,
                accepted: { reply in (try? reply.0.result.get()) != nil }
            )
        } catch {
            return request.fail(error)
        }
    }

    /// 主应用改变默认权限后，同步当前会话及其派生会话；worker 收到请求前先更新 host 的授权账本。
    private static func updatePolicy(_ request: HostRequest, host: SessionHost) async -> HostReply {
        guard request.caller == .app else {
            return request.fail(ApelinError(.denied, "only Apelin can update a session's approval policy"))
        }
        let update: AgentUpdatePolicyRequest
        do { update = try request.decode(AgentUpdatePolicyRequest.self) }
        catch { return request.fail(error) }

        let reply = await applyPolicy(update, request: request, host: host)
        guard case .success = reply.0.result else { return reply }
        for childID in await AgentSessionTable.shared.descendantSessionIDs(of: update.sessionID) {
            let child = AgentUpdatePolicyRequest(
                sessionID: childID,
                approvalMode: update.approvalMode,
                asksBeforeScreen: update.asksBeforeScreen,
                allowsUnlock: update.allowsUnlock,
            )
            guard let wire = try? WireRequest(child) else { continue }
            let childRequest = HostRequest(request: wire, descriptors: [], caller: .app)
            _ = await applyPolicy(child, request: childRequest, host: host)
        }
        return reply
    }

    private static func applyPolicy(
        _ update: AgentUpdatePolicyRequest,
        request: HostRequest,
        host: SessionHost,
    ) async -> HostReply {
        await deliver(request.request, descriptors: request.descriptors, to: update.sessionID, host: host) { _ in
            if let asks = update.asksBeforeScreen {
                await AgentSessionTable.shared.setAsksBeforeScreen(asks, session: update.sessionID)
            }
            if let allows = update.allowsUnlock {
                await AgentSessionTable.shared.setAllowsUnlock(allows, session: update.sessionID)
            }
            if let mode = update.approvalMode {
                await host.approvals.setMode(mode, session: update.sessionID)
                await AgentSessionTable.shared.setMode(mode, session: update.sessionID)
            }
            return true
        }
    }

    /// 每次审批决定记一行来源，便于追查「问题被跳过」究竟由谁发出：
    /// 主应用、微信或桌宠绑定、控制台都走同一个入口，这里能分清。
    /// 不写正文，只写谁、哪个审批、什么决定、有没有附言或回答。
    private static func noteApprovalSource(_ request: HostRequest, _ approve: AgentApproveRequest, host: SessionHost) {
        let caller: String = switch request.caller {
        case .app: "app"
        case let .worker(role, instance): "worker:\(role):\(instance ?? "-")"
        }
        let decision = approve.decision == .approve
            ? "approve:\(approve.scope?.rawValue ?? "once")"
            : "deny"
        let hasNote = approve.note.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp) caller=\(caller) session=\(approve.sessionID) approval=\(approve.approvalID) "
            + "decision=\(decision) note=\(hasNote ? "yes" : "no") answer=\(approve.answer == nil ? "no" : "yes")\n"
        let journal = URL(fileURLWithPath: host.home)
            .appendingPathComponent("Documents/wiki.qaq.apelin/Journal/Agent-approvals.log")
        if !FileManager.default.fileExists(atPath: journal.path) {
            guard FileManager.default.createFile(
                atPath: journal.path,
                contents: Data(line.utf8),
                attributes: [.posixPermissions: 0o644],
            ) else { return }
            // 数据目录归 mobile，日志也要让它和代理都能读到。
            try? FileManager.default.setAttributes(
                [.ownerAccountID: 501, .groupOwnerAccountID: 501],
                ofItemAtPath: journal.path,
            )
            return
        }
        guard let handle = try? FileHandle(forWritingTo: journal) else { return }
        defer { try? handle.close() }
        try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }

    /// Only the session's own worker may run code, only in its project,
    /// under Confirm only with a preset the host recognises or an approval
    /// the app gave for a `shell_run` call of this session, and as root only
    /// in Full mode or with the app's approval of that root request.
    private static func runCode(_ request: HostRequest, host: SessionHost) async -> HostReply {
        await request.serve(AgentRunCodeRequest.self) { run in
            guard case let .worker(.agent, instance) = request.caller, instance == run.sessionID else {
                throw ApelinError(.denied, "only the agent session's own worker can call shell_run")
            }
            // Taken before the checks, so a Stop or Close that comes while
            // they run still ends the process once it spawns.
            let stopsSeen = AgentRunCode.stopCount(session: run.sessionID)
            guard let entry = await AgentSessionTable.shared.entry(run.sessionID),
                  request.workerTaskID == entry.task.taskID,
                  let record = await host.registry.record(entry.task.taskID), !record.state.isTerminal, !record.cancelRequested else {
                throw ApelinError(.notFound, "发起命令的会话任务已结束。")
            }
            let identity = try await AgentApprovals.authorize(
                run,
                entry: entry,
                registry: host.registry,
                ledger: host.approvals,
                installRoot: host.installRoot
            )
            return try await AgentRunCode.run(
                run,
                as: identity,
                project: entry.project,
                installRoot: host.installRoot,
                home: host.home,
                stopsSeen: stopsSeen
            )
        }
    }
}
