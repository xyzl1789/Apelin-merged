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

本机查过：`python3` 有，`radare2 / r2 / rizin / rz-bin / node` 都没有。
所以现在只能存档，不能运行。要用起来需要：

1. **原生 arm64 radare2 6.2.6**（不是 ish 的 musl 版，也不需要 `--without-ptrace-wrap`；
   越狱环境里 ptrace 可用，调试相关能力保留）。构建参数取其 `rea/scripts/build-radare2.sh`：
   `--prefix=... --with-rpath`，自带 capstone v5，不依赖 libuv / OpenSSL，strip 后可执行文件约 9.3MB。
2. **r2ghidra 6.2.6**（必须与 radare2 同版本，`core_ghidra.so` + `r2ghidra_sleigh/` 规格，
   含 AARCH64 / ARM / x86）。没有它则只有 `pdc` 水平伪代码。
3. `R2IDA_DECOMPILER=pdg`、`SLEIGHHOME` 指向规格目录、`R2IDA_R2` 指向原生 r2。

REA 本体（rea-agents 7.0.0）不在此列：它是纯 JS，要求 Node ≥ 24.22.1；
本机没有 Node，且 iOS 上无现成 Node 24 运行时，所以「完整移植 REA」不是一条现实路径。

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