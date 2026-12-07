import UIKit

/// 本应用写的能力解释与插件自述分开展示；名称、描述或“已授权”都不是安全证明。
@MainActor
enum PluginManagementPresentation {
    static func capability(_ value: String) -> String {
        switch value {
        case "native": return "读取允许的真实界面树，修改视图与图层、创建动画及受限方法钩子；须另行确认摘要与启用修订，撤权会回滚。"
        case "background.service": return "允许经审核的独立插件实例持续接收事件与计时工作；每次执行仍有硬预算，不为主应用另建保活。"
        case "pet.actions": return "注册桌宠菜单动作及有界气泡；只作用于当前已认证实例，不自动启用桌宠或改变实时活动。"
        case "ui.register": return "声明插件自己的原生控件并处理明确点击／开关；只可更新自有界面，不读取页面或操作会话。"
        case "quota.refresh": return "请求当前会话所选服务商的单个账号额度；沿用人工刷新限频，只返回脱敏快照，不提供凭据。"
        case "tools.register": return "注册插件命名空间中的纯计算工具；不替代调用审批。"
        case "hooks.PreToolUse": return "工具执行前可返回阻断原因；不能批准调用或改写参数。"
        case "hooks.PostToolUse": return "工具执行后返回带来源的附注；不能改写真实输出。"
        case "hooks.BeforePrompt": return "提示前返回带来源的提示数据；不能自行发送消息或启动任务。"
        case "hooks.AfterTurn": return "回合结束后返回带来源的附注；不能批准、作答或停止任务。"
        default: return "未知能力，不能将它当成已支持或已授权的接口。"
        }
    }

    static func cell(_ title: String, detail: String? = nil, action: Bool = false, enabled: Bool = true, destructive: Bool = false, monospaced: Bool = false) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = title
        content.secondaryText = detail
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        if monospaced {
            content.secondaryTextProperties.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 15, weight: .regular))
        }
        if action { content.textProperties.color = !enabled ? .secondaryLabel : destructive ? .systemRed : .tintColor }
        cell.contentConfiguration = content
        cell.selectionStyle = action && enabled ? .default : .none
        cell.isUserInteractionEnabled = action && enabled
        if action {
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = title
            cell.accessibilityValue = detail
            cell.accessibilityTraits = enabled ? .button : [.button, .notEnabled]
        }
        return cell
    }

    static let boundary = "支持 manifest.json 与 backend.js，以及可选的 ui/ 静态资源目录；可从普通目录或 ZIP32 包导入。资源仅接受白名单静态类型，最多 64 个文件、总计 8 MiB、单个资源 2 MiB、HTML 入口 1 MiB；拒绝链接、越界路径、未知文件、损坏 CRC 与超限解压。不解压到磁盘。清单最多 64 KiB，脚本最多 256 KiB。在线商店从已配置源读取索引，下载冻结字节后另行审核；本机导入不联网。导入与更新不会授权或启动，保存授权也不会启动。"
    static let runtimeBoundary = "独立宿主须通过真实身份与隔离门禁，失败不回退主应用执行。持续实例由监督器管理，每次执行保留硬预算，失败不自动重启；生产工具和钩子始终逐次走原会话审批。插件界面只处理明确的控件交互；额外原生能力须另行人工确认并受保护树限制，不扩大文件、命令、网络、会话审批、主应用保活或实时活动权限。"
}
