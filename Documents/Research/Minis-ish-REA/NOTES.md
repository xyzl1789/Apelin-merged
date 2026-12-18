# minis-ish / REA：可取走的部分

来源：<https://github.com/doimty/minis-ish>（分支 `main`，抓取于 2026-12-18）
许可：`rea/` 目录及其下文件为 **MIT**（见同目录 `LICENSE`）；仓库主体为 GPL-3.0，
与本目录并列的 AOJIT / ish 部分不在此处，也未取用。

| 文件 | 行数 | 用途 |
| --- | --- | --- |
| `r2_ida_mcp.py` | 667 | 把 radare2 伪装成 ida-pro-mcp 2.x 的 database supervisor，暴露 15 个分析工具 |
| `hidden-tools.txt` | 46 | 在受限主机上「必然失败所以不广告」的工具清单，分 8 组并写明原因 |
| `LICENSE` | 22 | `rea/` 的 MIT 原文，随文件保留 |

## r2_ida_mcp.py 为什么值得留下

不依赖 ish、Alpine、musl 或 Minis：纯标准库 Python，靠 `r2 -q0` 管道（r2pipe 协议）
驱动 radare2，只读 `ij / aflj / izj / iSSj / afij / pdfj / axffj / axtj` 的 JSON 输出；
伪代码默认 `pdg`（r2ghidra），失败、无输出或挂掉时自动回落 `pdc`，并在结果开头注明原因。

工具：`idb_open`、`idb_list`、`idb_close`、`server_health`、`list_funcs`、
`lookup_funcs`、`find_regex`、`decompile`、`disasm`、`callees`、`xrefs_to`、
`callgraph`、`survey_binary`、`string_at`。

它实现的是**协议形状**（ida-pro-mcp 2.x），所以任何吃这套协议的 MCP 客户端都能直接用；
换掉后端只需改 `R2IDA_R2` 环境变量。

## 用起来还缺什么

本项目的原生逆向分析扩展已经把 **radare2 6.2.6 + r2ghidra 6.2.6** 静态编进
`xyzl-reverse-worker`（源码在 `build/reverse-analysis/distribution/native-v2/<arch>/deps/`），
版本与这份脚本要求的一致。缺的不是引擎，而是一个**独立的 `r2` 命令行**：
`r2_ida_mcp.py` 走的是 `r2 -q0` 的进程管道，worker 里的库不能被 Python 这样驱动。

所以要用起来只有一步：在设备上用同一份 6.2.6 源码编一个 arm64e 的 `radare2` CLI
（`--with-rpath`，自带 capstone v5，不依赖 libuv / OpenSSL；越狱环境 ptrace 可用，
无需 `--without-ptrace-wrap`），然后：

1. `R2IDA_R2` 指向它；
2. `R2IDA_DECOMPILER=pdg`，`SLEIGHHOME` 指向 r2ghidra 的 `sleigh/` 规格目录
   （已在 `native-v2/<arch>/runtime/sleigh/`，含 AARCH64 等）；
3. `python3` 已有。

REA 本体（rea-agents 7.0.0）不在此列：纯 JS，要求 Node ≥ 24.22.1；
本机没有 Node，iOS 上也没有现成的 Node 24 运行时，所以「完整移植 REA」不是一条现实路径。

## 与现有扩展的关系

底座是同一个引擎，差别只在包装：

| | 本项目扩展 | REA / `r2_ida_mcp.py` |
| --- | --- | --- |
| 引擎 | radare2 6.2.6 + r2ghidra 6.2.6 | 相同 |
| 工具面 | `analyze_functions`、`analyze_cfg`、`analyze_references`、`decompile_function`、`dump_objc_headers` | 15 个：函数分页、按名/地址解析、字符串正则、反汇编、callees、xrefs、callgraph、函数档案、字节查询 |
| 传输 | worker 自有协议 | MCP（ida-pro-mcp 2.x 形状） |

## 关于「还原出插件代码」

iOS 插件是 Objective-C dylib，类名、方法签名、属性、selector 本来就以完整元数据躺在
`__objc_*` 段里。任何工具（class-dump、otool、Ghidra、r2）都能把这些读出来，
再配上反编译伪代码，观感就非常接近「原始工程」。这不是 REA 的能力，是 ObjC 元数据本身。
它真正的增量是**编排**：把「打开二进制 → 列函数 → 逐个取伪代码/xref/callees → 汇总成档案」
做成一条 agent 可批量驱动的流水线（`survey_binary`、函数档案、callgraph），
省掉逐个函数手工调工具的往返。

## 结论

- 底层分析能力：本项目原有的原生 Ghidra 引擎（函数发现、CFG、xrefs、伪代码、ObjC 头导出）更强，无需替换。
- 这一份的价值在第二引擎（r2 的段读取、字节搜索、`wx` 打补丁）与「按环境裁剪工具集」的方法论。
- 需要时按上面三步装原生 r2，直接接这份 MIT 脚本；不要走 ish 路线（AOT-only，自装程序大多跑不起来）。