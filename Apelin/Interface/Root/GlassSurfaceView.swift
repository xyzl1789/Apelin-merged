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
    /// 侧栏的一行做成抽屉玻璃的一块，而不是白色卡片：行本身不带底色，
    /// 壁纸从列表里透出来，选中的行戴上 `SidebarFocusGlow` 的光环。
    func useGlassSidebarRow() {
        backgroundColor = .clear
        backgroundConfiguration = .clear()
        selectionStyle = .default
        guard selectedBackgroundView == nil else { return }
        selectedBackgroundView = SidebarFocusGlow()
    }
}

/// 选中的侧栏行戴的光环：沿边缘走动的亮线，颜色取自壁纸，里面留空，
/// 让下面的行读起来和原来一样。用描边而非填充，因为填充盖在玻璃上会
/// 变成选中行原有的灰带。
final class SidebarFocusGlow: UIView {
    private let sweep = CAGradientLayer()
    private let ring = CAShapeLayer()
    private var observer: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = .clear
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        sweep.type = .conic
        sweep.startPoint = CGPoint(x: 0.5, y: 0.5)
        sweep.endPoint = CGPoint(x: 0.5, y: 0)
        sweep.locations = [0, 0.40, 0.5, 0.60, 1]
        layer.addSublayer(sweep)
        ring.fillColor = UIColor.clear.cgColor
        ring.lineWidth = 2
        ring.lineCap = .round
        layer.mask = ring
        reloadColors()
        observer = NotificationCenter.default.addObserver(
            forName: ChatBackground.changed,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            self?.reloadColors()
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 方形且大于行，光环绕到任何角度时亮线都还盖得住整行。
        let side = max(bounds.width, bounds.height) * 1.6
        sweep.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        sweep.position = CGPoint(x: bounds.midX, y: bounds.midY)
        let edge = UIBezierPath(
            roundedRect: bounds.insetBy(dx: 1, dy: 1),
            cornerRadius: max(0, layer.cornerRadius - 1),
        ).cgPath
        ring.frame = bounds
        ring.path = edge
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            sweep.removeAnimation(forKey: "flow")
            return
        }
        setNeedsLayout()
        guard sweep.animation(forKey: "flow") == nil else { return }
        let flow = CABasicAnimation(keyPath: "transform.rotation.z")
        flow.fromValue = 0
        flow.toValue = Double.pi * 2
        flow.duration = 2.6
        flow.repeatCount = .infinity
        flow.isRemovedOnCompletion = false
        sweep.add(flow, forKey: "flow")
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if traitCollection.userInterfaceStyle != previous?.userInterfaceStyle {
            reloadColors()
        }
    }

    /// 光环走的颜色就是壁纸自己的颜色，让选中的行属于抽屉后面的那张纸。
    private static func tint(traits: UITraitCollection) -> UIColor {
        switch ChatBackground.current {
        case .image:
            ChatBackgroundView.topTint() ?? UIColor.systemBlue
        case let .paper(paper):
            ChatBackgroundView.base(paper, traits: traits)
        case .none:
            UIColor.systemBlue
        }
    }

    private func reloadColors() {
        let tint = Self.tint(traits: traitCollection)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        tint.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        // 沿光环走动的亮色：壁纸的颜色，在光头处提亮到接近白色。
        let head = UIColor(
            red: min(1, red + 0.55),
            green: min(1, green + 0.45),
            blue: min(1, blue + 0.35),
            alpha: 1,
        )
        sweep.colors = [
            tint.withAlphaComponent(0).cgColor,
            tint.withAlphaComponent(0.55).cgColor,
            head.withAlphaComponent(0.95).cgColor,
            tint.withAlphaComponent(0.55).cgColor,
            tint.withAlphaComponent(0).cgColor,
        ]
    }
}
