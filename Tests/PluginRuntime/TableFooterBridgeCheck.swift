import UIKit

/// 只在集中Xcode检查中验证真实ObjC导入名；不创建窗口或调用生产插件。
@MainActor
func checkPluginTableFooterBridge(table: UITableView, legacy: UIView?, panel: UIView) {
    APPluginTableFooter.manage(table)
    APPluginTableFooter.setLegacy(legacy, in: table)
    let managed: Bool = APPluginTableFooter.setLuros(panel, in: table)
    let cleared: Bool = APPluginTableFooter.clearLuros(in: table)
    APPluginTableFooter.layout(in: table)
    _ = (managed, cleared)
}
