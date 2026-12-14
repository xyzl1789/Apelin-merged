import Foundation

/// 按消息、文本和宽度保存 Markdown 文档高度，避免流式批次重复解析。
@MainActor
enum ChatRowHeights {
    private struct Measurement {
        let text: String
        let width: CGFloat
        let textSize: String
        let height: CGFloat
    }

    private static var heights: [UUID: Measurement] = [:]
    private static let capacity = 192
    private static var order: [UUID] = []

    private static func touch(_ id: UUID) {
        guard order.last != id else { return }
        order.removeAll { $0 == id }
        order.append(id)
    }

    static func height(id: UUID, text: String, width: CGFloat, textSize: String) -> CGFloat? {
        guard let entry = heights[id], entry.width == width, entry.textSize == textSize,
              entry.text == text else { return nil }
        touch(id)
        return entry.height
    }

    static func store(_ height: CGFloat, id: UUID, text: String, width: CGFloat, textSize: String) {
        guard height.isFinite, height >= 0, width.isFinite, width > 0 else { return }
        if heights[id] == nil, heights.count >= capacity {
            heights[order.removeFirst()] = nil
        }
        touch(id)
        heights[id] = Measurement(text: text, width: width, textSize: textSize, height: height)
    }

    /// 字号变化或内存压力时释放测量记录。
    static func forget() {
        order.removeAll(keepingCapacity: true)
        heights.removeAll(keepingCapacity: true)
    }
}
