import ApelinCore
import ApelinProtocol
import CoreImage.CIFilterBuiltins
import UIKit

/// Settings ▸ Other ▸ ClawBot: both channels' connections and conversation settings.
/// The host polls sign-ins and saves each channel's settings as they change.
final class ChannelController: TableController {
    private enum Section: Hashable, CaseIterable {
        case weChat
        case qq
        case commands

        var kind: ChannelKind? {
            switch self {
            case .weChat: .weChatClawBot
            case .qq: .qqClawBot
            case .commands: nil
            }
        }
    }

    private enum Row: Hashable {
        case status
        case enabled
        case scan
        case code
        case signIn
        case manualSignIn
        case pair
        case qqUnpairedDMs
        case qqOpenID
        case signOut
        case project
        case approvalMode
        case commands
    }

    private struct RowID: Hashable {
        let section: Section
        let row: Row
    }

    private struct RowContent: Equatable {
        let id: RowID
        var row: Row { id.row }
        var kind: ChannelKind? { id.section.kind }
        let detail: String?
        /// The code a `scan` row draws; a new code makes the row redraw.
        let qr: String?
    }

    private lazy var dataSource = TableDataSource<Section, RowID, RowContent>(
        tableView: tableView,
        identifier: { $0.id }
    ) { [weak self] table, _, row in
        self?.cell(in: table, content: row)
    }

    private var states: [ChannelKind: ChannelState] = [:]
    private var changing: Set<ChannelKind> = []
    private var changeRevisions: [ChannelKind: Int] = [:]
    private var polls: [Task<Void, Never>] = []

    private func qrTitle(for kind: ChannelKind) -> String {
        kind == .qqClawBot ? String(localized: "QQ sign-in code") : String(localized: "WeChat sign-in code")
    }

    private func makeQRCell(for kind: ChannelKind, image: UIImage?) -> UITableViewCell {
        let qrView = UIImageView(image: image)
        qrView.contentMode = .scaleAspectFit
        qrView.translatesAutoresizingMaskIntoConstraints = false
        qrView.isAccessibilityElement = true
        qrView.accessibilityLabel = qrTitle(for: kind)
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        cell.contentView.addSubview(qrView)
        let margins = cell.contentView.layoutMarginsGuide
        // The code is drawn at a size that fits the page, whatever version
        // the code itself is: a phone scans 240 points across as well as it
        // scans a larger one, and a page that grew to 600 pushed the rows
        // it explains off the screen.
        let preferred = qrView.heightAnchor.constraint(equalToConstant: 240)
        preferred.priority = .defaultHigh
        NSLayoutConstraint.activate([
            qrView.centerXAnchor.constraint(equalTo: margins.centerXAnchor),
            qrView.topAnchor.constraint(equalTo: margins.topAnchor),
            qrView.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
            qrView.widthAnchor.constraint(equalTo: qrView.heightAnchor),
            qrView.heightAnchor.constraint(lessThanOrEqualToConstant: 240),
            qrView.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
            qrView.widthAnchor.constraint(lessThanOrEqualTo: margins.widthAnchor),
            preferred,
        ])
        return cell
    }

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "ClawBot")
        navigationItem.backButtonDisplayMode = .minimal
        dataSource.headerTitle = { section in
            switch section {
            case .weChat: String(localized: "WeChat ClawBot")
            case .qq: String(localized: "QQ ClawBot")
            case .commands: String(localized: "WeChat and QQ Commands")
            }
        }
        dataSource.footerTitle = { section in
            switch section {
            case .weChat:
                return String(localized: """
                A message from WeChat runs as a conversation in the project you choose, and what that turn writes is \
                answered in WeChat. An approval it needs reaches WeChat too; only a command as root is the exception, \
                and that one is approved here with your passcode.
                """)
            case .qq:
                return String(localized: "QQ supports private text messages and replies. Confirm requests that need approval in Apelin.")
            case .commands:
                return nil
            }
        }
        updateRows()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        dataSource.beginLoad()
        startPolling()
        // The page is where the channel is configured: what Settings ▸ Models
        // holds goes with it, so `/model` in WeChat lists the app's models,
        // and the app's own language goes with it too, so a reply reads the
        // way this page does.
        Task {
            await WeChatModelList.pushIfChanged()
            await ChannelLanguage.pushWeChatIfChanged()
        }
        Task {
            guard let status = try? await ApelinService.app.channelStatus(kind: .qqClawBot), status.kind == .qqClawBot else { return }
            _ = try? await ApelinService.app.channelConfigure(language: ChannelLanguage.current, kind: .qqClawBot)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopPolling()
    }

    // MARK: Reading the channel

    private func startPolling() {
        stopPolling()
        polls = Section.allCases.compactMap(\.kind).map { kind in
            Task { [weak self] in
                while !Task.isCancelled, self != nil {
                    await self?.load(kind)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
    }

    private func stopPolling() {
        for poll in polls { poll.cancel() }
        polls.removeAll()
    }

    private func load(_ kind: ChannelKind) async {
        guard !changing.contains(kind) else { return }
        let revision = changeRevisions[kind]
        guard let state = try? await ApelinService.app.channelStatus(kind: kind),
              !Task.isCancelled, changeRevisions[kind] == revision else { return }
        apply(state, for: kind)
    }

    private func apply(_ state: ChannelState, for kind: ChannelKind) {
        guard state.kind == kind, state != states[kind] else { return }
        states[kind] = state
        updateRows()
    }

    private func updateRows() {
        dataSource.update(Section.allCases.map { section in
            let state = section.kind.flatMap { states[$0] }
            let rows = section == .commands ? [.commands] : channelRows(state)
            return (section, rows.map { row in
                RowContent(id: RowID(section: section, row: row),
                           detail: detail(of: row, state: state), qr: row == .scan ? state?.qrContent : nil)
            })
        })
    }

    private func channelRows(_ state: ChannelState?) -> [Row] {
        guard let state else { return [.status] }
        var rows: [Row] = [.status]
        if state.qrContent != nil { rows.append(.scan) }
        if state.kind == .qqClawBot {
            if state.account != nil {
                if state.qqPairingCommand != nil { rows.append(.pair) }
                rows.append(.enabled)
                if state.qqOpenID != nil { rows.append(.qqOpenID) }
                rows.append(.signOut)
            } else if state.phase == .starting || state.phase == .waitingForScan {
                rows.append(.signOut)
            } else {
                rows.append(contentsOf: [.signIn, .manualSignIn])
            }
        } else {
            if state.phase == .needsCode { rows.append(.code) }
            rows.append(state.phase == .signedIn || state.phase == .failed ? .signOut : .signIn)
        }
        rows.append(.project)
        if state.kind == .qqClawBot { rows.append(.qqUnpairedDMs) }
        rows.append(.approvalMode)
        return rows
    }

    private func detail(of row: Row, state: ChannelState?) -> String? {
        guard let state else { return row == .status ? String(localized: "Connecting…") : nil }
        switch row {
        case .status:
            if state.qqPairingCommand != nil { return String(localized: "Waiting for QQ pairing") }
            if state.listening {
                return String(localized: "Connected")
            }
            if let message = state.message {
                return message
            }
            switch state.phase {
            case .off: return String(localized: "Disconnected")
            case .starting: return String(localized: "Starting…")
            case .waitingForScan, .scanned: return String(localized: "Waiting for a scan")
            case .needsCode: return String(localized: "Needs a number")
            case .signedIn: return String(localized: "Signed in")
            case .failed: return String(localized: "Sign-in failed")
            }
        case .enabled:
            return state.enabled ? String(localized: "On") : String(localized: "Off")
        case .scan:
            return state.account.map { String(localized: "Signed in as \($0)") }
        case .qqOpenID:
            return state.qqOpenID
        case .code, .signIn, .manualSignIn, .pair, .signOut, .commands:
            return nil
        case .qqUnpairedDMs:
            return unpairedDMTitle(state.qqAllowsUnpairedDMs == true)
        case .project:
            return state.projectName ?? String(localized: "General Chat")
        case .approvalMode:
            return AgentPermissions.title(for: state.approvalMode)
        }
    }

    private static var commandGuide: String {
        let shared = String(localized: "/help — Show help in WeChat and QQ.")
        let commands = String(localized: """
        /sessions — list conversations
        /use <number> — switch conversations; /use new starts one
        /current — show the current conversation
        /workspace — list projects; /workspace <number> selects a project
        /model — list models; /model <number> picks one
        /effort <lo|mid|hi> — set reasoning effort
        /send <path> — send a file from the conversation’s project
        """)
        let qq = String(localized: "QQ: These commands require a paired account. /sessions lists only that account’s QQ conversations. /send accepts project-relative files up to 3 MiB.")
        return shared + "\n\n" + commands + "\n\n" + qq
    }

    // MARK: Cells

    private func cell(in tableView: UITableView, content: RowContent) -> UITableViewCell {
        switch content.row {
        case .scan:
            guard let kind = content.kind else { return UITableViewCell() }
            return makeQRCell(for: kind, image: content.qr.flatMap(Self.qrImage))
        case .commands:
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            var configuration = UIListContentConfiguration.cell()
            configuration.text = Self.commandGuide
            configuration.textProperties.numberOfLines = 0
            cell.contentConfiguration = configuration
            cell.selectionStyle = .none
            return cell
        case .status, .enabled, .code, .project, .approvalMode, .signIn, .manualSignIn, .pair, .signOut, .qqUnpairedDMs,
             .qqOpenID:
            let cell = tableView.dequeueReusableCell(withIdentifier: "row")
                ?? UITableViewCell(style: .value1, reuseIdentifier: "row")
            var configuration = UIListContentConfiguration.valueCell()
            configuration.text = title(of: content.row)
            configuration.secondaryText = content.detail
            switch content.row {
            case .status, .enabled: configuration.leadingGlyph(.live)
            case .code, .qqOpenID: configuration.leadingGlyph(.code)
            case .project: configuration.leadingGlyph(.folder)
            case .approvalMode, .qqUnpairedDMs: configuration.leadingGlyph(.permissionMode)
            // 居中的登录动作和已有二维码维持原样。
            case .manualSignIn, .pair: configuration.leadingGlyph(.code)
            case .scan, .signIn, .signOut, .commands: break
            }
            if content.row == .signOut {
                configuration.textProperties.color = .systemRed
            }
            if content.row == .signIn || content.row == .signOut {
                configuration.textProperties.alignment = .center
            }
            cell.contentConfiguration = configuration
            cell.accessoryType = content.row == .signIn || content.row == .signOut ? .none : .disclosureIndicator
            cell.selectionStyle = .default
            return cell
        }
    }

    private func title(of row: Row) -> String {
        switch row {
        case .status: String(localized: "Status")
        case .enabled: String(localized: "Enabled")
        case .scan, .commands: ""
        case .code: String(localized: "Enter the number WeChat shows")
        case .signIn: String(localized: "Sign In")
        case .manualSignIn: String(localized: "Connect with AppID and AppSecret")
        case .pair: String(localized: "Pair QQ account")
        case .qqOpenID: String(localized: "QQ OpenID")
        case .qqUnpairedDMs: String(localized: "Skip Pairing")
        case .signOut: String(localized: "Sign Out")
        case .project: String(localized: "Project")
        case .approvalMode: String(localized: "Approval Mode")
        }
    }

    /// The code drawn as a QR code, sharp at any size: the filter's own
    /// output is a few pixels across.
    private static func qrImage(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        // One size whatever the code's version: a longer code is denser, not
        // wider, so the page keeps the rows that explain it and a phone still
        // scans it from the screen.
        let side: CGFloat = 600
        let scale = side / max(output.extent.width, output.extent.height)
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        // The white margin a scanner needs around the code.
        let margin = side * 0.08
        let canvas = CGRect(x: 0, y: 0, width: side + margin * 2, height: side + margin * 2)
        let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: canvas)
        let placed = scaled.transformed(by: CGAffineTransform(
            translationX: margin - scaled.extent.origin.x,
            y: margin - scaled.extent.origin.y
        ))
        guard let cgImage = CIContext().createCGImage(placed.composited(over: white), from: canvas) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    // MARK: What a row does

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let content = dataSource.value(at: indexPath), let kind = content.kind else { return }
        switch content.row {
        case .scan:
            // Tapping the code shows it as large as the screen allows: a
            // second phone scanning a 240-point code off this one is easier
            // the bigger it is drawn.
            if let qr = content.qr, let image = Self.qrImage(qr) {
                let page = QRCodeController(image: image, codeTitle: qrTitle(for: kind))
                present(UINavigationController(rootViewController: page), animated: true)
            }
        case .status, .commands:
            break
        case .enabled:
            guard let state = states[kind] else { return }
            let enabled = !state.enabled
            run(for: kind) { try await ApelinService.app.channelConfigure(enabled: enabled, kind: kind) }
        case .code:
            guard kind == .weChatClawBot else { return }
            askForNumber()
        case .signIn:
            run(for: kind) { try await ApelinService.app.channelSignIn(kind: kind) }
        case .manualSignIn:
            guard kind == .qqClawBot, !changing.contains(kind) else { return }
            askForQQCredentials()
        case .pair:
            if let command = states[kind]?.qqPairingCommand { showQQPairing(command) }
        case .signOut:
            run(for: kind) { try await ApelinService.app.channelSignOut(kind: kind) }
        case .qqOpenID:
            if let openID = states[kind]?.qqOpenID { showQQOpenID(openID) }
        case .qqUnpairedDMs:
            chooseUnpairedDMs(from: tableView.cellForRow(at: indexPath))
        case .project:
            chooseProject(for: kind, from: tableView.cellForRow(at: indexPath))
        case .approvalMode:
            chooseApprovalMode(for: kind, from: tableView.cellForRow(at: indexPath))
        }
    }

    /// Serialize changes to the same channel and invalidate any older status read.
    private func run(for kind: ChannelKind, _ change: @escaping @Sendable () async throws -> ChannelState) {
        guard changing.insert(kind).inserted else { return }
        changeRevisions[kind, default: 0] += 1
        Task { [weak self] in
            defer { self?.changing.remove(kind) }
            do {
                let state = try await change()
                self?.apply(state, for: kind)
            } catch {
                self?.show(error)
            }
        }
    }

    private func askForQQCredentials() {
        let alert = UIAlertController(title: title(of: .manualSignIn), message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "AppID"
            field.accessibilityLabel = "AppID"
            field.keyboardType = .default
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
        }
        alert.addTextField { field in
            // iOS gives a secure field the system keyboard and refuses every
            // third-party one to it, so the AppSecret is a plain field: the
            // reader's own keyboard works here, and what they type is visible
            // in this alert, which closes the moment they tap Connect.
            field.placeholder = "AppSecret"
            field.accessibilityLabel = "AppSecret"
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Connect"), style: .default) { [weak self, weak alert] _ in
            guard let fields = alert?.textFields, fields.count == 2,
                  let appID = fields[0].text, let secret = fields[1].text else { return }
            fields[1].text = nil
            self?.run(for: .qqClawBot) {
                try await ApelinService.app.channelSignInQQ(appID: appID, appSecret: secret)
            }
        })
        present(alert, animated: true)
    }

    /// The paired account's OpenID, read-only: a plugin that signs in to the
    /// bot with its own AppID and AppSecret fills this in, and there is no
    /// other place on the device to read it.
    private func showQQOpenID(_ openID: String) {
        let alert = UIAlertController(title: title(of: .qqOpenID), message: openID, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Copy"), style: .default) { _ in
            UIPasteboard.general.setItems([["public.utf8-plain-text": openID]], options: [
                .localOnly: true, .expirationDate: Date().addingTimeInterval(300),
            ])
        })
        alert.addAction(UIAlertAction(title: String(localized: "Done"), style: .cancel))
        present(alert, animated: true)
    }

    private func showQQPairing(_ command: String) {
        let instructions = String(localized: "Send this command to your bot in a private QQ chat. If it expires, reopen this prompt for the current command.")
        let alert = UIAlertController(title: title(of: .pair), message: instructions + "\n\n" + command, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Copy"), style: .default) { _ in
            UIPasteboard.general.setItems([["public.utf8-plain-text": command]], options: [
                .localOnly: true, .expirationDate: Date().addingTimeInterval(300),
            ])
        })
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        present(alert, animated: true)
    }

    private func askForNumber() {
        let alert = UIAlertController(
            title: String(localized: "Enter the number WeChat shows"),
            message: nil,
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.keyboardType = .numberPad
            field.accessibilityLabel = String(localized: "Number")
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Done"), style: .default) { [weak self, weak alert] _ in
            guard let code = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespaces), !code.isEmpty else {
                return
            }
            self?.run(for: .weChatClawBot) { try await ApelinService.app.channelVerifyCode(code) }
        })
        present(alert, animated: true)
    }

    private func unpairedDMTitle(_ allowed: Bool) -> String {
        allowed ? String(localized: "Allow") : String(localized: "Do Not Allow")
    }

    private func chooseUnpairedDMs(from cell: UITableViewCell?) {
        let sheet = UIAlertController(
            title: title(of: .qqUnpairedDMs),
            message: String(localized: "Allow lets unpaired users who can message the connected QQ bot start their own temporary chats. Do Not Allow restricts chat to the paired account. Scheduled task notifications are sent only to the paired account. To pair for notifications, choose Do Not Allow, then Pair QQ Account."),
            preferredStyle: .actionSheet
        )
        for allowed in [false, true] {
            sheet.addAction(UIAlertAction(title: unpairedDMTitle(allowed), style: .default) { [weak self] _ in
                self?.run(for: .qqClawBot) {
                    try await ApelinService.app.channelConfigure(kind: .qqClawBot, qqAllowsUnpairedDMs: allowed)
                }
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            let anchor: UIView = cell.map { $0 as UIView } ?? tableView
            popover.sourceView = anchor
            popover.sourceRect = anchor.bounds
        }
        present(sheet, animated: true)
    }

    private func chooseProject(for kind: ChannelKind, from cell: UITableViewCell?) {
        let sheet = UIAlertController(title: String(localized: "Project"), message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: String(localized: "General Chat"), style: .default) { [weak self] _ in
            self?.run(for: kind) { try await ApelinService.app.channelConfigure(clearsProject: true, kind: kind) }
        })
        for name in Self.projectNames() {
            sheet.addAction(UIAlertAction(title: name, style: .default) { [weak self] _ in
                self?.run(for: kind) { try await ApelinService.app.channelConfigure(projectName: name, kind: kind) }
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            let anchor: UIView = cell.map { $0 as UIView } ?? tableView
            popover.sourceView = anchor
            popover.sourceRect = anchor.bounds
        }
        present(sheet, animated: true)
    }

    private func chooseApprovalMode(for kind: ChannelKind, from cell: UITableViewCell?) {
        let sheet = UIAlertController(title: String(localized: "Approval Mode"),
                                      message: kind == .qqClawBot ? AgentPermissions.explanation : nil,
                                      preferredStyle: .actionSheet)
        for mode in [ApprovalMode.relaxed, .confirm, .full] {
            sheet.addAction(UIAlertAction(title: AgentPermissions.title(for: mode), style: .default) { [weak self] _ in
                self?.run(for: kind) { try await ApelinService.app.channelConfigure(approvalMode: mode, kind: kind) }
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            let anchor: UIView = cell.map { $0 as UIView } ?? tableView
            popover.sourceView = anchor
            popover.sourceRect = anchor.bounds
        }
        present(sheet, animated: true)
    }

    /// The projects on this device, by the folders `Projects/` holds: a
    /// name the host resolves the same way.
    private static func projectNames() -> [String] {
        let folder = DataFolder.app.projects
        let names = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey]
        )) ?? []
        return names.compactMap { url in
            let directory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard directory else { return nil }
            let name = url.lastPathComponent
            return ProjectName.validate(name) == nil ? name : nil
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func show(_ error: any Error) {
        let alert = UIAlertController(
            title: String(localized: "Could Not Connect"),
            message: (error as? ApelinError)?.message ?? String(describing: error),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Done"), style: .default))
        present(alert, animated: true)
    }
}

/// The sign-in code alone, as large as the screen allows and zoomable: what
/// a second phone photographs or scans when the page's own row is too small.
/// Nothing here signs anything in — the code is the host's, and this page
/// only draws it.
final class QRCodeController: UIViewController, UIScrollViewDelegate {
    private let image: UIImage
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()

    init(image: UIImage, codeTitle: String) {
        self.image = image
        super.init(nibName: nil, bundle: nil)
        title = codeTitle
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: String(localized: "Done"),
            primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) }
        )
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(image:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 4
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        view.addSubview(scrollView)
        imageView.image = image
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = title
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)
        let visible = scrollView.frameLayoutGuide
        let content = scrollView.contentLayoutGuide
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: content.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            imageView.widthAnchor.constraint(equalTo: visible.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: visible.heightAnchor),
        ])
    }

    @objc dynamic func viewForZooming(in _: UIScrollView) -> UIView? {
        imageView
    }
}

/// The app's models, as the WeChat channel hears them.
///
/// Settings ▸ Models is the app's own preference (`EnabledModels`), and the
/// channel lives in the session host, which cannot read it: the list is handed
/// over instead (`channelConfigure.enabledModels`), so `/model` in WeChat
/// offers a phone the models this device offers and nothing a provider merely
/// lists. Handed over when it changes and whenever the channel's own page is
/// opened; the host keeps it, so a launch does not have to.
@MainActor
enum WeChatModelList {
    /// What was last accepted by the host, so a page opening again sends
    /// nothing new.
    private static var pushed: [String: [String]]?

    static func pushIfChanged() async {
        let models = EnabledModels.selectedModelIDs()
        guard models != pushed else { return }
        do {
            _ = try await ApelinService.app.channelConfigure(enabledModels: models)
            pushed = models
        } catch {
            // The background service is not there yet: the next change or
            // page tries again.
        }
    }
}

/// The language Apelin's own interface is in (`Bundle.main`'s, which follows
/// the per-app language set in Settings ▸ Apelin). The channel lives in the
/// session host, and a daemon reads the *system's* locale — usually English —
/// so a WeChat reply would otherwise come back in a language the app never
/// shows. Handed over the same way the model list is: at launch, when the
/// channel's page opens, and when Settings ▸ Models changes.
@MainActor
enum ChannelLanguage {
    private static var pushed: String?

    /// The localization the app itself is running in: `zh-Hans`, `zh-Hant`,
    /// `en`, and the ten others the app ships.
    static var current: String {
        Bundle.main.preferredLocalizations.first ?? "en"
    }

    /// `retries` waits for the host to come up: at launch it may still be
    /// starting, and the phone's own language is the wrong fallback for an
    /// app the reader set to another one.
    static func pushWeChatIfChanged(retries: Int = 1) async {
        let language = current
        guard language != pushed else { return }
        for attempt in 0 ..< max(1, retries) {
            do {
                _ = try await ApelinService.app.channelConfigure(language: language)
                pushed = language
                return
            } catch {
                guard attempt + 1 < retries else { return }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }
}
