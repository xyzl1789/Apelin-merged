import ApelinProtocol

/// 聊天尾行专用。这里不用 ToolSymbol 的分组，不能连带改变锁屏或灵动岛。
struct TaskGlyph: Equatable, Hashable {
    enum Motion: Int, CaseIterable {
        case scan, write, flip, pop, bounce, swing, turn, upload, download, tap, seek, breathe, fold, unfold, shake, orbit, nod, merge, split, type, blink, roll, trace, dots
    }
    enum Accent: CaseIterable {
        case rise, dip, forward, back, arch, hook, zig, knock, skip, slide, loop, echo
    }

    let symbol: String
    let motion: Motion
    let accent: Accent?
    let variation: UInt32

    init(_ symbol: String, _ motion: Motion, _ accent: Accent? = nil, variation: UInt32 = 0) {
        self.symbol = symbol
        self.motion = motion
        self.accent = accent
        self.variation = variation
    }

    static func tool(_ name: String) -> Self {
        guard let tool = AgentToolName.canonical(name) else { return extensionTool(name) }
        // 主动作表现工具用途，辅轨区分同类工具。新增工具不得落入默认分支。
        switch tool {
        case .fileRead: return Self("doc.text", .flip, .forward)
        case .fileWrite: return Self("pencil.line", .write, .slide)
        case .fileCreate: return Self("doc.badge.plus", .unfold, .rise)
        case .fileEdit: return Self("pencil", .write, .zig)
        case .fileList: return Self("folder", .unfold, .arch)
        case .fileGrep: return Self("magnifyingglass", .scan, .loop)
        case .fileFind: return Self("folder.badge.questionmark", .seek, .hook)
        case .fileShow: return Self("photo.on.rectangle", .flip, .rise)
        case .fileExtract: return Self("archivebox", .unfold, .skip)
        case .shellRun: return Self("terminal", .type, .forward)
        case .sdkAnalyzeFramework: return Self("cube", .flip, .loop)
        case .sdkReadHeader: return Self("doc.plaintext", .scan, .rise)
        case .projectBuild: return Self("gearshape.2", .turn, .knock)
        case .packageInstall: return Self("shippingbox", .fold, .dip)
        case .packageRemove: return Self("shippingbox", .upload, .back)
        case .packageList: return Self("shippingbox", .seek, .dip)
        case .packagePublish: return Self("paperplane", .upload, .forward)
        case .packageRelease: return Self("seal", .pop, .rise)
        case .deviceRespring: return Self("arrow.clockwise", .turn, .loop)
        case .packageConfirmLoaded: return Self("checkmark.seal", .tap, .rise)
        case .logRead: return Self("text.alignleft", .scan, .dip)
        case .crashList: return Self("list.bullet.rectangle", .shake, .dip)
        case .crashRead: return Self("exclamationmark.triangle", .seek, .knock)
        case .crashSymbolicate: return Self("waveform.path.ecg", .trace, .zig)
        case .screenCapture: return Self("camera", .blink, .knock)
        case .screenReadTree: return Self("iphone", .scan, .hook)
        case .screenInteract: return Self("hand.tap", .tap, .knock)
        case .memoryList: return Self("externaldrive", .seek, .arch)
        case .memorySave: return Self("externaldrive", .download, .dip)
        case .memoryDelete: return Self("externaldrive", .shake, .back)
        case .todoList: return Self("checklist", .scan, .knock)
        case .todoWrite: return Self("checklist", .write, .hook)
        case .skillList: return Self("books.vertical", .seek, .slide)
        case .skillRead: return Self("book", .flip, .back)
        case .skillSave: return Self("bookmark", .download, .hook)
        case .skillRemove: return Self("bookmark.slash", .swing, .back)
        case .notificationSend: return Self("bell", .swing, .echo)
        case .questionAsk: return Self("questionmark.bubble", .bounce, .hook)
        case .runMode: return Self("slider.horizontal.3", .tap, .slide)
        case .webSearch: return Self("globe", .orbit, .arch)
        case .webFetch: return Self("globe", .download, .loop)
        case .feedbackSend: return Self("exclamationmark.bubble", .upload, .echo)
        case .feedbackRead: return Self("text.bubble", .scan, .slide)
        case .feedbackEdit: return Self("bubble.left", .write, .back)
        case .projectCheckDistribution: return Self("checkmark.shield", .nod, .dip)
        case .templateList: return Self("rectangle.grid.2x2", .flip, .slide)
        case .projectList: return Self("square.grid.2x2", .seek, .zig)
        case .projectCreate: return Self("plus.square.on.square", .pop, .skip)
        case .projectRename: return Self("square.and.pencil", .write, .knock)
        case .projectDelete: return Self("trash", .fold, .knock)
        case .gitStatus: return Self("point.3.connected.trianglepath.dotted", .breathe, .loop)
        case .gitDiff: return Self("plus.forwardslash.minus", .split, .zig)
        case .gitStage: return Self("tray.and.arrow.down", .download, .knock)
        case .gitUnstage: return Self("tray.and.arrow.up", .upload, .knock)
        case .gitCommit: return Self("arrow.triangle.branch", .merge, .knock)
        case .gitInit: return Self("circle.dotted", .pop, .loop)
        case .gitBranches: return Self("arrow.triangle.branch", .swing, .arch)
        case .gitBranchCreate: return Self("arrow.triangle.branch", .split, .rise)
        case .gitBranchCheckout: return Self("arrow.triangle.swap", .roll, .slide)
        case .gitBranchDelete: return Self("trash", .shake, .knock)
        case .gitBranchRename: return Self("arrow.triangle.branch", .write, .arch)
        case .gitMerge: return Self("arrow.triangle.merge", .merge, .hook)
        case .gitMergeAbort: return Self("arrow.uturn.backward", .shake, .hook)
        case .gitLog: return Self("clock.arrow.circlepath", .roll, .loop)
        case .gitCommitDetail: return Self("doc.text.magnifyingglass", .seek, .forward)
        case .gitFetch: return Self("icloud.and.arrow.down", .download, .arch)
        case .gitPull: return Self("arrow.down", .download, .slide)
        case .gitPush: return Self("arrow.up", .upload, .slide)
        case .gitClone: return Self("square.on.square", .split, .forward)
        case .gitSquash: return Self("rectangle.compress.vertical", .fold, .echo)
        case .gitTag: return Self("tag", .swing, .forward)
        case .gitStash: return Self("archivebox", .download, .back)
        case .gitRestore: return Self("arrow.uturn.backward", .roll, .back)
        case .gitClean: return Self("trash.slash", .scan, .back)
        case .gitRemoteList: return Self("network", .orbit, .echo)
        case .gitRemoteSet: return Self("link", .merge, .forward)
        case .gitRemoteRemove: return Self("link", .split, .back)
        case .gitIssue: return Self("circle.circle", .breathe, .rise)
        case .gitWorkflows: return Self("gearshape", .turn, .rise)
        case .gitForkRepository: return Self("arrow.triangle.pull", .split, .hook)
        case .gitCommentIssue: return Self("text.bubble", .type, .echo)
        case .gitPullRequest: return Self("arrow.triangle.pull", .merge, .arch)
        case .gitResetToRemote: return Self("arrow.counterclockwise.icloud", .roll, .echo)
        case .gitReadSettings: return Self("gearshape", .seek, .loop)
        case .gitSetAuthor: return Self("person.crop.circle", .write, .rise)
        case .gitSaveCredential: return Self("key", .roll, .knock)
        case .gitRemoveCredential: return Self("key", .shake, .rise)
        case .gitCreateRepository: return Self("tray.2", .unfold, .dip)
        case .gitCreateIssue: return Self("plus.bubble", .pop, .echo)
        case .conversationCreate: return Self("bubble.left.and.bubble.right", .unfold, .forward)
        case .conversationSend: return Self("bubble.left", .upload, .arch)
        case .conversationList: return Self("bubble.left.and.bubble.right", .seek, .echo)
        case .conversationRead: return Self("ellipsis.bubble", .scan, .echo)
        case .conversationStop: return Self("stop.circle", .tap, .dip)
        case .conversationPlan: return Self("list.number", .trace, .dip)
        case .conversationCompact: return Self("arrow.down.right.and.arrow.up.left", .merge, .dip)
        case .toolchainList: return Self("wrench.and.screwdriver", .swing, .rise)
        case .sdkList: return Self("square.stack.3d.up", .unfold, .echo)
        case .toolchainSetup: return Self("hammer", .swing, .knock)
        case .sdkImport: return Self("cube.box", .download, .forward)
        case .toolchainSelfTest: return Self("stethoscope", .breathe, .echo)
        case .projectSetEnvironment: return Self("switch.2", .flip, .knock)
        }
    }

    private static func extensionTool(_ name: String) -> Self {
        switch name {
        case "analyze_functions": return Self("function", .seek, .rise)
        case "analyze_cfg": return Self("flowchart", .trace, .hook)
        case "analyze_references": return Self("link", .orbit, .zig)
        case "decompile_function": return Self("chevron.left.forwardslash.chevron.right", .unfold, .back)
        case "dump_objc_headers": return Self("doc.on.doc", .download, .echo)
        case "assemble": return Self("cpu", .merge, .loop)
        case "disassemble": return Self("cpu", .split, .loop)
        case "symbols": return Self("number", .scan, .zig)
        default:
            // 动态注册的名称只决定图形、轨迹和节奏；不读取调用参数。
            let seed = name.utf8.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }
            let icons = ["puzzlepiece", "bolt", "diamond", "hexagon", "cube", "sparkle", "circle.grid.2x2", "command"]
            let moves: [Motion] = [.orbit, .flip, .seek, .trace, .split, .roll, .bounce, .unfold]
            let accents = Accent.allCases
            return Self(icons[Int(seed & 7)], moves[Int((seed >> 3) & 7)], accents[Int(seed >> 16) % accents.count], variation: seed)
        }
    }
}
