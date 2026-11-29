# 多账号签到改造验收记录

日期：2026-11-29。

## 本轮源码改动

- WorkBuddy、WorkBuddy AI、Trae CN、Qoder、Qoder CN 都按实际账号槽位签到。请求支持指定账号；不指定则枚举所选平台全部账号，明确空列表不执行任何账号。
- 结果、当前状态、历史和成长任务通过平台加实际账号标识区分。签到页按平台分组，每个账号独立一行，使用现有账号备注或稳定序号；重新登录精确匹配该行账号。
- 旧结果缺少账号字段时只归首账号。旧当天缓存只允许首账号首次绑定，附加账号不能继承；新缓存用身份摘要绑定槽位，既不保存令牌明文，也不记录服务端响应正文。
- 退出和明确重登使旧任务失效。网络阶段不写签到缓存；结果返回后核对账号代次与身份，在最后一次过滤后同步提交。单个账号凭据不可读只返回该账号的安全失败，不阻断其他账号，也不缓存未知身份结果。
- 前台登录与退出回调只清理对应账号当前状态，不主动领取。历史保留，但换号时间之前的日志不能在重启后恢复成新账号的当前结果。
- 自动签到每天按已尝试的账号记录；同日新增账号在下一次进入前台或打开签到页时补签。失败不会自动循环重试，手动单账号或全部签到仍可重试。旧版仅有当天日期时只认为首账号已经尝试，附加账号仍可补签。
- 签到后的统一额度刷新使用结果的真实账号，只更新该账号对应的池，不再默认更新首账号。
- 新增两条界面说明使用独立字符串表，补齐十三种语言。

## 回归源码

- `Packages/ApelinAgent/Tests/ApelinAgentWorkerTests/CheckInAccountTests.swift`：五平台双账号、各自缓存、旧缓存迁移、单账号和空选择、错误平台请求、换号、退出迟到回包、同身份重登、单账号失败与凭据不可读、不同请求并发排队、未知缓存条目保留。
- `Packages/ApelinAgent/Tests/ApelinAgentWorkerTests/CheckInQuotaRefreshTests.swift`：保留旧首账号刷新回归，增加第二账号缓存命中后的定向刷新与首账号金额保持。
- `Packages/ApelinKit/Tests/ApelinProtocolTests/CheckInAccountProtocolTests.swift`：旧请求、明确空账号列表、旧结果首账号归属及新结果编码往返。
- `Tests/QuotaDisplay/CheckInStoreCheck.swift`：生产前台状态的合成传输回归，覆盖多账号、旧日志、定向请求、退出晚回包、重启不复活、部分失败、当天新增账号补签、过滤其他服务商、旧自动日期迁移与列表失败保值。
- `Tests/QuotaDisplay/ProviderBalanceStoreCheck.swift`：增加第二账号签到后只刷新自身余额的断言。
- 前台状态回归已接入既有 `Scripts/test-chat-transcript.sh`。所有新用例都使用合成凭据、模拟操作或独立目录，不调用真实领取接口。

## 本机实际检查

- `make check` 已执行：51 项清单检查通过，随后因缺少 `xcodebuild` 停止；完整检查未通过。
- `check-persisted-reads.py`、`check-objc-data.py` 和 `check-accessibility.py` 静态检查通过。
- 新字符串表已直接调用翻译检查器校验：两条键均有十三种语言；无过期提取项。
- 协议、前台状态、签到页、身份摘要和前台新回归通过本机 Swift 5.7.2 的直接语法解析。
- 后台服务和测试源码使用仅在内存去除旧前端不支持的调用尾逗号、测试宏标记的副本进行语法解析，通过。AccountDesk 与登录控制器包含既有新 Swift 表达式语法，只解析本次修改的局部方法，通过。
- 测试脚本 shell 语法和 `git diff --check` 通过。
- 独立只读复核未发现可静态证实的问题，没有进行类型检查或测试执行。

以上都不是 Swift 6 类型检查或功能验收。新增 Swift 回归未运行，未构建、未安装新包，未做真实页面、自动签到或余额刷新验证，也未领取奖励。后续提交或推送不代表这些验收已经完成。

## 后续验收

在支持本仓库 Swift 的 Xcode 环境执行：

1. 完整 `make check` 与既有构建检查。
2. `swift test --package-path Packages/ApelinAgent --filter 'CheckInAccountTests|CheckInQuotaRefreshTests|SignInIdentityTests'`。
3. `swift test --package-path Packages/ApelinKit --filter CheckInAccountProtocolTests`。
4. 既有前台回归脚本中的签到状态与额度显示可执行测试。
5. 安装构建后的应用，先只读核对五平台账号行、备注、进度、历史与成长任务归属；使用合成或专用测试账号验证单账号、全部、到期重登和余额定向刷新。真实领取不可逆，未经另行授权不以实际奖励验收。
6. 用受控延迟验证退出、同槽换号及同身份重登；确认旧回包不写当前结果、日志或缓存。
