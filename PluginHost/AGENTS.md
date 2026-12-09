# 插件宿主

插件宿主不是独立命令行产品。主应用的 `Apelin` 可执行文件以 `--plugin-host`
参数启动自身，入口由 `Apelin/main.swift` 分流至 `PluginHostServer().runForever()`；
父侧与宿主侧在解码请求前认证真实进程身份和角色。

宿主与应用共用同一个已签名 Mach-O，不重新接入独立程序、旧权限文件或旧的
`sandbox_init` 隔离申请。Agent 宿主 RPC 只接受当前 JS 插件实例的内容摘要、
版本和实例票据；停用、换代、断联或迟到结果必须被拒绝。

`PluginHostServer`、`PluginHostClient`、`PluginRuntimeEngine` 与
`PluginNativeExecutor/PluginNativeSwizzle` 的静态合同覆盖本地编译边界；它们不替代
Swift 完整构建或真机执行验收。
