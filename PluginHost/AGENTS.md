# 独立插件宿主

`ApelinPluginHost` 是嵌入主应用包根目录的独立 Objective-C 命令行 target，不再复用带 `no-sandbox` 的主应用 Mach-O。入口只调用 `APPluginHostMain()`；主应用固定以 `--plugin-host` 启动它，父子仍在传输源码之前进行内核身份和角色认证，再申请并验证隔离。不要把隔离失败改成进程内执行。

- 源集合固定为本目录入口、Host 的 Channel/Main/Isolation、Runtime 的 Runtime/Validation、Storage 的 Archive，以及 Shared/ProcessIdentity；不链接主应用 UI、Native 或 APPluginStore。
- 最终签名仅允许 `platform-application`；没有主应用 client、`no-sandbox` 或存储权限。主应用原签名不变。打包脚本签名并回读校验，检查独立宿主确实进入包内。
- `bash Scripts/test-plugin-host.sh --device` 在设备上严格编译两架构生产对象、链接独立完整源集合、签名并回读权限。它只运行已签名的合成夹具，不运行生产宿主；身份和隔离替身不是 OS 沙箱证据。
- `bash Scripts/test-plugin-host-108.sh` 复验持续子宿主的认证 native/config/log 往返。`python3 -I -B Tests/PluginRuntime/test_contract.py` 检查源码边界。
- 2026-12-08：arm64/arm64e 每架构各 284 项宿主、368 项隔离替身、128 项持续宿主断言通过，源码契约 38 项通过。项目 OpenStep plist 解析与八个源文件引用检查通过。
- 完整工程仍需 Xcode 构建与出包。本机 `make check` 只通过全部 51 项清单后就因缺少 `xcodebuild` 失败，不能记作通过；未安装、未读取生产插件，也未验收真实沙箱或面板恢复。后续安装新构建后须复测启动、通信、撤销、停止和官方原包。

根目录 AGENTS.md 的旧“同一可信执行文件”说明属于独立 target 接入前状态；本模块以本说明和源码为准。根说明超过当前文件编辑工具大小限制，本轮未修改它。
