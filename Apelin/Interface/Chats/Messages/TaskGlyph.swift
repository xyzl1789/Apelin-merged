import ApelinProtocol

/// 聊天尾行专用。符号也是暂停时的静态替身，不影响锁屏或灵动岛。
struct TaskGlyph: Hashable {
    enum Page: Hashable { case read, write, create, edit, list, grep, find, extract, inspect, log, diff, copy }
    enum Parcel: Hashable { case install, remove, list, publish, stash, importSDK }
    enum Branch: Hashable { case status, commit, start, list, fork, checkout, delete, rename, merge, abort, log, pull, push, squash, request, clone }
    enum Flow: Hashable { case stage, unstage, fetch, restore, compress, compile, decode, connect, disconnect, trace, references }
    enum Grid: Hashable { case parallel, templates, projects, add, catalog, tasks, check, plan }
    enum Chat: Hashable { case ask, reply, send, report, read, edit, comment, create, list, open, issue }
    enum Globe: Hashable { case search, fetch, remotes, reset }
    enum Mark: Hashable {
        case scan, steps, alert, tick, add, erase, save, pencil, cursor, signal, shutter, tap
        case pulse, stamp, lift, sync, expand, cancel, join, dots
        case layers, tree, book, delta, settings, function, tag, verify, blocks, shelf, pipeline, tools, index
        case test, bookmark, secure, discard, unpin, sweep, revoke, signature
    }
    enum Motion: Hashable {
        case gears, terminal, cycle, toggle, clock, sand, mind, dots, rest
        case page(Page), parcel(Parcel), branch(Branch), flow(Flow), grid(Grid), chat(Chat), globe(Globe), mark(Mark)
    }

    let symbol: String
    let motion: Motion

    init(_ symbol: String, _ motion: Motion) {
        self.symbol = symbol
        self.motion = motion
    }

    static func tool(_ name: String) -> Self {
        guard let tool = AgentToolName.canonical(name) else { return extensionTool(name) }
        switch tool {
        case .fileRead: return Self("doc.text", .page(.read))
        case .fileWrite: return Self("pencil.line", .page(.write))
        case .fileCreate: return Self("doc.badge.plus", .page(.create))
        case .fileEdit: return Self("pencil", .page(.edit))
        case .fileList: return Self("folder", .page(.list))
        case .fileGrep: return Self("magnifyingglass", .page(.grep))
        case .fileFind: return Self("folder.badge.questionmark", .page(.find))
        case .fileShow: return Self("photo.on.rectangle", .mark(.expand))
        case .fileExtract: return Self("archivebox", .page(.extract))
        case .shellRun: return Self("terminal", .terminal)
        case .sdkAnalyzeFramework: return Self("cube", .mark(.layers))
        case .sdkReadHeader: return Self("doc.plaintext", .page(.inspect))
        case .projectBuild: return Self("gearshape.2", .gears)
        case .packageInstall: return Self("shippingbox", .parcel(.install))
        case .packageRemove: return Self("shippingbox", .parcel(.remove))
        case .packageList: return Self("shippingbox", .parcel(.list))
        case .packagePublish: return Self("paperplane", .parcel(.publish))
        case .packageRelease: return Self("seal", .mark(.stamp))
        case .deviceRespring: return Self("arrow.clockwise", .cycle)
        case .packageConfirmLoaded: return Self("checkmark.seal", .mark(.tick))
        case .logRead: return Self("text.alignleft", .page(.log))
        case .crashList: return Self("list.bullet.rectangle", .mark(.steps))
        case .crashRead: return Self("exclamationmark.triangle", .mark(.scan))
        case .crashSymbolicate: return Self("waveform.path.ecg", .mark(.pulse))
        case .screenCapture: return Self("camera", .mark(.shutter))
        case .screenReadTree: return Self("iphone", .mark(.tree))
        case .screenInteract: return Self("hand.tap", .mark(.tap))
        case .memoryList: return Self("externaldrive", .mark(.blocks))
        case .memorySave: return Self("externaldrive", .mark(.save))
        case .memoryDelete: return Self("externaldrive", .mark(.erase))
        case .todoList: return Self("checklist", .grid(.tasks))
        case .todoWrite: return Self("checklist", .grid(.check))
        case .skillList: return Self("books.vertical", .mark(.shelf))
        case .skillRead: return Self("book", .mark(.book))
        case .skillSave: return Self("bookmark", .mark(.bookmark))
        case .skillRemove: return Self("bookmark.slash", .mark(.unpin))
        case .notificationSend: return Self("bell", .mark(.signal))
        case .questionAsk: return Self("questionmark.bubble", .chat(.ask))
        case .runMode: return Self("slider.horizontal.3", .toggle)
        case .webSearch: return Self("globe", .globe(.search))
        case .webFetch: return Self("globe", .globe(.fetch))
        case .feedbackSend: return Self("exclamationmark.bubble", .chat(.report))
        case .feedbackRead: return Self("text.bubble", .chat(.read))
        case .feedbackEdit: return Self("bubble.left", .chat(.edit))
        case .projectCheckDistribution: return Self("checkmark.shield", .mark(.verify))
        case .templateList: return Self("rectangle.grid.2x2", .grid(.templates))
        case .projectList: return Self("square.grid.2x2", .grid(.projects))
        case .projectCreate: return Self("plus.square.on.square", .grid(.add))
        case .projectRename: return Self("square.and.pencil", .mark(.pencil))
        case .projectDelete: return Self("trash", .mark(.discard))
        case .gitStatus: return Self("point.3.connected.trianglepath.dotted", .branch(.status))
        case .gitDiff: return Self("plus.forwardslash.minus", .page(.diff))
        case .gitStage: return Self("tray.and.arrow.down", .flow(.stage))
        case .gitUnstage: return Self("tray.and.arrow.up", .flow(.unstage))
        case .gitCommit: return Self("arrow.triangle.branch", .branch(.commit))
        case .gitInit: return Self("circle.dotted", .branch(.start))
        case .gitBranches: return Self("arrow.triangle.branch", .branch(.list))
        case .gitBranchCreate: return Self("arrow.triangle.branch", .branch(.fork))
        case .gitBranchCheckout: return Self("arrow.triangle.swap", .branch(.checkout))
        case .gitBranchDelete: return Self("trash", .branch(.delete))
        case .gitBranchRename: return Self("arrow.triangle.branch", .branch(.rename))
        case .gitMerge: return Self("arrow.triangle.merge", .branch(.merge))
        case .gitMergeAbort: return Self("arrow.uturn.backward", .branch(.abort))
        case .gitLog: return Self("clock.arrow.circlepath", .branch(.log))
        case .gitCommitDetail: return Self("doc.text.magnifyingglass", .mark(.delta))
        case .gitFetch: return Self("icloud.and.arrow.down", .flow(.fetch))
        case .gitPull: return Self("arrow.down", .branch(.pull))
        case .gitPush: return Self("arrow.up", .branch(.push))
        case .gitClone: return Self("square.on.square", .page(.copy))
        case .gitSquash: return Self("rectangle.compress.vertical", .branch(.squash))
        case .gitTag: return Self("tag", .mark(.tag))
        case .gitStash: return Self("archivebox", .parcel(.stash))
        case .gitRestore: return Self("arrow.uturn.backward", .flow(.restore))
        case .gitClean: return Self("trash.slash", .mark(.sweep))
        case .gitRemoteList: return Self("network", .globe(.remotes))
        case .gitRemoteSet: return Self("link", .flow(.connect))
        case .gitRemoteRemove: return Self("link", .flow(.disconnect))
        case .gitIssue: return Self("circle.circle", .mark(.alert))
        case .gitWorkflows: return Self("gearshape", .mark(.pipeline))
        case .gitForkRepository: return Self("arrow.triangle.pull", .branch(.clone))
        case .gitCommentIssue: return Self("text.bubble", .chat(.comment))
        case .gitPullRequest: return Self("arrow.triangle.pull", .branch(.request))
        case .gitResetToRemote: return Self("arrow.counterclockwise.icloud", .globe(.reset))
        case .gitReadSettings: return Self("gearshape", .mark(.settings))
        case .gitSetAuthor: return Self("person.crop.circle", .mark(.signature))
        case .gitSaveCredential: return Self("key", .mark(.secure))
        case .gitRemoveCredential: return Self("key", .mark(.revoke))
        case .gitCreateRepository: return Self("tray.2", .mark(.add))
        case .gitCreateIssue: return Self("plus.bubble", .chat(.issue))
        case .conversationCreate: return Self("bubble.left.and.bubble.right", .chat(.create))
        case .conversationSend: return Self("bubble.left", .chat(.send))
        case .conversationList: return Self("bubble.left.and.bubble.right", .chat(.list))
        case .conversationRead: return Self("ellipsis.bubble", .chat(.open))
        case .conversationStop: return Self("stop.circle", .mark(.cancel))
        case .conversationPlan: return Self("list.number", .grid(.plan))
        case .conversationCompact: return Self("arrow.down.right.and.arrow.up.left", .flow(.compress))
        case .toolchainList: return Self("wrench.and.screwdriver", .mark(.tools))
        case .sdkList: return Self("square.stack.3d.up", .grid(.catalog))
        case .toolchainSetup: return Self("hammer", .mark(.join))
        case .sdkImport: return Self("cube.box", .parcel(.importSDK))
        case .toolchainSelfTest: return Self("stethoscope", .mark(.test))
        case .projectSetEnvironment: return Self("switch.2", .mark(.sync))
        }
    }

    private static func extensionTool(_ name: String) -> Self {
        switch name {
        case "analyze_functions": return Self("function", .mark(.function))
        case "analyze_cfg": return Self("flowchart", .flow(.trace))
        case "analyze_references": return Self("link", .flow(.references))
        case "decompile_function": return Self("chevron.left.forwardslash.chevron.right", .mark(.cursor))
        case "dump_objc_headers": return Self("doc.on.doc", .mark(.lift))
        case "assemble": return Self("cpu", .flow(.compile))
        case "disassemble": return Self("cpu", .flow(.decode))
        case "symbols": return Self("number", .mark(.index))
        default: return Self("puzzlepiece", .mark(.dots))
        }
    }
}
