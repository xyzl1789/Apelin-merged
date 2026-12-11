import Foundation

/// 会话列表左滑、长按和聊天页更多菜单使用同一确认策略。
/// 正在工作（含压缩或等待批准）的会话，确认后先停止再删除。
enum ChatDeletion {
    enum Origin {
        /// 会话列表的左滑或长按。
        case sidebarRow
        /// 聊天页更多菜单。
        case moreMenu
    }

    enum Confirmation: Equatable {
        case delete
        case stopAndDelete
    }

    /// 所有入口都必须确认，不再提供直接删除的分支。
    static func confirmation(for chat: ChatSummary, from _: Origin) -> Confirmation {
        chat.isWorking ? .stopAndDelete : .delete
    }
}
