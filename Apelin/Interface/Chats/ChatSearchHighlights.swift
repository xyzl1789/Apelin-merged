import UIKit

/// 命中时才创建正文视图。与日志页一样使用 TextKit 的同一套字形布局绘制和定位，
/// 没有内部滚动条，长代码、表格和摘要都随外层列表上下滚动。
@MainActor
protocol ChatSearchRow: AnyObject {
    var searchText: ChatSearchText { get }
}

@MainActor
final class ChatSearchText {
    private var label: UITextView?
    var spokenElement: UIView? { label }
    private var displayed: ChatSearchResults.Highlight?
    private var font: UIFont?
    private static let yellow = UIColor.systemYellow.withAlphaComponent(0.45)
    private static let orange = UIColor.systemOrange.withAlphaComponent(0.85)

    static func size(_ text: String, width: CGFloat) -> CGSize {
        let storage = NSTextStorage(string: text, attributes: [.font: UIFont.preferredFont(forTextStyle: .body)])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: max(1, width), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let rect = layout.usedRect(for: container)
        return CGSize(width: min(width, ceil(rect.maxX) + 1), height: ceil(rect.maxY) + 1)
    }

    static func extraHeight(_ message: ChatMessage, width: CGFloat) -> CGFloat {
        guard let body = message.searchBody else { return 0 }
        let inset = ChatMessageRow.insets(for: width)
        return size(body.text, width: width - inset.left - inset.right).height + inset.bottom
    }

    func show(_ body: ChatSearchResults.Highlight?, in host: UIView) {
        guard let body else {
            label?.removeFromSuperview()
            label = nil
            displayed = nil
            return
        }
        let view: UITextView
        if let label {
            view = label
        } else {
            view = UITextView(usingTextLayoutManager: false)
            view.isEditable = false
            view.isScrollEnabled = false
            view.isSelectable = true
            view.backgroundColor = .clear
            view.textContainerInset = .zero
            view.textContainer.lineFragmentPadding = 0
            view.isAccessibilityElement = true
            host.addSubview(view)
            label = view
        }
        let nextFont = UIFont.preferredFont(forTextStyle: .body)
        let storage = view.textStorage
        storage.beginEditing()
        if displayed?.text != body.text || displayed?.ranges != body.ranges || font != nextFont {
            storage.setAttributedString(NSAttributedString(string: body.text, attributes: [
                .font: nextFont, .foregroundColor: UIColor.label
            ]))
            for range in body.ranges where NSMaxRange(range) <= storage.length {
                storage.addAttribute(.backgroundColor, value: Self.yellow, range: range)
            }
            font = nextFont
        } else if let old = displayed?.current {
            storage.addAttribute(.backgroundColor, value: Self.yellow, range: old)
        }
        if let current = body.current, NSMaxRange(current) <= storage.length {
            storage.addAttribute(.backgroundColor, value: Self.orange, range: current)
        }
        storage.endEditing()
        displayed = body
        host.setNeedsLayout()
    }

    func place(in frame: CGRect) {
        label?.frame = frame
    }

    /// 折叠行保持原来的标题和点击入口，搜索正文紧接标题下方。
    func placeBelowTitle(in bounds: CGRect, height: CGFloat) {
        guard label != nil else { return }
        let inset = ChatMessageRow.insets(for: bounds.width)
        place(in: CGRect(x: inset.left, y: height, width: max(1, bounds.width - inset.left - inset.right),
                         height: max(0, bounds.height - height - inset.bottom)))
    }

    func rect(for range: NSRange, in list: UIScrollView) -> CGRect? {
        guard let label, label.bounds.width > 0, displayed?.current == range,
              range.length > 0, NSMaxRange(range) <= label.textStorage.length else { return nil }
        label.layoutIfNeeded()
        let layout = label.layoutManager
        layout.ensureLayout(for: label.textContainer)
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: label.textContainer)
        guard !rect.isEmpty, rect.midY.isFinite else { return nil }
        return label.convert(rect, to: list)
    }
}
