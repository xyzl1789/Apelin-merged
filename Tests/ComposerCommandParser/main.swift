import Foundation

var checks = 0
func check(_ value: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    precondition(value(), message)
}
let names = ["compact", "icon", "echo-args", "grill-me"]
for text in ["", "/", "/missing 参数", "/private/var", "普通 /icon", " /icon", "//icon"] {
    check(ComposerCommandParser.leading(in: text, names: names) == nil, "未知命令或路径保持普通文本：\(text)")
}
for text in ["/icon", "/ICON", "/icon 中文参数 😀", "/icon\n参数", "/icon\t参数"] {
    let result = ComposerCommandParser.leading(in: text, names: names)
    check(result?.name == "icon", "手输与菜单同名、大小写规则一致")
    check(result?.nameRange == NSRange(location: 0, length: 5), "仅命令名被标记")
    check((text as NSString).substring(with: result!.nameRange).lowercased() == "/icon", "范围按UTF16计量")
}
check(ComposerCommandParser.leading(in: "/icon  中文参数 😀 \n", names: names)?.arguments == "中文参数 😀", "中文参数不展开、不丢失")
check(ComposerCommandParser.leading(in: "/iconography", names: names) == nil, "完整命令名而非前缀执行")
check(ComposerCommandParser.leading(in: "/icon", names: []) == nil, "被撤销的命令不可沿用旧集合")
check(ComposerCommandParser.leading(in: "/ICON", names: ["icon", "ICON"])?.name == "icon", "优先级由唯一表的顺序决定")
check(ComposerCommandParser.applying(name: "icon", to: "/ic") == "/icon ", "点选后留下空格供输入参数")
check(ComposerCommandParser.applying(name: "icon", to: "/ic  蓝色小猫") == "/icon  蓝色小猫", "点选不丢原参数及空白")
check(ComposerCommandParser.applying(name: "grill-me", to: "/grill-me\n计划") == "/grill-me\n计划", "换行参数仍保留")
let unicode = ComposerCommandParser.leading(in: "/猫😀 参数", names: ["猫😀"])
check(unicode?.nameRange == NSRange(location: 0, length: 4), "UTF16范围包含表情的代理对")
print("统一命令解析：\(checks) 项断言通过；不执行技能、插件或任何设备操作。")
