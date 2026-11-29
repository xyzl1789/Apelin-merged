# Luros 1.0.5 选择性融合与验收记录

日期：2026-11-29。

## 当前状态

五项指定内容的源码已融合，静态检查已执行；**完整构建、Swift 测试执行及安装后界面验收尚未完成**。本机没有 Xcode，不能把语法解析、源码契约检查或符号资源探针视为构建通过。

上游固定在 `1103945342/Luros` 的 `eddb9f7c04bea5129d1c06cb5d875d89053703d4`。本地基线为 `09f7f070e710a1528d4545f90522c78f91fcd853`。仅选择性移植，没有整体替换、命名空间迁移或版本号变更。

## 源码范围

### 操作穷举回归

`Packages/ApelinKit/Tests/ApelinConsoleTests/ServiceTableTests.swift` 补齐 25 个缺失分支。静态集合核对得到 153 个操作、153 个测试分支，无缺失、无删除、不使用兜底 default；保留本地余额、签到和账号用例。此结论仅为源码穷举检查，尚未执行 Swift 测试。

### Git 拉取、冲突与受保护推送

- `Operations/Git.swift` 新增 `GitPullStrategy`、`GitPullOutcome` 及公开的失败原因；旧请求未带策略时仍为 `fastForwardOnly`。
- `GitSync.swift` 默认只快进，显式 `reconcile` 才复用已有安全合并；存在未结束合并时拒绝再次拉取，不自动解冲突。
- `GitService.swift` 传递策略、作者和结果。快进不要求提交作者，真正创建合并提交时才需要作者。
- `EnvironmentWorker.swift` 遇冲突先发布文件列表，再以 `mergeConflicts` 失败结束，避免把留下冲突的拉取报告为成功。
- `Apelind/Dispatch/GitHandler.swift` 在宿主边界拒绝智能体使用 `reconcile`；显式合并仍走既有授权操作。
- `Apelin/Interface/Git/GitSession.swift`、`GitStatusPage.swift` 提供手动策略选择、结果提示、冲突检查及推送被拒后的恢复入口。
- 覆盖推送先获取比较快照，再展示远端地址、分支、两个提交、远端独有提交数量及列表。确认后使用快照中的固定租约，不重新获取一个范围更大的租约；本地或远端提交变化由既有租约校验拒绝。
- 覆盖不是默认操作：拒绝推送对话框强调“拉取并推送”，最终覆盖确认强调“取消”。没有移植 `gitMergeKeepOurs`。

新增 6 个 Swift 测试方法并扩展既有断言，分布于：

- `Packages/ApelinKit/Tests/ApelinProtocolTests/ApelinProtocolTests.swift`
- `Packages/ApelinKit/Tests/ApelinGitTests/GitSyncTests.swift`
- `Packages/ApelinKit/Tests/ApelinEnvironmentTests/GitRemoteTests.swift`

覆盖旧请求兼容、typed API 默认及显式策略、分叉默认拒绝、合并双亲、冲突路径及现场、重复拉取保护和脏改动保护。既有完整结果断言已同步加入 `outcome`。**以上测试源码未执行。**

### Git 文案

新增 `Apelin/Resources/GitSync.xcstrings`，两个调用源共 22 键，覆盖 13 种语言、286 条译文。所有条目为 manual／translated；两条数字插值在各语言中均保留 `%lld`。旧字符串表未改动。

### 图片透明度与顶部取色

仅修改 `ChatBackgroundView.swift` 的混色辅助方法与 `ChatTopBlurView.swift` 的图片取色分支。图片顶部平均色按 `ChatBackground.opacity` 与当前 trait 的页面底色混合；顶部取色不可用时尝试整图，仍不可用则使用页面底色。保留本地磨砂、冷启动底色、渐隐层及布局。

已静态核对透明度变化通知会重新设置顶部背景，并检查 40 组混色边界。这不是对 UIKit 页面实际显示结果的验证。

### 设置功能图标

新增 `Apelin/Interface/Settings/SettingsGlyph.swift`，主设置页 22 行全部覆盖，包括本地自动助手、用量统计、自动签到、后台运行及 MCP 入口。沿用 22 pt 占位、19 pt 图像及 subheadline 配置。默认模型、权限模式、设备密码、模型参数、频道、SDK、工具链自测及存储功能行补图标；装饰图像不单独进入辅助功能。

本地独有子页再补齐 14 行：`AutoAssistantController.swift` 的会话说明、后台测速、自动测速间隔、上次测速、排除供应商和排除模型六行；`CheckInController.swift` 的自动签到开关一行；`ForegroundBackgroundController.swift` 的保活、前台通知、后台卡片锁定、运行状态标记、锁定标记及两项模块状态七行。签到账号、成长任务和历史记录原有状态图标保留；用量统计首页入口已有图标，其数据卡片不套普通设置行样式。

源码差异未调整既有分组、显式行高、返回按钮或导航细线。Git／GitHub 设置子目录未扩展，提示注入卡片未强套普通行图标，已有内容列表和二维码保持原实现。

## 实际执行的检查

- `make check`：清单的 51 项检查通过后，因缺少 `xcodebuild` 停止；整体检查**未通过**。
- 本轮 24 份 Swift 源码的语法解析：3 份原文通过；21 份仅在内存兼容副本中移除新式导入修饰、尾逗号或把 switch 表达式改为可被旧前端接受的语法后通过。没有修改真实源码来迎合旧前端；此项不包含 Swift 6 类型检查、宏展开、链接或执行。
- `Scripts/check-accessibility.py Apelin Shares`：通过。
- `Scripts/check-stale-strings.py Apelin Widgets`：通过，10 份 catalog 无 stale 键。
- `Scripts/check-format-strings.py Apelin Widgets`：通过。
- `Scripts/check-translations.py` 的 `check_catalog` 对新 GitSync 表直接执行：无错误；另外独立解析 JSON、核对调用键集合、13 语言、空值及占位符，均通过。没有把单文件命令扫描到 0 份 catalog 的退出成功当作检查证据。
- `Scripts/check-persisted-reads.py .`：通过。冲突路径来自本次任务的内存响应，不读取或回写持久化列表，已在调用处说明。
- `Scripts/check-objc-data.py .`：通过。
- `git diff --check`：通过。
- 源码契约检查：默认只快进、宿主限制、固定双提交租约、确认默认取消、冲突现场保护及透明度重绘接线通过；不代表实际行为通过。
- 设置符号探针以 Objective-C 编译并签名后在本机运行：首次 43 个 SF Symbol 全部可生成图像；补齐本地独有子页后，复用已签名探针重新检查 53 个符号，全部可生成。只证明 iOS 16.3.1 的资源可用，不证明页面布局，也不覆盖 iOS 16.0。
- `Scripts/check-symbol-availability.py 16.0 Apelin/Interface/Settings`：本机缺少 Mac CoreGlyphs 的可用性表，脚本跳过；iOS 16.0 下限仍待有该表的环境验证。

本地独有设置补充检查（同日）：

- 自动助手六行、后台运行七行及自动签到一行的图标接线检查通过；前两页穷举覆盖，统一映射共 55 项，落到 53 个不同符号。剥离本次图标增量后，三个功能页与 HEAD 逐字一致，未改业务、分组、行高及导航。
- 四份补充源码中，签到与后台运行原文语法解析通过；统一图标及自动助手仅在内存兼容副本中去除旧前端不支持的 switch 表达式或尾逗号后通过。没有进行类型检查或运行 Swift 测试。
- 重新运行辅助功能、Objective-C 可见性数据检查与差异空白检查，均通过。`make check` 再次在 51 项清单通过后因缺少 `xcodebuild` 停止，仍不算通过。
- 没有可安装的新构建，未用旧版页面冒充验收；自动助手、自动签到、后台运行的新增图标在深浅色、大字号、转圈／开关和 VoiceOver 下的实际效果仍未测试。

## 尚待验证

1. 在具备对应 Xcode 的环境运行完整 `make check`、上述包测试、构建、catalog 编译及构建后 key 检查；新增 Objective-C 可见方法仍须执行既有 selector 审计。
2. 用临时仓库验证手动只快进与合并拉取、分叉双亲、冲突后取消／逐文件处理／中止，以及智能体只快进的宿主拒绝。
3. 用可丢弃的远端分支验证普通推送被拒后的拉取推送、覆盖预览、取消、固定租约、本地或远端变化拒绝、分支保护拒绝；不得用真实工作分支进行破坏性试验。
4. 安装新构建后，在深浅色模式调节图片不透明度、替换图片、切换纸张和默认背景，检查冷启动和滚动时顶部颜色与磨砂渐隐。
5. 检查主设置与各相关子页的图标、原分组与触控区；重点检查默认模型长名称／大字号、权限与密码状态、频道二维码、SDK 与存储操作。用 VoiceOver 验证只朗读原标题和值。
6. 切换中英文及其他语言，核对 Git 弹窗长文、数字插值、按钮空间和警示语义。

本轮没有提交、推送、安装或 respring。Swift 执行测试和新包实机验收未完成，不能据此宣称功能已验收。
