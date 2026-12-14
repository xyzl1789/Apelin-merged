import SnapKit
import UIKit

/// Liquid glass, the surface everything in this app sits on: thick rounded
/// glass over a live backdrop, refracting what lies behind it and catching the
/// light across the top (owner, 2026-11-06).
///
/// On iOS 26 it is `UIGlassEffect` itself. Before that there is no glass to
/// ask for, so it is drawn here in full by `GlassRenderer`: a Metal layer over
/// a `CABackdropLayer`, the private layer UIKit's own materials read, which
/// gives the page behind it live without a snapshot each frame. A surface with
/// no corner stays `systemChromeMaterial`, the panel edge it always was.
final class GlassSurfaceView: UIView {
    private let glassHost = GlassHost()
    private var effectView: UIVisualEffectView?
    private let opaqueFallback = UIView()
    private let radius: CGFloat
    private var transparencyObserver: NSObjectProtocol?

    init(cornerRadius: CGFloat = 0, material: UIBlurEffect.Style = .systemChromeMaterial) {
        radius = cornerRadius
        super.init(frame: .zero)

        opaqueFallback.isUserInteractionEnabled = false
        opaqueFallback.layer.cornerRadius = cornerRadius
        opaqueFallback.layer.cornerCurve = .continuous
        opaqueFallback.clipsToBounds = cornerRadius > 0
        opaqueFallback.isHidden = true
        addSubview(opaqueFallback)
        opaqueFallback.snp.makeConstraints { $0.edges.equalToSuperview() }

        if #available(iOS 26, *) {
            let effect = UIVisualEffectView()
            effect.effect = UIGlassEffect()
            effect.layer.cornerRadius = cornerRadius
            effect.layer.cornerCurve = .continuous
            effect.clipsToBounds = true
            addSubview(effect)
            effect.snp.makeConstraints { $0.edges.equalToSuperview() }
            effectView = effect
        } else if cornerRadius > 0 {
            glassHost.isUserInteractionEnabled = false
            glassHost.radius = cornerRadius
            glassHost.isHidden = true
            addSubview(glassHost)
            glassHost.snp.makeConstraints { $0.edges.equalToSuperview() }
            GlassRenderer.shared.prepare { [weak self] in
                self?.applyAccessibilityAppearance()
                self?.glassHost.setNeedsLayout()
            }
        } else {
            let effect = UIVisualEffectView()
            effect.effect = UIBlurEffect(style: material)
            addSubview(effect)
            effect.snp.makeConstraints { $0.edges.equalToSuperview() }
            effectView = effect
        }
        isUserInteractionEnabled = false
        transparencyObserver = NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.applyAccessibilityAppearance()
        }
        applyAccessibilityAppearance()
    }

    deinit {
        if let transparencyObserver { NotificationCenter.default.removeObserver(transparencyObserver) }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(cornerRadius:)")
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        applyAccessibilityAppearance()
    }

    @objc private dynamic func applyAccessibilityAppearance() {
        let reduced = UIAccessibility.isReduceTransparencyEnabled
        let highContrast = traitCollection.accessibilityContrast == .high
        opaqueFallback.isHidden = !reduced
        opaqueFallback.backgroundColor = radius > 0 ? .secondarySystemGroupedBackground : .systemBackground
        opaqueFallback.layer.borderWidth = reduced && (radius > 0 || highContrast) ? Hairline.length(for: self) : 0
        opaqueFallback.layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        effectView?.isHidden = reduced
        if radius > 0, effectView == nil {
            glassHost.isHidden = reduced || !GlassRenderer.shared.isReady
            glassHost.syncDisplayLink()
            glassHost.setNeedsLayout()
        }
    }
}

/// 背景和 Metal 表面属于同一视图；每个表面独享帧缓存，不在视图之间争用尺寸。
private final class GlassHost: UIView {
    @objc dynamic var radius: CGFloat = 0
    private var backdropLayer: CALayer?
    private let metalHost = MetalHost()
    private let renderCache = GlassRenderer.SurfaceCache()
    private var link: CADisplayLink?
    private var observers: [NSObjectProtocol] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        if let cls = NSClassFromString("CABackdropLayer") as? CALayer.Type {
            let backdrop = cls.init()
            backdrop.setValue("default", forKey: "groupName")
            layer.insertSublayer(backdrop, at: 0)
            backdropLayer = backdrop
        }
        metalHost.isUserInteractionEnabled = false
        addSubview(metalHost)
        metalHost.snp.makeConstraints { $0.edges.equalToSuperview() }
        observers = [
            NotificationCenter.default.addObserver(
                forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                self?.syncDisplayLink()
                self?.drawOnce()
            },
            NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                self?.stopDisplayLink()
            },
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                self?.syncDisplayLink()
                self?.setNeedsLayout()
            },
        ]
    }

    deinit {
        link?.invalidate()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncDisplayLink()
        setNeedsLayout()
    }

    @objc dynamic func syncDisplayLink() {
        let shouldPoll = window != nil && !isHidden
            && !UIAccessibility.isReduceTransparencyEnabled
            && !UIAccessibility.isReduceMotionEnabled
            && UIApplication.shared.applicationState != .background
        guard shouldPoll else {
            stopDisplayLink()
            return
        }
        if link == nil {
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.preferredFramesPerSecond = 30
            link.add(to: .main, forMode: .common)
            self.link = link
        }
    }

    @objc private dynamic func stopDisplayLink() {
        link?.invalidate()
        link = nil
    }

    @objc private dynamic var effectivelyVisible: Bool {
        guard window != nil, bounds.width > 0, bounds.height > 0 else { return false }
        var current: UIView? = self
        while let view = current {
            if view.isHidden || view.alpha <= 0.01 { return false }
            current = view.superview
        }
        return true
    }

    @objc private dynamic func tick() {
        drawOnce()
    }

    @objc private dynamic func drawOnce() {
        guard effectivelyVisible,
              !UIAccessibility.isReduceTransparencyEnabled,
              UIApplication.shared.applicationState != .background,
              let metal = metalHost.layer as? CAMetalLayer,
              GlassRenderer.shared.isReady,
              let backdrop = backdropLayer,
              let window
        else { return }
        GlassRenderer.shared.draw(
            GlassRenderer.Request(
                bounds: bounds, radius: radius, backdrop: backdrop,
                scale: window.traitCollection.displayScale,
                dark: traitCollection.userInterfaceStyle == .dark
            ),
            into: metal, cache: renderCache
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        backdropLayer?.frame = bounds
        guard let metal = metalHost.layer as? CAMetalLayer, let window else { return }
        let scale = window.traitCollection.displayScale
        metal.device = GlassRenderer.shared.device
        metal.isOpaque = false
        metal.contentsScale = scale
        metal.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        drawOnce()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        setNeedsLayout()
    }
}

private final class MetalHost: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
}

extension UITableViewCell {
    /// 侧栏各列表共用透明行和会话使用的选中外框。
    func useGlassSidebarRow() {
        automaticallyUpdatesBackgroundConfiguration = false
        backgroundColor = .clear
        backgroundConfiguration = .clear()
        contentView.backgroundColor = .clear
        contentView.isOpaque = false
        selectionStyle = .default
        guard selectedBackgroundView == nil else { return }
        selectedBackgroundView = SidebarSessionOutline()
    }
}
