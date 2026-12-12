// 源自 Luros c440cad6527cf8c0ed8834ce7bc82dac0958c478；MIT 许可见 Licenses/LurosAndroid/LICENSE。
import ApelinCore
import ApelinProtocol
import UIKit
import UniformTypeIdentifiers

/// Full-screen standalone Android 15 simulator preview window with swipe-down
/// dismiss and a bottom floating blurred Logcat & guest shell capsule.
@MainActor
final class AndroidLocalPreviewController: UIViewController, UIDocumentPickerDelegate {
    private let projectName: String?
    private let initialArtifactID: String?
    private let autoBuildAndRun: Bool

    private var runtimeStatus: AndroidLocalRuntimeStatus?
    private var activeArtifactID: String?
    private var logLines: [String] = []
    private var logExpanded = false
    private var didStartInitialFlow = false
    private var importComponentID = "android-vm-qemu-ios"

    private let headerContainer = UIView()
    private let grabberView = UIView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let closeButton = UIButton(type: .system)

    private let bezelView = UIView()
    private let statusBadge = UILabel()
    private let detailLabel = UILabel()
    private let surfaceView = AndroidSurfaceViewportView()
    private let viewportLogView = UITextView()
    private let resumeBannerButton = UIButton(type: .system)
    private let setupStack = UIStackView()
    private var hasRenderedSurfaceFrame = false

    private let capsuleBlur = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
    private let capsuleDot = UIView()
    private let capsuleTitleLabel = UILabel()
    private let capsulePreviewLabel = UILabel()
    private let capsuleBackButton = UIButton(type: .system)
    private let capsuleHomeButton = UIButton(type: .system)
    private let capsulePowerButton = UIButton(type: .system)
    private let capsuleToggleButton = UIButton(type: .system)
    private let expandedPanel = UIView()
    private let capsuleRefreshButton = UIButton(type: .system)
    private let capsuleClearButton = UIButton(type: .system)
    private let logcatTextView = UITextView()
    private let commandField = UITextField()
    private let sendButton = UIButton(type: .system)

    private var capsuleHeightConstraint: NSLayoutConstraint?
    private var capsuleBottomConstraint: NSLayoutConstraint?
    private var expandedPanelBottomConstraint: NSLayoutConstraint?

    init(
        projectName: String? = nil,
        artifactID: String? = nil,
        autoBuildAndRun: Bool = false
    ) {
        self.projectName = projectName
        self.initialArtifactID = artifactID
        self.activeArtifactID = artifactID
        self.autoBuildAndRun = autoBuildAndRun
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        .lightContent
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0.06, alpha: 1)
        configureHeader()
        configureViewport()
        configureCapsule()
        registerKeyboardObservers()
        refreshRuntimeStatus()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        surfaceView.startDisplay()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        surfaceView.stopDisplay()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStartInitialFlow else { return }
        didStartInitialFlow = true
        if autoBuildAndRun, let projectName {
            runBuildThenLaunch(projectName: projectName)
        } else if let initialArtifactID {
            startAndInstall(artifactID: initialArtifactID)
        }
    }

    // MARK: - Layout

    private func configureHeader() {
        headerContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(headerContainer)

        grabberView.translatesAutoresizingMaskIntoConstraints = false
        grabberView.backgroundColor = UIColor.white.withAlphaComponent(0.35)
        grabberView.layer.cornerRadius = 2.5
        headerContainer.addSubview(grabberView)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = projectName ?? String(localized: "Android ARM64 VM")
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = .white

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.text = String(localized: "Checking runtime…")
        subtitleLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        subtitleLabel.textColor = UIColor.white.withAlphaComponent(0.65)

        let titleStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        titleStack.axis = .vertical
        titleStack.spacing = 2
        titleStack.translatesAutoresizingMaskIntoConstraints = false
        headerContainer.addSubview(titleStack)

        var closeCfg = UIButton.Configuration.filled()
        closeCfg.image = UIImage(systemName: "xmark")
        closeCfg.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 13, weight: .bold)
        closeCfg.baseBackgroundColor = UIColor.white.withAlphaComponent(0.14)
        closeCfg.baseForegroundColor = .white
        closeCfg.cornerStyle = .capsule
        closeButton.configuration = closeCfg
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.accessibilityLabel = String(localized: "Close Preview")
        closeButton.addAction(UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        }, for: .touchUpInside)
        headerContainer.addSubview(closeButton)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSwipeDown(_:)))
        headerContainer.addGestureRecognizer(pan)

        NSLayoutConstraint.activate([
            headerContainer.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            headerContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            grabberView.topAnchor.constraint(equalTo: headerContainer.topAnchor, constant: 6),
            grabberView.centerXAnchor.constraint(equalTo: headerContainer.centerXAnchor),
            grabberView.widthAnchor.constraint(equalToConstant: 40),
            grabberView.heightAnchor.constraint(equalToConstant: 5),

            titleStack.topAnchor.constraint(equalTo: grabberView.bottomAnchor, constant: 10),
            titleStack.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: 20),
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -12),
            titleStack.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: -10),

            closeButton.centerYAnchor.constraint(equalTo: titleStack.centerYAnchor),
            closeButton.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -16),
            closeButton.widthAnchor.constraint(equalToConstant: 34),
            closeButton.heightAnchor.constraint(equalToConstant: 34),
        ])
    }

    private func configureViewport() {
        bezelView.translatesAutoresizingMaskIntoConstraints = false
        bezelView.backgroundColor = UIColor(white: 0.11, alpha: 1)
        bezelView.layer.cornerRadius = 28
        bezelView.layer.cornerCurve = .continuous
        bezelView.layer.borderWidth = 1
        bezelView.layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
        view.addSubview(bezelView)

        statusBadge.translatesAutoresizingMaskIntoConstraints = false
        statusBadge.font = .systemFont(ofSize: 13, weight: .semibold)
        statusBadge.textColor = .white
        statusBadge.text = String(localized: "Android ARM64 VM (QEMU)")
        bezelView.addSubview(statusBadge)

        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = UIColor.white.withAlphaComponent(0.7)
        detailLabel.numberOfLines = 2
        bezelView.addSubview(detailLabel)

        var resumeCfg = UIButton.Configuration.filled()
        resumeCfg.title = String(localized: "Resume Android VM")
        resumeCfg.image = UIImage(systemName: "play.fill")
        resumeCfg.imagePadding = 6
        resumeCfg.baseBackgroundColor = .systemGreen
        resumeCfg.baseForegroundColor = .white
        resumeCfg.cornerStyle = .capsule
        resumeBannerButton.configuration = resumeCfg
        resumeBannerButton.translatesAutoresizingMaskIntoConstraints = false
        resumeBannerButton.isHidden = true
        resumeBannerButton.addAction(UIAction { [weak self] _ in
            self?.controlRuntime(action: .resumeAfterBuild)
        }, for: .touchUpInside)
        bezelView.addSubview(resumeBannerButton)

        let openSettingsBtn = UIButton(type: .system)
        var settingsCfg = UIButton.Configuration.filled()
        settingsCfg.title = String(localized: "Download Optional Runtime")
        settingsCfg.image = UIImage(systemName: "arrow.down.circle")
        settingsCfg.imagePadding = 6
        settingsCfg.cornerStyle = .capsule
        openSettingsBtn.configuration = settingsCfg
        openSettingsBtn.addAction(UIAction { [weak self] _ in
            let nav = UINavigationController(rootViewController: AndroidEnvironmentController())
            self?.present(nav, animated: true)
        }, for: .touchUpInside)

        let importBtn = UIButton(type: .system)
        var importCfg = UIButton.Configuration.tinted()
        importCfg.title = String(localized: "Import VM Engine or Image…")
        importCfg.image = UIImage(systemName: "doc.badge.plus")
        importCfg.imagePadding = 6
        importCfg.cornerStyle = .capsule
        importBtn.configuration = importCfg
        importBtn.addAction(UIAction { [weak self] _ in
            self?.promptImportComponentPicker()
        }, for: .touchUpInside)

        setupStack.axis = .vertical
        setupStack.spacing = 10
        setupStack.alignment = .center
        setupStack.translatesAutoresizingMaskIntoConstraints = false
        setupStack.addArrangedSubview(openSettingsBtn)
        setupStack.addArrangedSubview(importBtn)
        setupStack.isHidden = true
        bezelView.addSubview(setupStack)

        viewportLogView.translatesAutoresizingMaskIntoConstraints = false
        viewportLogView.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        viewportLogView.layer.cornerRadius = 16
        viewportLogView.isEditable = false
        viewportLogView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        viewportLogView.textColor = UIColor(white: 0.9, alpha: 1)
        viewportLogView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        viewportLogView.text = String(localized: "Live VNC (127.0.0.1:5900) + ADB (127.0.0.1:15555) console.\nTap Start or Run to boot the Android ARM64 virtual machine.")
        bezelView.addSubview(viewportLogView)

        surfaceView.translatesAutoresizingMaskIntoConstraints = false
        surfaceView.layer.cornerRadius = 18
        surfaceView.layer.cornerCurve = .continuous
        surfaceView.clipsToBounds = true
        surfaceView.isHidden = true
        surfaceView.onConnectionStateChanged = { [weak self] msg in
            self?.appendLog("[vnc] \(msg)")
        }
        surfaceView.onFrameRendered = { [weak self] w, h, fps in
            guard let self else { return }
            if !self.hasRenderedSurfaceFrame {
                self.hasRenderedSurfaceFrame = true
                self.surfaceView.isHidden = false
                self.viewportLogView.isHidden = true
            }
            if fps > 0 {
                let serial = self.runtimeStatus?.adbSerial ?? "127.0.0.1:15555"
                self.subtitleLabel.text = "\(serial) · \(w)x\(h) · \(String(format: "%.0f", fps)) FPS"
            }
        }
        bezelView.addSubview(surfaceView)

        NSLayoutConstraint.activate([
            bezelView.topAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: 4),
            bezelView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            bezelView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            bezelView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -82),

            statusBadge.topAnchor.constraint(equalTo: bezelView.topAnchor, constant: 16),
            statusBadge.leadingAnchor.constraint(equalTo: bezelView.leadingAnchor, constant: 16),
            statusBadge.trailingAnchor.constraint(equalTo: bezelView.trailingAnchor, constant: -16),

            detailLabel.topAnchor.constraint(equalTo: statusBadge.bottomAnchor, constant: 4),
            detailLabel.leadingAnchor.constraint(equalTo: bezelView.leadingAnchor, constant: 16),
            detailLabel.trailingAnchor.constraint(equalTo: bezelView.trailingAnchor, constant: -16),

            resumeBannerButton.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 10),
            resumeBannerButton.centerXAnchor.constraint(equalTo: bezelView.centerXAnchor),

            setupStack.centerXAnchor.constraint(equalTo: bezelView.centerXAnchor),
            setupStack.centerYAnchor.constraint(equalTo: bezelView.centerYAnchor),

            viewportLogView.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 54),
            viewportLogView.leadingAnchor.constraint(equalTo: bezelView.leadingAnchor, constant: 12),
            viewportLogView.trailingAnchor.constraint(equalTo: bezelView.trailingAnchor, constant: -12),
            viewportLogView.bottomAnchor.constraint(equalTo: bezelView.bottomAnchor, constant: -12),

            surfaceView.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 12),
            surfaceView.leadingAnchor.constraint(equalTo: bezelView.leadingAnchor, constant: 12),
            surfaceView.trailingAnchor.constraint(equalTo: bezelView.trailingAnchor, constant: -12),
            surfaceView.bottomAnchor.constraint(equalTo: bezelView.bottomAnchor, constant: -12),
        ])
    }

    private func configureCapsule() {
        capsuleBlur.translatesAutoresizingMaskIntoConstraints = false
        capsuleBlur.layer.cornerRadius = 24
        capsuleBlur.layer.cornerCurve = .continuous
        capsuleBlur.clipsToBounds = true
        capsuleBlur.layer.borderWidth = 1
        capsuleBlur.layer.borderColor = UIColor.white.withAlphaComponent(0.15).cgColor
        view.addSubview(capsuleBlur)

        let topBar = UIView()
        topBar.translatesAutoresizingMaskIntoConstraints = false
        capsuleBlur.contentView.addSubview(topBar)

        capsuleDot.translatesAutoresizingMaskIntoConstraints = false
        capsuleDot.layer.cornerRadius = 5
        capsuleDot.backgroundColor = .systemGray
        topBar.addSubview(capsuleDot)

        capsuleTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        capsuleTitleLabel.text = "Logcat"
        capsuleTitleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        capsuleTitleLabel.textColor = .white
        topBar.addSubview(capsuleTitleLabel)

        capsulePreviewLabel.translatesAutoresizingMaskIntoConstraints = false
        capsulePreviewLabel.text = String(localized: "Tap to expand Logcat & Shell")
        capsulePreviewLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        capsulePreviewLabel.textColor = UIColor.white.withAlphaComponent(0.65)
        capsulePreviewLabel.lineBreakMode = .byTruncatingTail
        topBar.addSubview(capsulePreviewLabel)

        capsuleBackButton.translatesAutoresizingMaskIntoConstraints = false
        capsuleBackButton.tintColor = .white
        capsuleBackButton.setImage(UIImage(systemName: "chevron.left"), for: .normal)
        capsuleBackButton.accessibilityLabel = String(localized: "Android Back")
        capsuleBackButton.addAction(UIAction { [weak self] _ in
            self?.surfaceView.sendKey(keysym: 0xFF1B)
        }, for: .touchUpInside)
        topBar.addSubview(capsuleBackButton)

        capsuleHomeButton.translatesAutoresizingMaskIntoConstraints = false
        capsuleHomeButton.tintColor = .white
        capsuleHomeButton.setImage(UIImage(systemName: "house"), for: .normal)
        capsuleHomeButton.accessibilityLabel = String(localized: "Android Home")
        capsuleHomeButton.addAction(UIAction { [weak self] _ in
            self?.surfaceView.sendKey(keysym: 0xFF50)
        }, for: .touchUpInside)
        topBar.addSubview(capsuleHomeButton)

        capsulePowerButton.translatesAutoresizingMaskIntoConstraints = false
        capsulePowerButton.tintColor = .white
        capsulePowerButton.setImage(UIImage(systemName: "play.fill"), for: .normal)
        capsulePowerButton.accessibilityLabel = String(localized: "Start Runtime")
        capsulePowerButton.addAction(UIAction { [weak self] _ in
            self?.toggleRuntimePower()
        }, for: .touchUpInside)
        topBar.addSubview(capsulePowerButton)

        capsuleToggleButton.translatesAutoresizingMaskIntoConstraints = false
        capsuleToggleButton.tintColor = .white
        capsuleToggleButton.setImage(UIImage(systemName: "chevron.up"), for: .normal)
        capsuleToggleButton.accessibilityLabel = String(localized: "Expand Logcat")
        capsuleToggleButton.addAction(UIAction { [weak self] _ in
            self?.toggleCapsuleExpanded()
        }, for: .touchUpInside)
        topBar.addSubview(capsuleToggleButton)

        let tap = UITapGestureRecognizer(target: self, action: #selector(onCapsuleHeaderTap))
        capsuleTitleLabel.isUserInteractionEnabled = true
        capsulePreviewLabel.isUserInteractionEnabled = true
        topBar.addGestureRecognizer(tap)

        expandedPanel.translatesAutoresizingMaskIntoConstraints = false
        expandedPanel.isHidden = true
        capsuleBlur.contentView.addSubview(expandedPanel)

        capsuleRefreshButton.translatesAutoresizingMaskIntoConstraints = false
        capsuleRefreshButton.tintColor = .white
        capsuleRefreshButton.setImage(UIImage(systemName: "arrow.clockwise"), for: .normal)
        capsuleRefreshButton.accessibilityLabel = String(localized: "Refresh Logcat")
        capsuleRefreshButton.addAction(UIAction { [weak self] _ in
            self?.fetchLogcatLines()
        }, for: .touchUpInside)
        expandedPanel.addSubview(capsuleRefreshButton)

        capsuleClearButton.translatesAutoresizingMaskIntoConstraints = false
        capsuleClearButton.tintColor = .white
        capsuleClearButton.setImage(UIImage(systemName: "trash"), for: .normal)
        capsuleClearButton.accessibilityLabel = String(localized: "Clear Logcat")
        capsuleClearButton.addAction(UIAction { [weak self] _ in
            self?.logLines.removeAll()
            self?.renderLogs()
        }, for: .touchUpInside)
        expandedPanel.addSubview(capsuleClearButton)

        logcatTextView.translatesAutoresizingMaskIntoConstraints = false
        logcatTextView.backgroundColor = UIColor.black.withAlphaComponent(0.4)
        logcatTextView.layer.cornerRadius = 12
        logcatTextView.isEditable = false
        logcatTextView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logcatTextView.textColor = .white
        logcatTextView.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        expandedPanel.addSubview(logcatTextView)

        commandField.translatesAutoresizingMaskIntoConstraints = false
        commandField.backgroundColor = UIColor.white.withAlphaComponent(0.1)
        commandField.layer.cornerRadius = 10
        commandField.textColor = .white
        commandField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        commandField.attributedPlaceholder = NSAttributedString(
            string: "getprop sys.boot_completed",
            attributes: [.foregroundColor: UIColor.white.withAlphaComponent(0.4)]
        )
        commandField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        commandField.leftViewMode = .always
        commandField.autocapitalizationType = .none
        commandField.autocorrectionType = .no
        expandedPanel.addSubview(commandField)

        sendButton.translatesAutoresizingMaskIntoConstraints = false
        sendButton.tintColor = .systemBlue
        sendButton.setImage(UIImage(systemName: "paperplane.fill"), for: .normal)
        sendButton.accessibilityLabel = String(localized: "Run Command")
        sendButton.addAction(UIAction { [weak self] _ in
            self?.executeShellInput()
        }, for: .touchUpInside)
        expandedPanel.addSubview(sendButton)

        let hConstraint = capsuleBlur.heightAnchor.constraint(equalToConstant: 54)
        let bConstraint = capsuleBlur.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12)
        let pBottomConstraint = expandedPanel.bottomAnchor.constraint(
            equalTo: capsuleBlur.contentView.bottomAnchor,
            constant: -12
        )
        capsuleHeightConstraint = hConstraint
        capsuleBottomConstraint = bConstraint
        expandedPanelBottomConstraint = pBottomConstraint

        NSLayoutConstraint.activate([
            capsuleBlur.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            capsuleBlur.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            bConstraint,
            hConstraint,

            topBar.topAnchor.constraint(equalTo: capsuleBlur.contentView.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: capsuleBlur.contentView.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: capsuleBlur.contentView.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 54),

            capsuleDot.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 16),
            capsuleDot.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            capsuleDot.widthAnchor.constraint(equalToConstant: 10),
            capsuleDot.heightAnchor.constraint(equalToConstant: 10),

            capsuleTitleLabel.leadingAnchor.constraint(equalTo: capsuleDot.trailingAnchor, constant: 10),
            capsuleTitleLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            capsulePreviewLabel.leadingAnchor.constraint(equalTo: capsuleTitleLabel.trailingAnchor, constant: 10),
            capsulePreviewLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            capsulePreviewLabel.trailingAnchor.constraint(lessThanOrEqualTo: capsuleBackButton.leadingAnchor, constant: -8),

            capsuleBackButton.trailingAnchor.constraint(equalTo: capsuleHomeButton.leadingAnchor, constant: -4),
            capsuleBackButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            capsuleBackButton.widthAnchor.constraint(equalToConstant: 32),
            capsuleBackButton.heightAnchor.constraint(equalToConstant: 36),

            capsuleHomeButton.trailingAnchor.constraint(equalTo: capsulePowerButton.leadingAnchor, constant: -4),
            capsuleHomeButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            capsuleHomeButton.widthAnchor.constraint(equalToConstant: 32),
            capsuleHomeButton.heightAnchor.constraint(equalToConstant: 36),

            capsulePowerButton.trailingAnchor.constraint(equalTo: capsuleToggleButton.leadingAnchor, constant: -6),
            capsulePowerButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            capsulePowerButton.widthAnchor.constraint(equalToConstant: 34),
            capsulePowerButton.heightAnchor.constraint(equalToConstant: 36),

            capsuleToggleButton.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -12),
            capsuleToggleButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            capsuleToggleButton.widthAnchor.constraint(equalToConstant: 36),
            capsuleToggleButton.heightAnchor.constraint(equalToConstant: 36),

            expandedPanel.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            expandedPanel.leadingAnchor.constraint(equalTo: capsuleBlur.contentView.leadingAnchor, constant: 12),
            expandedPanel.trailingAnchor.constraint(equalTo: capsuleBlur.contentView.trailingAnchor, constant: -12),

            capsuleRefreshButton.topAnchor.constraint(equalTo: expandedPanel.topAnchor),
            capsuleRefreshButton.leadingAnchor.constraint(equalTo: expandedPanel.leadingAnchor),
            capsuleRefreshButton.widthAnchor.constraint(equalToConstant: 34),
            capsuleRefreshButton.heightAnchor.constraint(equalToConstant: 30),

            capsuleClearButton.topAnchor.constraint(equalTo: expandedPanel.topAnchor),
            capsuleClearButton.leadingAnchor.constraint(equalTo: capsuleRefreshButton.trailingAnchor, constant: 8),
            capsuleClearButton.widthAnchor.constraint(equalToConstant: 34),
            capsuleClearButton.heightAnchor.constraint(equalToConstant: 30),

            logcatTextView.topAnchor.constraint(equalTo: capsuleRefreshButton.bottomAnchor, constant: 6),
            logcatTextView.leadingAnchor.constraint(equalTo: expandedPanel.leadingAnchor),
            logcatTextView.trailingAnchor.constraint(equalTo: expandedPanel.trailingAnchor),
            logcatTextView.bottomAnchor.constraint(equalTo: commandField.topAnchor, constant: -8),

            commandField.leadingAnchor.constraint(equalTo: expandedPanel.leadingAnchor),
            commandField.bottomAnchor.constraint(equalTo: expandedPanel.bottomAnchor),
            commandField.heightAnchor.constraint(equalToConstant: 36),

            sendButton.leadingAnchor.constraint(equalTo: commandField.trailingAnchor, constant: 8),
            sendButton.trailingAnchor.constraint(equalTo: expandedPanel.trailingAnchor),
            sendButton.centerYAnchor.constraint(equalTo: commandField.centerYAnchor),
            sendButton.widthAnchor.constraint(equalToConstant: 36),
            sendButton.heightAnchor.constraint(equalToConstant: 36),
        ])
    }

    // MARK: - Gestures & Animations

    @objc private func handleSwipeDown(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: view)
        let velocity = recognizer.velocity(in: view)
        switch recognizer.state {
        case .changed:
            if translation.y > 0 {
                view.transform = CGAffineTransform(translationX: 0, y: translation.y)
            }
        case .ended, .cancelled:
            if translation.y > 110 || velocity.y > 700 {
                dismiss(animated: true)
            } else {
                UIView.animate(withDuration: 0.25) {
                    self.view.transform = .identity
                }
            }
        default:
            break
        }
    }

    @objc private func onCapsuleHeaderTap() {
        toggleCapsuleExpanded()
    }

    private func toggleCapsuleExpanded() {
        logExpanded.toggle()
        let targetHeight: CGFloat = logExpanded ? min(360, view.bounds.height * 0.5) : 54
        capsuleHeightConstraint?.constant = targetHeight
        expandedPanelBottomConstraint?.isActive = logExpanded
        expandedPanel.isHidden = !logExpanded
        capsuleToggleButton.setImage(UIImage(systemName: logExpanded ? "chevron.down" : "chevron.up"), for: .normal)
        capsuleToggleButton.accessibilityLabel = logExpanded
            ? String(localized: "Collapse Logcat")
            : String(localized: "Expand Logcat")
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
            self.view.layoutIfNeeded()
        }
        if !logExpanded {
            commandField.resignFirstResponder()
        }
    }

    private func registerKeyboardObservers() {
        NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let endFrame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            else { return }
            let overlap = max(0, self.view.bounds.maxY - endFrame.minY - self.view.safeAreaInsets.bottom)
            self.capsuleBottomConstraint?.constant = -(12 + overlap)
            UIView.animate(withDuration: 0.25) { self.view.layoutIfNeeded() }
        }
    }

    // MARK: - Runtime Actions

    private func refreshRuntimeStatus() {
        Task { [weak self] in
            guard let self else { return }
            do {
                let status = try await ApelinService.app.androidLocalRuntimeStatus()
                self.apply(status)
            } catch {
                self.appendLog("[status] \(error.readableMessage)")
            }
        }
    }

    private func apply(_ status: AndroidLocalRuntimeStatus) {
        runtimeStatus = status
        let rssText = status.memoryRSSBytes.map {
            ByteCountFormatter.string(fromByteCount: $0, countStyle: .memory)
        } ?? "0 MB"

        switch status.state {
        case .notInstalled:
            statusBadge.text = String(localized: "Android VM Not Installed")
            subtitleLabel.text = String(localized: "Download QEMU Engine + LineageOS Image")
            capsuleDot.backgroundColor = .systemGray
            capsulePowerButton.setImage(UIImage(systemName: "play.fill"), for: .normal)
            capsulePowerButton.accessibilityLabel = String(localized: "Start Runtime")
            resumeBannerButton.isHidden = true
            setupStack.isHidden = false
            surfaceView.isHidden = true
            surfaceView.stopDisplay()
            hasRenderedSurfaceFrame = false
            viewportLogView.isHidden = true
        case .running:
            statusBadge.text = String(localized: "Android ARM64 VM · Running")
            subtitleLabel.text = "\(status.adbSerial ?? "127.0.0.1:\(status.adbPort)") · RSS \(rssText)"
            capsuleDot.backgroundColor = .systemGreen
            capsulePowerButton.setImage(UIImage(systemName: "stop.fill"), for: .normal)
            capsulePowerButton.accessibilityLabel = String(localized: "Stop Runtime")
            resumeBannerButton.isHidden = true
            setupStack.isHidden = true
            surfaceView.startDisplay()
            surfaceView.isHidden = !hasRenderedSurfaceFrame
            viewportLogView.isHidden = hasRenderedSurfaceFrame
        case .pausedForBuild:
            statusBadge.text = String(localized: "Paused for Gradle Build")
            subtitleLabel.text = String(localized: "RAM freed · Tap Resume to continue")
            capsuleDot.backgroundColor = .systemOrange
            capsulePowerButton.setImage(UIImage(systemName: "play.fill"), for: .normal)
            capsulePowerButton.accessibilityLabel = String(localized: "Resume Runtime")
            resumeBannerButton.isHidden = false
            setupStack.isHidden = true
            surfaceView.isHidden = true
            surfaceView.stopDisplay()
            hasRenderedSurfaceFrame = false
            viewportLogView.isHidden = false
        case .stopped, .starting:
            statusBadge.text = status.state == .starting
                ? String(localized: "Starting Android VM…")
                : String(localized: "Android VM · Stopped")
            subtitleLabel.text = status.statusDetail ?? "127.0.0.1:\(status.adbPort)"
            capsuleDot.backgroundColor = .systemYellow
            capsulePowerButton.setImage(UIImage(systemName: "play.fill"), for: .normal)
            capsulePowerButton.accessibilityLabel = String(localized: "Start Runtime")
            resumeBannerButton.isHidden = true
            setupStack.isHidden = true
            surfaceView.isHidden = true
            surfaceView.stopDisplay()
            hasRenderedSurfaceFrame = false
            viewportLogView.isHidden = false
        }

        let engineFlag = status.engineInstalled ? "OK" : "Missing"
        let rootFlag = status.rootfsInstalled ? "OK" : "Missing"
        detailLabel.text = "VM Engine: \(engineFlag) · System Image: \(rootFlag) · VNC :5900"
    }

    private func toggleRuntimePower() {
        let action: AndroidLocalRuntimeAction
        switch runtimeStatus?.state {
        case .running: action = .stop
        case .pausedForBuild: action = .resumeAfterBuild
        default: action = .start
        }
        controlRuntime(action: action)
    }

    private func controlRuntime(action: AndroidLocalRuntimeAction) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await ApelinService.app.androidLocalRuntimeControl(action: action)
                self.apply(res.status)
                if !res.output.isEmpty {
                    self.appendLog(res.output)
                }
            } catch {
                self.appendLog("[error] \(error.readableMessage)")
            }
        }
    }

    private func runBuildThenLaunch(projectName: String) {
        appendLog("[build] Building \(projectName) (Debug APK)…")
        Task { [weak self] in
            guard let self else { return }
            do {
                let id = try await DistributionProject.id(named: projectName)
                let handle = try await ApelinService.app.buildStart(
                    projectID: id,
                    configuration: .debug
                )
                var builtArtifact: BuildArtifact?
                var succeeded = false
                for try await event in ApelinService.app.events(of: handle) {
                    if event.kind == "log", let line = event.payload?["line"]?.stringValue {
                        self.appendLog(line)
                    } else if event.kind == "stage", let st = event.payload?["stage"]?.stringValue {
                        self.appendLog("▸ \(st)")
                    } else if event.kind == "artifact",
                              let payload = event.payload,
                              let decoded = try? JSONCoding.decode(BuildArtifact.self, from: JSONCoding.encode(payload))
                    {
                        builtArtifact = decoded
                    } else if event.kind == TaskEvent.stateKind {
                        succeeded = event.payload?["state"]?.stringValue == TaskState.succeeded.rawValue
                    }
                }
                guard succeeded, let builtArtifact else {
                    self.appendLog("[build] Build failed.")
                    return
                }
                self.activeArtifactID = builtArtifact.artifactID
                self.startAndInstall(artifactID: builtArtifact.artifactID)
            } catch {
                self.appendLog("[build] \(error.readableMessage)")
            }
        }
    }

    private func startAndInstall(artifactID: String) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let started = try await ApelinService.app.androidLocalRuntimeControl(action: .start)
                self.apply(started.status)
                if !started.output.isEmpty { self.appendLog(started.output) }

                self.appendLog("[adb] Checking guest Android boot state & installing APK…")
                let launched = try await ApelinService.app.androidLocalRuntimeControl(
                    action: .launchAPK,
                    artifactID: artifactID,
                    projectName: self.projectName
                )
                self.apply(launched.status)
                if !launched.output.isEmpty { self.appendLog(launched.output) }
                self.fetchLogcatLines()
            } catch {
                self.appendLog("[run] \(error.readableMessage)")
            }
        }
    }

    private func fetchLogcatLines() {
        Task { [weak self] in
            guard let self else { return }
            if let serial = self.runtimeStatus?.adbSerial,
               let res = try? await ApelinService.app.androidLogcat(serial: serial, lines: 120),
               !res.text.isEmpty
            {
                self.appendLog(res.text)
                return
            }
            for filename in ["serial.log", "runtime.log"] {
                let url = DataFolder.app.androidRuntime.appendingPathComponent(filename)
                if let raw = try? String(contentsOf: url, encoding: .utf8), !raw.isEmpty {
                    let tail = raw.split(separator: "\n", omittingEmptySubsequences: false).suffix(100).joined(separator: "\n")
                    if !tail.isEmpty {
                        self.logLines = tail.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                        self.renderLogs()
                        return
                    }
                }
            }
        }
    }

    private func executeShellInput() {
        let cmd = commandField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !cmd.isEmpty else { return }
        commandField.text = ""
        appendLog("$ \(cmd)")
        Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await ApelinService.app.androidLocalRuntimeControl(action: .exec, command: cmd)
                self.apply(res.status)
                if !res.output.isEmpty {
                    self.appendLog(res.output)
                }
                self.appendLog("[exit \(res.exitCode)]")
            } catch {
                self.appendLog("[exec error] \(error.readableMessage)")
            }
        }
    }

    private func appendLog(_ chunk: String) {
        let lines = chunk.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        logLines.append(contentsOf: lines)
        if logLines.count > 400 {
            logLines.removeFirst(logLines.count - 400)
        }
        renderLogs()
    }

    private func renderLogs() {
        let text = logLines.joined(separator: "\n")
        viewportLogView.text = text.isEmpty ? String(localized: "Waiting for runtime output…") : text
        logcatTextView.text = text
        capsulePreviewLabel.text = logLines.last(where: { !$0.isEmpty }) ?? String(localized: "Tap to expand Logcat & Shell")
        for tv in [viewportLogView, logcatTextView] where tv.contentSize.height > tv.bounds.height {
            let offset = CGPoint(x: 0, y: tv.contentSize.height - tv.bounds.height)
            tv.setContentOffset(offset, animated: false)
        }
    }

    // MARK: - Local Archive Import

    private func promptImportComponentPicker() {
        let sheet = UIAlertController(
            title: String(localized: "Import Archive For"),
            message: nil,
            preferredStyle: .actionSheet
        )
        let choices: [(String, String)] = [
            ("QEMU ARM64 VM Engine (iOS)", "android-vm-qemu-ios"),
            ("LineageOS Android ARM64 VM Image (.zip)", "android-vm-lineage-arm64"),
            ("Kernarium Linux 6.18 UML Engine (iOS 17+ Beta)", "android-vm-kernarium-ios17"),
            ("Kernarium LineageOS 24 Rootfs", "android-vm-kernarium-lineage24"),
        ]
        for (label, id) in choices {
            sheet.addAction(UIAlertAction(title: label, style: .default) { [weak self] _ in
                self?.presentDocumentPicker(componentID: id)
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        present(sheet, animated: true)
    }

    private func presentDocumentPicker(componentID: String) {
        importComponentID = componentID
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .archive, .gzip, .zip])
        picker.delegate = self
        present(picker, animated: true)
    }

    nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                try FileManager.default.createDirectory(at: DataFolder.app.androidRuntime, withIntermediateDirectories: true)
                let staged = DataFolder.app.androidRuntime.appendingPathComponent(".import-\(UUID().uuidString)-\(url.lastPathComponent)")
                try FileManager.default.copyItem(at: url, to: staged)
                let handle = try await ApelinService.app.androidLocalRuntimeImport(
                    componentID: self.importComponentID,
                    archivePath: staged.path
                )
                self.appendLog("[import] Importing \(url.lastPathComponent)…")
                for try await event in ApelinService.app.events(of: handle) {
                    if event.kind == "stage", let st = event.payload?["stage"]?.stringValue {
                        self.appendLog("▸ \(st)")
                    } else if event.kind == TaskEvent.stateKind {
                        self.appendLog("[import] \(event.payload?["state"]?.stringValue ?? "done")")
                    }
                }
                try? FileManager.default.removeItem(at: staged)
                self.refreshRuntimeStatus()
            } catch {
                self.appendLog("[import error] \(error.readableMessage)")
            }
        }
    }
}
