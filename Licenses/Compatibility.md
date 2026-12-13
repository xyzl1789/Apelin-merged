# Dependency license review

Scope: everything `Apelin.app`, `apelind` and the workers link. This is a
source and notice audit, not legal certification.

apelind and apelin-log-reader are libSystem and Foundation
(`Scripts/check-system-only.py`). The app links the UI packages below
(owner, 2026-10-17), all statically; the other third-party code reaches
only the mobile workers, through `Packages/ApelinKit`.
Of them, apelin-diagnostics links icli (and through it
libarchive.xcframework), apelin-agent links kwwk and its tree, and
apelin-environment libgit2 and libarchive. The app ships every notice in
`Licenses.json`, since it is the one place a user reads them.

Rules for what comes next:

- MIT, BSD, ISC, zlib and Apache-2.0 are accepted; the notice ships whole.
- MPL-2.0 is accepted for unmodified files linked into the app; it stays
  file-level copyleft.
- GPL and LGPL are refused, and the refusal is written here. LGPL's
  relinking condition cannot be met by a statically linked, ad-hoc signed
  iOS binary. The collector fails the build on GPL-family text.
- The one way past that rule is a reviewed exception: an entry in
  `review.json` ▸ `gplExceptions` keyed by the notice's id, holding the
  exact text hash the owner read, the package identity and revision for a
  package notice, and who accepted it. A changed text, a moved pin or an
  exception for a notice no longer collected fails the build. Each one has
  a row below saying why.
- Vendored source keeps its upstream `LICENSE` beside it and gets a
  `Licenses/` folder with the same text.
- A prebuilt binary (an XCFramework) is reviewed component by component:
  each component it hides gets a folder under `Licenses/` or a section of
  the package's own `LICENSE`, and the wrapper's revision goes into
  `review.json`'s `binaryRevisions`.
- GPL 例外（2026-11-25，用户要求移植）：`Background/` 的 Immortalizer 适配模块
  是独立 SpringBoard dylib，不链接主 App、apelind 或 worker；遵守 GPL-3.0-or-later，
  保留原作者、固定提交、修改日期、完整许可及对应源码和构建脚本。该例外不放宽
  上述任何链接依赖规则，也不是“分进程就自动免除 GPL”的法律判断。统一许可收集器
  直接读取 `Background/LICENSE`，通过 `standalone/Immortalizer` 的精确文本哈希例外
  进入关于 → 许可证，不把此例外推广到链接库。
- Nothing third-party links into apelind.

| Component | Finding and distribution action |
| --- | --- |
| Luros 安卓开发模块 | 固定上游 `c440cad6527cf8c0ed8834ce7bc82dac0958c478`，MIT，保留 OwnGoal Studio 与 Luros contributors 版权；完整许可在安卓模板源码旁及 `Licenses/LurosAndroid/`。本轮仅选择性接入安卓模块，不引入其他上游功能；源码接入不代表构建或设备验收通过。 |
| Luros 桌宠绘制与独立窗口 | 固定上游 `04b7ef0d88eb61724de28a4502a2b5107149506d` 的 MIT 源码，保留 OwnGoal Studio 与 Luros contributors 署名。完整许可在 `Apelin/PetHUD/LICENSE` 及 `Licenses/LurosPetHUD/`；仅链接应用，未迁入旧同用户控制协议和直接启动器。源码接入不代表独立 HUD 已运行验收。 |
| Ark Pixel Font（中文像素字体） | 固定上游同提交随附的未改动字体，OFL-1.1。完整 TakWolf 署名与许可在 `Licenses/ark-pixel-font/`；只随应用捆绑，不单独售卖、不更改字体或保留名称。许可证通过统一收集器进入离线关于页，字体本体保持上游原始字节。 |
| Apelin | MIT, `LICENSE`. |
| IrisinExternalClient | MIT (OwnGoal Studio), Irisin 4.7.0's client for irisind, vendored as source in `Apelind/Vendor/IrisinExternalClient/` with its `LICENSE` beside it. System libraries only (XPC, CryptoKit); the one outside source apelind compiles, for the session host's install bridge. |
| Irisin signing (`Licenses/IrisinCodeSign`) | MIT (OwnGoal Studio), Irisin's `LdidStyleSignature` and `LdidEntitlements` (revision `a0bd81d5`), vendored as source in `Packages/ApelinFormats/Sources/ApelinCodeSign/` with its `LICENSE` beside it. CryptoKit only. The one signer: linked into apelin-build (product signing) and, through ApelinToolchain, into apelin-environment (the toolchain retarget). |
| libarchive.xcframework 1.0.2 (`ArchiveKit`) | MIT packaging; the static archive holds libarchive (BSD-2-Clause), xz/liblzma (0BSD), zstd's library (BSD-3-Clause) and lz4's library (BSD-2-Clause), all four notices in the package `LICENSE`; zlib, bzip2, iconv and libxml2 come from the SDK. Linked into apelin-environment (SDK archives) through ApelinEnvironment and ApelinFormats, and into apelin-build (the deb writer) through ApelinBuild and ApelinFormats' ApelinDebArchive. The same pin ApelinFormats resolves. |
| libgit2.xcframework 1.0.0 (`GitKit`) | MIT packaging; the static archive is libgit2 1.9.7 (`49e408b3`), **GPLv2 with the linking exception**, with its bundled xdiff (**LGPL-2.1-or-later**), llhttp and sha1dc (MIT) and the rest of libgit2's `COPYING`. HTTPS through the SDK's SecureTransport; SSH runs an `ssh` binary (none is spawned on the device, so HTTPS is the path). **Owner decision 2026-10-17: accepted as a reviewed exception** (`gplExceptions`): the linking exception permits linking the unmodified library into a program distributed under its own terms, and xdiff is recorded as a known, accepted item. Linked only into apelin-environment, a separate mobile process, never into the app or apelind. The notice ships whole twice: the package `LICENSE` and `Licenses/libgit2/` (upstream `COPYING` at the pinned commit). Distributing libgit2 modified, or on its own, would follow the GPLv2 — Apelin does neither. |
| icli 1.0.0 | MIT. Linked into apelin-diagnostics only, with libarchive.xcframework (row above) statically inside IcliKit. Carries the ios-mcp MIT notice (`Licenses/ios-mcp`). |
| kwwk 0.1.164 (2b7cf9c) | MIT。仅链接 apelin-agent。 |
| swift-nio 2.103.0, swift-nio-http2 1.46.1, swift-nio-ssl 2.38.1 | Apache-2.0，保留 NOTICE 文件；swift-nio 内嵌 llhttp 采用 MIT。 |
| BoringSSL (swift-nio-ssl, 817ab07) | OpenSSL and SSLeay licences with ISC for new code, MIT for fiat; `Licenses/BoringSSL`. Compiled into apelin-agent. |
| swift-crypto 5.2.0 | Apache-2.0，保留 NOTICE。在 Apple 平台使用 CryptoKit，不编译其自带的 BoringSSL 和 XKCP。 |
| swift-asn1, swift-atomics, swift-collections, swift-system, swift-argument-parser | Apache-2.0（Swift 的运行库例外）。swift-system 另含 MIT 许可的 liburing 头文件，仅用于 Linux 构建。Argument Parser 只是 icli 命令行目标的锁定项，本应用构建的产品不链接它。 |
| libwebp 1.4.2, libpng 1.6.46, zlib 1.3.3, Cstb 1.0.6 | 分别采用 BSD-3-Clause、libpng 许可 v2、Zlib、MIT 或公有领域。libpng 的 `contrib/gregbook` 为 GPL 许可且不参与编译（清单排除 `contrib`）；`excludedPaths` 将其排除在许可收集清单外。 |
| DisplayLink 3.0.1, ListViewKit 4.12.0, Litext 3.8.1 (Litext, LitextAnimation), LRUCache 1.3.0 | MIT。仅应用使用。 |
| MarkdownView 4.9.1 (MarkdownView, MarkdownParser) | MIT；其 `LICENSE` 同时保留 swift-markdown-ui 的 MIT 声明。仅应用使用。 |
| SwiftMath 1.8.0 | MIT (Computer Inspirations), and MathChat's MIT for the font metric plists. App only, through MarkdownView. Its twelve math fonts ship whole, each with a `Licenses/font-*` folder: the copyright from the font's own name table, then the license. Asana, Euler, Fira, Garamond, KpMath Light and Sans, Lete Sans, Libertinus and Noto Sans Math are OFL-1.1. XITS is the STIX OFL-1.1 licence. Latin Modern Math and TeX Gyre Termes Math are the GUST Font License (LPPL-1.3c with a renaming request, which shipping them unmodified meets). |
| swift-cmark 0.9.0 (cmark-gfm) | BSD-2-Clause, with MIT for houdini, buffer and the utf8proc-derived utf8.c; the whole `COPYING` ships. Its CC-BY-SA spec and BSD-2-Clause tests are not compiled. App only, through MarkdownView. |
| Runestone (vendored, `Packages/Runestone`) | MIT. simonbs/Runestone 0.5.2 (`Licenses/Runestone`, the package's `LICENSE`), the Tree-sitter runtime (`Licenses/tree-sitter`) and TreeSitterLanguages' queries and indentation rules (`Licenses/TreeSitterLanguages`), from source, by way of Irisin's vendored copy; README.md there names every origin and change. Owner decision 2026-10-17: only the grammars Apelin highlights are kept, every other one Runestone.xcframework carried is dropped, and the xcframework with them. App only. |
| tree-sitter grammars in Runestone | MIT, each with its upstream `LICENSE` beside its source and a `Licenses/tree-sitter-<name>` folder holding the same text (`make check` compares them). From Runestone.xcframework 2688e46's vendored set: Bash, C, C++, JSON, Markdown and Markdown inline, Python, Ruby, Swift and YAML, each checked against its upstream's licence history. Added: Objective-C (tree-sitter-grammars/tree-sitter-objc 3.0.2), XML (tree-sitter-grammars/tree-sitter-xml 0.7.0) and Make (tree-sitter-grammars/tree-sitter-make 1.1.1), MIT since each one's first commit. Dropped with the xcframework (2026-10-17), and their folders with them: Astro, Comment, C#, CSS, Elixir (Apache-2.0, and its NOTICE), Elm, Go, Haskell (and nvim-treesitter's Apache-2.0 query header), HTML, Java, JavaScript, JSDoc, JSON5, Julia, LaTeX, Lua, OCaml, Perl, PHP, R, Regex, Rust, SCSS, SQL, Svelte, TOML, TypeScript and TSX. Lua's missing licence is no longer a question: it is not shipped. |
| libghostty-spm 2.2.2026120701 (GhosttyTerminal, GhosttyTheme; 54ceb73) | MIT 包装；检出目录保留 bash-preexec 及 iTerm2 配色方案的 MIT 许可。Shell 集成为该包自行实现的 MIT 版本，并非 Ghostty 的 GPLv3 脚本，包内 `check-licenses.sh` 对此设门禁。GhosttyKit.xcframework 提供由 Ghostty e92100b9874c 构建的静态 `libghostty.a`；沿用上游对其成员和字符串的审查记录，包含 Ghostty（MIT）和 FreeType 2.13.2（从 FTL 或 GPLv2 中选择 **FTL**，许可首行保留二进制分发署名，不随包分发双许可选择文件 `LICENSE.TXT`）。另含 Oniguruma 6.9.9（BSD-2-Clause）、libpng 1.6.43、zlib 1.3.1、Wuffs 0.4（Apache-2.0 或 MIT）、simdutf 9.0.0（Apache-2.0 或 MIT）、Highway 1.2.0（Apache-2.0 或 BSD-3-Clause）、stb_image（MIT 或 Unlicense）、libxev、zig-objc、uucode（MIT，数据采用 Unicode-3.0）、JetBrains Mono（OFL-1.1）、Symbols Nerd Font 3.4.0（MIT）、Zig 0.17.1 运行库（MIT）及 libc++ 头文件（Apache-2.0，含 LLVM 例外）；各组件保留 `Licenses/ghostty-*` 声明。**z2d 0.13.2（8787d71bac42）采用 MPL-2.0，沿用 2026-10-17 的精确审查例外**（`gplExceptions` 绑定许可文本哈希及 libghostty-spm 提交）。z2d 保持未修改，仅静态链接应用；正文中的 GPL 家族表述只是 MPL-2.0 第 1.12 节对 Secondary License 的定义。声明按第 3.2 节保留上游仓库及提交作为源码位置。Symbols Nerd Font 的各字形集按 Nerd Fonts 3.4.0 的 `license-audit.md` 各设 `Licenses/ghostty-nerd-fonts-*`：Codicons 为 CC-BY-4.0；Font Awesome 字体、Pomicons、Weather Icons 为 OFL-1.1；Material Design Icons 为 Apache-2.0；Devicons、Font Awesome Extension、IEC Power Symbols、Seti-UI、Nerd Fonts 原创字形、Octicons、Powerline Extra Symbols、Powerline Symbols 为 MIT；Font Logos 为 Unlicense。包装提交记录于 `binaryRevisions`；仅应用使用，本机未重新审查下载后二进制。 |
| SPIndicator 1.6.5, AlertController 3.0.1, Then 3.0.0, SnapKit 6.0.0, SwifterSwift 8.0.0, Dog 0.1.2 | MIT. The wheels the sibling apps share (owner, 2026-10-17). App only, static; SnapKit's `SnapKit-Dynamic` product is not linked. |

| ScrubberKit 0.2.0 (b69932d), SwiftSoup 2.15.0, Turndown | MIT, each full notice bundled. App only. ScrubberKit is FlowDown's webpage importer; it replaces a new, handwritten HTML extraction and conversion pipeline. Its SwiftSoup parser and bundled Turndown scripts preserve that import behavior. No dependency is added to the daemon or workers. |
