# 插件子宿主

插件宿主不是独立命令行产品。主应用的 `Apelin` 可执行文件以 `--plugin-host` 参数启动自身，入口由 `Apelin/main.swift` 分流至 `APPluginHostMain()`；父子仍在传输源码前认证真实进程身份和角色。

宿主在同一已签名 Mach-O 中运行，不能把独立程序、权限文件或 `sandbox_init` 申请重新接回此链路。子角色只收紧 core、文件尺寸、文件描述符和 CPU 资源限额；这些限额不是操作系统沙箱，也不构成独立系统容器。

`bash Scripts/test-plugin-host.sh --device` 双架构严格编译宿主与资源限额门禁夹具；`bash Scripts/test-plugin-host-108.sh` 验证持续认证通信。测试替身只用于回归，不作为 OS 隔离或生产界面行为的证据。
