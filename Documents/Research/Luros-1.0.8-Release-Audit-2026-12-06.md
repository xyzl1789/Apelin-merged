# Luros 1.0.8 发行功能复核

## 比较范围与结论

- 固定上游：`1103945342/Luros`，`v1.0.8`，提交 `93341227eb0d54e5e2cbc53bfe93135f73f8d5f5`。
- 本地基线：`7b86a5504e5771c0e1cae08893660b3c545319ea`，加当前未提交工作；不是所有源码都已进入安装包。
- 本次设备只读核实：主应用与组件扩展均为 `0.4.12`、build `396`，系统为 iOS `16.3.1`。
- 发行说明复核日期：2026-12-06。完整插件、完整 `ctx.native`、原版桌宠设置及商店仍未对齐，不能称为完整融合。
- 实时活动明确排除。本轮没有修改活动视图、共享主题、共享模型和发布器；已与基线逐字节核对。

## 正式发行条目逐项对照

“源码已接”只说明存在生产实现，不说明 Swift 类型检查、完整打包或真机交互已经通过。

| 发行条目 | 本地证据 | 本次结论 |
| --- | --- | --- |
| 全栈 JS 插件 | `Apelin/Plugins/Runtime/APPluginRuntime.m`、`APPluginValidation.m`；`Apelin/Interface/Plugins/`；`Apelin/Interface/Settings/Plugins/` | **受限替代，未完整对齐。** 已有工具、四类钩子、部分界面插槽、命令和网页桥。清单只接受本地 `permissions` 等闭合字段，直接带上游 `capabilities` 会被拒绝。异步、计时后台工作与部分原版 API 未齐。宿主仍有十秒闲置、三十秒累计寿命；不能用短期 JS 计算替代持续插件。 |
| 完整 `ctx.native` | `Apelin/Plugins/Native/APPluginNativeValues.h/.m` | **仅类型层。** 颜色、路径、几何、变换和图层赋值/原值撤销已有独立测试；没有生产 `ctx.native` 调用者。真实视图树、创建、事件、方法钩子、绑定授权、停用/卸载/撤权全量回滚及子树回收仍未接齐。 |
| 桌宠 | `Apelin/Interface/Settings/PetHUDSettingsController.swift`、`PetPackController.swift`；`Apelin/PetHUD/`；`Shared/Protocol/PetHUDMirrorDocument.swift` | **基础功能存在，行为和原版页面未齐。** 监督与生命周期保留；任务气泡细节/终态、菜单原地动作、外部角色快捷切换、插件联动存在缺口。原版预览、滑条、重置、LurosPets 同源商店及内置角色更新恢复未齐；现有数值输入框不是原版滑条。外部角色可在设置管理，但 HUD 快捷循环仍仅内置角色。 |
| 选择斜杠命令只填草稿，新增 grill-me | `Apelin/Interface/Chats/Composer/ComposerView.swift`；`Commands/ComposerCommandParser.swift`；`Packages/ApelinAgent/Sources/ApelinAgent/Skills/BuiltIn/GrillMe.swift` | **源码已接，交互待验。** 选中技能/插件命令后写入输入框，不直接发送；中文 grill-me 已注册。插件命令仍受现有插件兼容边界影响。 |
| 命令名系统蓝色，不染后续正文 | `Commands/ComposerCommand.swift`；`Input/ComposerInputView+TextView.swift`；`Messages/ChatMessageRow.swift` | **源码已接，交互待验。** 输入和消息显示共用命令范围；中文输入法组合、发送后颜色与撤销仍需新包验收。 |
| 同一审批只显示一行 | `Apelin/Interface/Chats/ChatTranscript.swift` 的 `approvalRequested` 分支 | **发现明确遗漏，本次已补源码。** 在构造卡片前按原审批行 ID 查重，已解决请求的迟到重放也不重新等待。`Tests/ChatTranscript/DuplicateApprovalCheck.swift` 覆盖全部日志前缀、分批边界、批准/拒绝后重放及不同审批；已挂入集中测试，Swift 行为尚未执行。 |
| 流式聊天顺滑与减少桌宠快照写入 | `Messages/ChatMessageRow.swift`、`ChatMarkdownView.swift`、`ChatToolCallRow.swift`、`TraceBody.swift`；`ChatController.swift`；桌宠镜像归约/发布链 | **多项优化源码已接，性能待验。** 有文档/测量复用、分批布局、阅读位置保护和状态增量归约。静态契约通过不能代替帧率、长对话、大文件或快照写入频率实测。 |
| 插件网页面板能绘制 HTML | `Apelin/Interface/Plugins/PluginWebPanelController.swift` | **已有真实 WKWebView，不是纯文本假面板；完整兼容待验。** 固定资源经自定义 scheme 加载，HTML 占实际约束区域，终止时显示错误；仍受实例寿命、受限桥和联网策略影响。不能在未重现前断言 WebContent 崩溃就是插件空白原因。 |
| 项目级代码保护 | `Packages/ApelinKit/Sources/ApelinBuild/Pipeline/BuildPipeline.swift`、`StringObfuscation.swift`、`ObfuscationIRControlFlow.swift`；`ApelinProject/Project/` | **主要源码链存在，非新增遗漏。** 字符串含 UTF-16 `__ustring`、不透明分支、混合布尔算术替换、ObjC 改名和符号/反射裁剪已有模型及实际流水线调用；默认不替项目开启。完整 Swift/C/ObjC/C++ 产物与组合配置仍待构建验收。 |
| iCloud Drive 附件和技能导入 | `Apelin/Application/SecurityScopedFileReader.swift`；`ComposerAttachmentImport.swift`；`SkillsController.swift` | **源码及签名能力已接，云文件真机交互待验。** 使用原 Files URL，协调读取在 detached task，保留安全作用域并在取消时终止协调。设备当前主应用签名含 iCloud 存储能力。 |
| Codex Team/Business 工作区额度 | `Packages/ApelinAgent/Sources/ApelinAgent/Quota/QuotaAdapters+Codex.swift`、`QuotaCacheStore.swift`；`Apelin/Service/ProviderBalanceStore.swift` | **源码已接，真实账号回归待验。** 含工作区余额、月度消费控制、代码审查窗口；空刷新按绑定保留最近数字和观察时间。 |
| 多账号与兼容供应商认证修复 | `Packages/ApelinAgent/Sources/ApelinAgent/Session/ProviderConfiguration.swift`、`ProviderRegistration.swift` | **源码已接，认证运行回归待验。** 每账号 refresher、OAuth 解析器和单次密钥/认证方案闭包均保留；未向真实账号发起测试请求。 |
| 移除技能描述 1024 字和正文 64 KB 拒绝限制 | `Packages/ApelinKit/Sources/ApelinCore/SkillManifest.swift`、`SkillFolder.swift`；`Packages/ApelinAgent/Sources/ApelinAgent/Skills/SkillTools.swift`、`SkillCatalog.swift` | **源码已接。** 不再用旧阈值拒绝保存，长描述依赖警告单独过滤；仍有导入包 32 MiB 安全上限和附属文件读取截断，不能把“移除两项旧限制”说成无限文件大小。长技能端到端仍待验。 |
| 模型数据更新 | `Apelin/Resources/models.dev.json` | **模型内容与 v1.0.8 一致。** 本地 327 个供应商、9894 个模型；整文件 Git 摘要不同只因 `generatedAt`。仅在内存将本地生成时间替换为上游值后，摘要为上游 `0ba9a9f30a7fb0d462e9f234ae450582223267cf`，证明其余字节一致；没有修改目录。 |

## 原版商店/管理补充缺口

- 插件目前是本机导入及受限管理。LurosPlugins 同源商店、源管理、原版配置/日志、ZIP 导出和创建入口仍需逐项补齐，不能用“能导入一个插件”代替。
- 桌宠目前有本机角色包管理。LurosPets 同源商店、预览和原版设置仍需补齐，不能用“窗口出现”代替完整桌宠行为。
- 继续接入必须保留摘要绑定授权、固定字节审核、实例身份与租约；不能为兼容而自动扩大授权、让插件直达特权后台或降级到主应用执行。

## 桌面小组件再次全空白：本次证据

1. 当前主应用和 `ApelinWidgets.appex` 版本一致，最终签名共享同一个 App Group；扩展没有附加特权。
2. App Group 中 `Widgets/chats.json` 可读，是有效 JSON，478 字节，含三条会话：一条工作中、两条已结束；不是根本没有发布数据。
3. `ChatsWidget.swift` 与固定 v1.0.8 桌面视图结构一致；缺失或解码失败本来应进入带文字的空态，而不是有意返回空视图。
4. 未找到 `ApelinWidgets` 崩溃报告。实时日志能看到活动归档成功，但这是实时活动，不是桌面时间线恢复的证据。
5. 已登记的扩展容器存在桌面 kind 的占位、快照和时间线目录，本次读取时这些目录没有可见缓存文件；这只能作为继续排查线索，不能单凭它确诊缓存损坏。
6. 尚未在获得新的屏幕读取/截图同意后取得空白桌面组件的当前画面和对应渲染日志。因此没有盲目修改共享发布器、清缓存、重启系统服务或声称修复。
7. 上游正式发行说明没有单列“桌面小组件全空白修复”。桌面小组件与桌宠 HUD 是两套功能，不能混为一谈。

下一步：用户手动进入有空白组件的桌面，获准读取界面树并单独拍一张该桌面截图，同时捕获桌面时间线的日志，区分渲染拒绝、旧缓存、布局或外观问题。自动解锁保持关闭。

## 本次修改与检查边界

- 生产改动仅为审批归约处三行去重保护与注释；新增重复审批回归，并接入现有集中入口及融合静态契约。
- 已执行：十五项融合静态回归、新增 Swift 测试原文语法解析、测试脚本 bash 语法、无障碍可达性、持久化读取、会话配对及递归删除变量检查。
- 审批归约源码仅在临时兼容副本中去除旧前端不支持的既有尾逗号，HEAD 和当前版本均解析通过。此结果不是 Swift 类型检查或行为测试。
- `make check` 通过五十一项决策清单后，因缺少 `xcodebuild` 停止。没有降低任何门禁。
- 本批未完整构建、打包、安装、提交或推送。新增审批行为和桌面空白恢复均未完成真机验收。
