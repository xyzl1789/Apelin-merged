import UIKit

/// 标题旁的点位只表达数量与等待状态，不持有会话数据。每次变化只扫一圈。
final class ChatRadarView: UIView {
    private let ring = CAShapeLayer()
    private let beam = CAShapeLayer()
    private let marker = UILabel()
    private let dots = (0 ..< 5).map { _ in CALayer() }
    @objc dynamic private var count = 0
    @objc dynamic private var waiting = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        ring.fillColor = nil
        ring.lineWidth = 1
        layer.addSublayer(ring)
        beam.fillColor = nil
        beam.lineWidth = 2
        beam.lineCap = .round
        layer.addSublayer(beam)
        for dot in dots {
            dot.bounds = CGRect(x: 0, y: 0, width: 4, height: 4)
            dot.cornerRadius = 2
            layer.addSublayer(dot)
        }
        marker.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        marker.adjustsFontSizeToFitWidth = true
        marker.minimumScaleFactor = 0.7
        marker.textAlignment = .center
        addSubview(marker)
        NotificationCenter.default.addObserver(self, selector: #selector(checkVisibility), name: ForegroundBackground.changed, object: nil)
        for name in [UIApplication.willResignActiveNotification, ChatMotion.changed,
                     UIAccessibility.reduceMotionStatusDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(stopSweep), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    @objc dynamic private func checkVisibility() {
        if !ForegroundBackground.isActuallyVisible { stopSweep() }
    }

    @objc dynamic func stopSweep() { beam.removeAnimation(forKey: "sweep") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopSweep() }
    }

    @objc dynamic func show(count: Int, waiting: Int, animated: Bool) {
        guard self.count != count || self.waiting != waiting else { return }
        self.count = count
        self.waiting = waiting
        marker.text = count > 99 ? "99+" : String(count)
        setNeedsLayout()
        stopSweep()
        guard animated, count > 0, window != nil, ChatMotion.allows(.radar),
              UIApplication.shared.applicationState == .active, ForegroundBackground.isActuallyVisible else { return }
        let sweep = CABasicAnimation(keyPath: "transform.rotation.z")
        sweep.fromValue = 0
        sweep.toValue = 2 * Double.pi
        sweep.duration = 0.78 / Double(ChatMotion.strength)
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        beam.add(sweep, forKey: "sweep")
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        setNeedsLayout()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = max(0, min(12, min(bounds.width, bounds.height) / 2 - 2))
        marker.frame = CGRect(x: center.x - 10, y: center.y - 7, width: 20, height: 14)
        let accent: UIColor = waiting > 0 ? .systemOrange : tintColor
        marker.textColor = accent
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = bounds
        beam.bounds = bounds
        beam.position = center
        ring.strokeColor = accent.resolvedColor(with: traitCollection).withAlphaComponent(0.28).cgColor
        beam.strokeColor = accent.resolvedColor(with: traitCollection).cgColor
        ring.path = UIBezierPath(arcCenter: center, radius: radius, startAngle: 0, endAngle: 2 * .pi, clockwise: true).cgPath
        beam.path = UIBezierPath(arcCenter: center, radius: radius, startAngle: -1.35, endAngle: -0.35, clockwise: true).cgPath
        for (index, dot) in dots.enumerated() {
            dot.isHidden = index >= count
            let angle = CGFloat(index) * 2 * .pi / CGFloat(max(1, min(count, dots.count))) - .pi / 2
            dot.position = CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
            let color: UIColor = index < waiting ? .systemOrange : tintColor
            dot.backgroundColor = color.resolvedColor(with: traitCollection).cgColor
        }
        CATransaction.commit()
    }
}

/// 与标题共用活动集合。待操作排在前面；选择时按稳定 ID 重查，避免跳到已删除的会话。
final class ChatRadarController: UITableViewController {
    struct Item: Equatable {
        let chat: ChatSummary
        let waiting: Bool
    }
    private var items: [Item] = []
    @objc dynamic var onPick: ((UUID) -> Void)?

    func update(_ entries: [Item]) {
        let next = entries.sorted { lhs, rhs in
            if lhs.waiting != rhs.waiting { return lhs.waiting }
            if lhs.chat.lastInteraction != rhs.chat.lastInteraction { return lhs.chat.lastInteraction > rhs.chat.lastInteraction }
            return lhs.chat.id.uuidString < rhs.chat.id.uuidString
        }
        guard next != items else { return }
        items = next
        title = String(localized: "Active Chats")
        if isViewLoaded { tableView.reloadData() }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        items.isEmpty ? String(localized: "No other active chats.") : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let item = items[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "signal") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "signal")
        var content = cell.defaultContentConfiguration()
        let branch = item.chat.titlePresentation.branchNumber.map { String(localized: "Branch \($0)") }
        content.text = [item.chat.displayTitle, branch].compactMap { $0 }.joined(separator: " · ")
        content.textProperties.numberOfLines = 2
        let status = item.waiting ? String(localized: "Needs Input") : String(localized: "Working…")
        content.secondaryText = [status, item.chat.projectName].compactMap { $0 }.joined(separator: " · ")
        content.image = UIImage(systemName: item.waiting ? "hand.raised.fill" : "waveform.path.ecg")
        content.imageProperties.tintColor = item.waiting ? .systemOrange : view.tintColor
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard items.indices.contains(indexPath.row) else { return }
        let id = items[indexPath.row].chat.id
        let action = onPick
        dismiss(animated: true) { action?(id) }
    }
}
