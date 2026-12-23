import Foundation

/// 仅供已认证桌宠通道的展示数据；不含正文、路径、参数、审批决策或设备所有者凭证。
struct PetHUDMirrorDocument: Encodable, Sendable {
    var version = 1
    var epoch: String
    var sequence: UInt64
    var observedAt: TimeInterval
    var connected: Bool
    var activeWorkCount: Int
    var sessions: [PetHUDMirrorSession]
    // 只由认证发布源在校验插件实例、摘要及当前授权后填写；此对象不是授权凭证。
    var pluginBubble: PetHUDMirrorPluginBubble? = nil
    // 一次性展示目录；ID的执行含义只保留在后台，不由HUD回传。
    var configurationGeneration: String? = nil
    var actions: [PetHUDMirrorAction]? = nil
    var suppressed: Bool? = nil
    // 只经后台认证源发送的当前卡片展示；完整原事件及执行绑定只留在后台内存。
    var approvalCards: [PetHUDMirrorApprovalCard]? = nil
}

struct PetHUDMirrorApprovalCard: Encodable, Equatable, Sendable {
    struct Option: Encodable, Equatable, Sendable {
        let label: String
        let detail: String?
    }
    let actionID: String
    let sessionID: String
    let approvalID: String
    let tool: String
    let title: String
    let detail: String
    let allowsSessionScope: Bool
    let requiresRoot: Bool
    let questionText: String?
    let options: [Option]
    let multiple: Bool
    let expiresAt: TimeInterval
}

struct PetHUDMirrorAction: Encodable, Equatable, Sendable {
    var id: String
    var kind: String
    var title: String
    var sessionID: String? = nil
    var expiresAt: TimeInterval
}

/// 插件的纯展示输入；停用、撤权或实例退出后发布 nil。时间均为本机单调时钟。
struct PetHUDMirrorPluginBubble: Encodable, Equatable, Sendable {
    var id: String
    var pluginID: String
    var instanceID: String
    var reviewDigest: String
    var text: String
    var duration: TimeInterval
    var expiresAt: TimeInterval
    // 可续的认证来源短租约与固定事件到期分离，来源失联后至多三秒撤下。
    var leaseExpiresAt: TimeInterval? = nil
}

struct PetHUDMirrorSession: Encodable, Equatable, Sendable {
    struct Approval: Encodable, Equatable, Sendable {
        var id: String
        var root: Bool
        var question: Bool
    }
    var sessionID: String
    var title: String
    var status: String
    var working: Bool
    var project: String?
    var approval: Approval?
    // 可选字段保留 v1 旧生产者兼容；仅使用闭合阶段摘要，不搬运消息、思考或工具参数。
    var summary: String? = nil
    var runningTools: Int? = nil
    var updatedAt: TimeInterval? = nil
    var completedAt: TimeInterval? = nil
    var prop: PetHUDToolProp? = nil
}

/// 只把单个工具映射成固定的小道具，不转发工具名、调用 ID 或任何参数。
enum PetHUDToolProp: String, Encodable, Sendable {
    case book, pencil, lens, hammer, terminal, parcel, branch, globe, wrench

    init(tool: String?) {
        switch tool ?? "" {
        case "file_read", "file_show", "file_list", "apelin_skill_read", "apelin_sdk_read_header": self = .book
        case "file_write", "file_edit", "file_create", "apelin_todo_write", "apelin_memory_save": self = .pencil
        case "file_grep", "file_find", "web_search", "apelin_log_read": self = .lens
        case "apelin_project_build", "apelin_toolchain_setup": self = .hammer
        case "shell_run": self = .terminal
        case "file_extract", "apelin_package_install", "apelin_package_publish", "apelin_package_release": self = .parcel
        case "apelin_web_fetch", "git_push", "git_pull", "git_clone", "git_fetch": self = .globe
        default: self = tool?.hasPrefix("git_") == true ? .branch : .wrench
        }
    }
}

struct PetHUDRunningTool: Equatable, Sendable {
    let id: String
    let prop: PetHUDToolProp
}

/// 两个投影器共用的闭合文案，任何不可信正文都不能拼进气泡。
enum PetHUDSafeSummary {
    static func text(phase: String, tools: Int = 0) -> String {
        switch phase {
        case "typing": return "正在整理回复"
        case "tool": return tools > 1 ? "正在执行 \(min(tools, 32)) 个工具" : "正在执行工具"
        case "retrying": return "正在恢复连接"
        case "network": return "正在等待网络"
        case "compacting": return "正在压缩上下文"
        case "approval": return "请回原会话查看并处理确认"
        case "question": return "请回原会话查看并回答问题"
        case "completed": return "本轮任务已完成，请回会话查看结果"
        case "failed": return "本轮任务失败，请回会话查看原因"
        case "interrupted": return "任务已中断，请回会话检查"
        case "cancelled": return "任务已停止"
        case "idle": return "暂无运行中的会话"
        default: return "正在思考"
        }
    }
}
