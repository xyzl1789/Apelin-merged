# 桌宠与独立 JS 插件宿主联动验收

## 隔离回归

在项目根目录执行。设备需要可用的 iOS SDK、Clang、ldid、Bash 和 Python 3。以下四个脚本在项目临时目录中编译并签名无窗口探针，不启动正式桌宠、应用或插件宿主。

```bash
bash Scripts/test-pet-state-mirror.sh --device
bash Scripts/test-pet-task-semantics.sh --device
bash Scripts/test-pet-control-server.sh --device
bash Scripts/test-pet-approval-wire.sh --device
```

每个脚本都要在 arm64 和 arm64e 退出成功。镜像回归在每个架构通过 204 项断言，覆盖隐藏、恢复、迟到旧帧，以及用内存对象执行窗口方法时的透明度、触摸、无障碍和隐私隐藏。另三组上次分别通过 142、159 和 1,342 项断言。检查镜像时尤其关注两种顺序。先领取再换票，原点击只能确认一次。先撤销再领取，原点击不得投递。等待插件回执时仍能排队审批，迟到回执不得覆盖审批提示。

```bash
python3 -I -B -m unittest discover -s Tests/BackgroundKeepAlive
python3 -I -B -m unittest discover -s Tests/PetHUDLifecycle
python3 -I -B -m unittest discover -s Tests/PluginRuntime
python3 -I -B -m unittest discover -s Tests/PetStore
python3 -I -B -m unittest discover -s Tests/LurosParity
python3 -I -B Tests/PetHUDLifecycle/test_upstream_settings_ui.py --check-catalog
python3 -I -B Scripts/import-pinned-plugin-source.py --check
python3 -I -B Scripts/check-control-directory.py
python3 -I -B Scripts/check-accessibility.py Apelin Shares
python3 -I -B Scripts/check-shell-deletes.py
bash -n Scripts/test-chat-transcript.sh
git diff --check
```

五组默认回归共 274 项通过、4 项跳过。其中桌宠翻译目录已用 `--check-catalog` 单独通过，其余 3 项需要 macOS 和 Xcode。固定来源重放覆盖 20 份文件，无障碍检查覆盖 54 个类型。以上结果只覆盖测试中的代码和夹具。

## 后台保活与应用内显示

`Tests/BackgroundKeepAlive/SceneCheck.m` 在 arm64 和 arm64e 上均通过。用模拟场景捕获生产模块的状态字，确认保持前台场景时，真实可见位仍随离开、返回、再次离开而变化。测试没有向系统发布通知。

`make harness` 会在单独进程中运行 `Tests/PetHUDLifecycle/PetVisibilityCheck.swift`。默认、`--show-in-app`、`--disabled` 分别检查应用内隐藏、应用内显示和总开关关闭。另两次加上 `--toggle-in-flight`，分别模拟首轮配置回执前开启和关闭「应用内显示」，核对旧回执不能覆盖新设置，未确认宿主不能接收手动点击。

默认场景还模拟先离开应用，快速返回后再次离开，最后一次通知先到，随后原请求失败。第一次重读失败后等 800 毫秒再读一次。若仍失败，后续只接受最新通知触发的补读，每 5 秒最多一次。确认成功后停止补读。另查迟到的失败、跨宿主回执、设置页轮询与配置并发，以及断线后手动点击不会重放。读到新宿主但尚未收到配置回执时，测试会尝试点击并修改显示开关。新宿主应只收到偏好，旧轮次的拒收计数也不能增加。Swift 测试在本机只做了语法解析，仍需在 Mac 上执行。

用新版主应用和同一安装的会话后台，桌宠设为独立运行。先确认桌宠总开关打开、屏幕已解锁。开启后台保活时确认模块状态为「场景保持已应用」。

1. 关闭「应用内显示」，停在主应用内，桌宠应隐藏。回到桌面，再切到其他应用，桌宠应重新出现。停留至少 15 秒，再切回主应用，桌宠应再次隐藏。分别在保活开启和关闭时执行。
2. 开启「应用内显示」，在两种保活状态下重复切换。主应用内、桌面和其他应用都应显示桌宠。长按菜单，跨过两次 5 秒回报，确认没有因相同的可见性回报关闭菜单或撤销等待中的审批。
3. 保活开启且「应用内显示」关闭时，冷启动后立即回到桌面，再快速往返，确认最终显示只取决于最后停留的位置。切换保活开关、前台通知开关，确认无需重启桌宠。
4. 在模块未连接的测试环境，检查普通退后台和回前台仍能控制显示。恢复连接后重复第 1 步。锁屏和熄屏期间桌宠、菜单和气泡应隐藏，解锁后分别回到桌面与主应用复查。
5. 保活开启且「应用内显示」关闭时，让测试环境的桌宠设置服务在离开主应用前断线，保持 SpringBoard 模块正常回报。连续丢失三次状态读取后恢复服务，期间停在桌面。确认后续回报能让桌宠重新出现，且仅提交一次最新状态。打开菜单再等两次回报，检查菜单仍可用，先前点击没有重放。
6. 模拟配置回执延迟，冷启动后先打开桌宠设置，切换「应用内显示」并立即离开应用。两个切换方向分别试一次。检查轮询没有发出额外配置，回到主应用时按最后一次保存的开关显示。再让服务在回执前重启，验证旧回执不会覆盖新设置，手动显示操作仍需绑定已确认的后台。

## 完整构建与联调

本机 `make check` 在通过 51 项清单后因缺少 `xcodebuild` 中止。在配有完整 Xcode 和仓库所需依赖的 Mac 上从项目根目录执行下列检查。

```bash
make check
swift test --package-path Packages/ApelinKit --filter PluginAgentHostWireTests
make harness
make build
```

确认协议测试实际执行且没有失败，应用和会话后台都完成编译与链接。以下步骤需要包含本次改动的新版本和真实的独立插件宿主，尚待验收。准备一个可查看调用计数、能返回短文本的已授权插件，以及一个能延迟约 3 秒返回的动作。桌宠选择独立运行并启用触摸交互。

1. 启用插件并记录计数。将主应用放到后台，确认主应用已暂停、独立宿主仍在运行。长按桌宠，跨过至少两个 2 秒轮询周期，检查插件动作仍可见且主应用没有被唤起。
2. 点击一次插件动作，检查计数只增加 1，结果气泡只出现一次。让菜单保持打开超过 3.5 秒再点，检查新票据可以提交。按住动作跨过换票再松手，检查没有触发替代动作。
3. 停用插件，检查下一次成功刷新后按钮和气泡消失。重启独立宿主并重新启用同名动作，检查旧按钮无法触发新实例。宿主断线时，不应转交主应用重试。
4. 触发慢动作，在结果返回前让测试会话请求审批。提交拒绝，检查决定只到达原会话一次，插件结果不清除审批、不覆盖较新的反馈。需要设备所有者确认的请求仍回原会话。
5. 在普通菜单打开时更新同一任务的标题和状态，检查行文字同步刷新。停止一个可丢弃的测试任务，检查只停止目标任务。开启触摸穿透，确认窗口切换成功后再从设置恢复触摸交互。
6. 用 VoiceOver 定位插件、停止与穿透按钮。换票或撤销后，旧辅助功能项不得调用新票据。重新聚焦当前按钮，检查每次只提交一次。
7. 气泡出现时锁屏，确认桌宠、菜单和气泡隐藏。解锁后检查先前显示过的气泡不会重播。插件连续发布相同事件时，原截止时间不延长。宿主断线后，原展示租约最多 3 秒。
8. 若同时运行 Luros，分别切换两边的插件状态。检查两边菜单、调用计数和数据互不影响。保留各自控制目录，无需迁移或清理。
