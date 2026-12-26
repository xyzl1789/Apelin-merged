import UIKit

/// 保留系统项目行的配置。无反馈或关闭对应开关时，恢复完全相同的原图和数量胶囊。
final class WorkspaceActivityCell: SidebarGlassCell {
    private var original: UIListContentConfiguration?
    private let badge = WorkspaceBadge()
    private let strip = WorkspaceActivityStrip()
    @objc dynamic private var running = false
    @objc dynamic private var decorated = false
    @objc dynamic private var oldCount = -1

    func install(_ content: UIListContentConfiguration) {
        original = content; contentConfiguration = content
        decorated = false; running = false; oldCount = -1
        isAccessibilityElement = true
        badge.onRest = { [weak self] in
            guard let self, !self.running else { return }
            self.restoreMark()
        }
    }

    func update(_ items: [ChatActivity], count: Int, fallback: () -> UIView?) {
        if ChatMotion.enabled(.workspaceIcons), !items.isEmpty {
            let oldWidth = strip.bounds.width
            strip.set(items)
            if accessoryView !== strip || strip.bounds.width != oldWidth {
                accessoryView = nil; accessoryView = strip
            }
            oldCount = -1
            let total = items.count
            let names = items.prefix(2).map { $0.phase.presentation.title }
            accessibilityValue = ([String(localized: "\(total) working")] + names).joined(separator: " · ")
        } else if oldCount != count || accessoryView === strip {
            strip.set([])
            accessoryView = fallback()
            oldCount = count
            accessibilityValue = accessoryView?.accessibilityLabel
        }
        guard let original else { return }
        let visible = window == nil || WorkspaceBadge.visible(self)
        let completed = running && items.isEmpty && window != nil && visible && ChatMotion.allows(.folderBounce)
        running = !items.isEmpty
        let waiting = items.first?.phase.needsInput == true
        let active = waiting ? (ChatMotion.allows(.folderNudge) || ChatMotion.allows(.folderSmoke)) : ChatMotion.allows(.folderGlow)
        guard visible && ((running && active) || completed || (badge.bouncing && ChatMotion.allows(.folderBounce))) else {
            restoreMark(); return
        }
        if !decorated {
            // 给系统保留同样的排版占位，单独绘制项目图，不摇动标题或整行。
            var reserved = original
            reserved.image = (original.image ?? UIImage(systemName: "folder.fill"))?.withTintColor(.clear, renderingMode: .alwaysOriginal)
            contentConfiguration = reserved
            addSubview(badge); decorated = true
            setNeedsLayout()
        }
        badge.show(original.image, tint: original.imageProperties.tintColor, entries: items, completed: completed)
    }

    @objc dynamic private func restoreMark() {
        guard decorated else { return }
        decorated = false
        badge.removeFromSuperview()
        contentConfiguration = original
    }

    override dynamic func layoutSubviews() {
        super.layoutSubviews()
        guard decorated else { return }
        let list = (contentView as? UIListContentView) ?? contentView.subviews.compactMap { $0 as? UIListContentView }.first
        if let guide = list?.imageLayoutGuide, let owner = guide.owningView, !guide.layoutFrame.isEmpty {
            badge.frame = owner.convert(guide.layoutFrame, to: self)
        } else {
            let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
            let margin = contentView.directionalLayoutMargins.leading
            let x = rtl ? contentView.bounds.width - margin - 28 : margin
            badge.frame = contentView.convert(CGRect(x: x, y: contentView.bounds.midY - 14, width: 28, height: 28), to: self)
        }
    }
    override func prepareForReuse() {
        super.prepareForReuse()
        running = false; oldCount = -1; strip.set([]); accessoryView = nil
        restoreMark(); original = nil
    }
}
