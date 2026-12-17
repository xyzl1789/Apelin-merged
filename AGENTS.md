# Apelin — Agent Notes

An on-device IDE where an agent writes, builds and installs tweaks, for
jailbroken iOS 16.0+ — roothide and rootless bootstraps both. **iOS only**: there is no Mac Catalyst build and no
macOS product. The app runs as `mobile`; with the privileged backend, the
bundled `apelind` LaunchDaemon does the privileged half as root. Without that
backend, the app still works under its own OS permissions.

The single idea the design hangs off: **apelind is a session host** — the
launchd job is a thin, authenticated proxy that launchd starts on demand, whatever
must outlive the app with unbounded memory lives in a child launchd never
sized, and nothing on the wire is a command. The child is `apelind-session`,
the same executable in session mode; the workers are its children.

## Hard rules

- **The checklist comes before the code.** `CHECKLIST.md` is every one-time
  decision this repo has to make. No code is written until every box is
  ticked and `make check` passes `Scripts/check-checklist.sh`, which runs
  first and lists what is still open. An agent starting here works through
  it top to bottom and ticks a box only after doing or deciding the thing;
  one that does not apply is ticked with the reason beside it. The file
  stays, ticked: it is the record of what was decided. **A `make check` that
  cannot run is not a closed gate.** Where the environment has no way to run
  it — no `make`, no Xcode, a script or tool it calls absent, a device that
  cannot build this app at all — an agent still changes code, cautiously:
  keep the change small enough to review by eye, read the rule in this file
  that it touches, run whatever checks do exist (`Scripts/*.py`, a grep, a
  syntax parse), and say in its reply that `make check` did not run and is
  still owed to the first environment that can. It ticks no box, lowers no
  check and skips no rule because the gate could not run.
- **One app, several wrappers, and the backend is resolved at runtime.** Never a
  build flag, never a compilation condition, never a per-packaging source
  variant. The handshake with the daemon is the only honest answer to "am I
  privileged", and it carries the install root rather than a boolean beside it.
- **The daemon's absence is never surfaced as an error.** A miss means launchd
  has not started it yet. Keep retrying, keep saying *Connecting…*, and fall
  back only after a grace period measured as a duration from the first miss —
  not a timeout, not a count of attempts. apelind is on-demand, never
  `KeepAlive` or `RunAtLoad`: it stays up while it has work — a build, an
  environment task, a PTY, an agent session, an install, a connected app —
  and exits only after it has been idle with none of them. Task records are
  on disk before it exits; the next launch resumes them.
- **Peer authentication happens before the first request is decoded.** Audit
  token, euid 0 or 501, the client entitlement and `no-sandbox`, then the
  executable on disk (root-owned, not group/world writable). Require
  `platform-application` only if the app actually carries it — match both
  sides.
- **No install prefix is written in Swift.** Derive it from the daemon's own
  `proc_pidpath`; anything that needs it asks the daemon. Packaging fails on
  `libvroot` in the app, daemon or helper.
- **A build's package is a deb unless the project's description asks for an
  `.ipa`.** `package.format` is `deb` (absent, the default) or `ipa`; an
  `ipa` project builds one app and `IPAPackager` writes `Payload/<name>.app/`
  zipped, the bytes the `sign` step left, read back with libarchive before
  it is recorded (`format: "ipa"`). An `.ipa` carries the app's extensions:
  each `appex` product the build made goes in at
  `Payload/<name>.app/PlugIns/<extension>.appex`, the one place iOS loads a
  widget, a share sheet or any other extension from, and the packager
  refuses one whose `Info.plist` names no executable it holds, no
  `NSExtensionPointIdentifier`, or an identifier not under the app's. An
  `.ipa` installs as an app, never as a
  package: `installPackage` on an ipa artifact unpacks it inside the host,
  copies its one `Payload/*.app` under `<install root>/Applications`, signs
  every Mach-O with the bootstrap's `ldid`, registers it with `uicache`, and
  keeps the bundle in the installation record so a removal unregisters and
  deletes it. dpkg and irisind never see one, no package repository takes
  one, and the Distribute… page offers Share `.ipa` alone. The two formats
  are never one renamed into the other, and a deb keeps every check it had.
- **A Swift module is the project's own sources, never a resolution.** A
  package a project vendors is a folder of the project: `swiftModules` names
  each module's `.swift` files and the modules it imports, the build compiles
  one `.swiftmodule` and one object per module per architecture with the
  project's own `swiftc`, and a product compiles against and links the modules
  it names together with the ones those import. SwiftPM never runs, no
  `Package.swift` is read, nothing is fetched and no lockfile or package cache
  exists — so a vendored module's resources and `Bundle.module` are out of
  scope, and a missing dependency is a project that must vendor it, never a
  network call. A module's dependencies are built before it, a cycle is
  refused, and its declaration is in the build digest while its files are
  sources like any other.
- **roothide is recognised by the process's own path** (`RoothideRoot`,
  libroothide's own name rule), never by loading libroothide through the
  `.jbroot` link, which is not promised, and never by falling back to
  "`/var/jb`, so rootless". The daemon's `hello` stays the authority on the
  install root.
- **Every path is canonicalised before a decision is made about it.**
  `realpath(3)` first, then compare components; reject an embedded NUL first.
- **A recursive `rm` never runs on an unchecked variable.** An empty one
  makes the path `/`, which on roothide is the bootstrap's root, and a
  maintainer script runs as root. Apelin's scripts, the
  `update-repository.sh` it writes into a user's package repository and the
  scripts the agent's skills hand out spell each variable in a recursive
  `rm` `${name:?}` (`$${name:?}` in a Makefile), so the shell stops before
  the command runs; `make check` runs `Scripts/check-shell-deletes.py`. The
  agent is told the same in the prompt's `# Working`, and the
  apelin-external-build skill's script starts by checking every variable
  Apelin sets (`$APELIN_PREFIX` set and empty on roothide), which
  `EmptyVariableGuardTests` runs with them missing, empty and set.
- **Start `ExecutableWatch` once, early in `didFinishLaunching`.** When the
  opened executable loses its last hard link, offer Later or Quit with wording
  covering both update and removal. Keep the registration-time check and the
  cancellation guard; the callback runs once on the main queue. Do not watch
  daemons: postinst restarts them after unpacking finishes. Omit this watch
  for a self-updating installer whose helper owns completion and exit.
- **The app never calls `exit` from the foreground.** A screen that vanishes
  reads as a crash. Quit, and any other exit the app chooses, is
  `QuietExit.run`: leave for the home screen, wait for the animation, run the
  cleanup `exit` would skip, then exit.
- **The app's data folder is `~/Documents/wiki.qaq.apelin` in mobile's
  home, and the package makes it.** Mobile's home is `<jbroot>/var/mobile`
  on roothide and `/var/mobile` on rootless, shared with every app without
  a container. Anything the app keeps there goes in a folder named
  for its bundle id, the isolation a container would give, inside a
  `Documents` mobile owns, which a container would have had too. The postinst
  (dpkg, as root) makes each missing level — home, `Documents`, the folder —
  and hands it to mobile on its own, leaves a level that exists alone, and
  never follows a symlink. Never `mkdir -p` as root: it leaves every level
  above the last one root's, and Irisin 4.3.4–4.5.25 left a roothide
  bootstrap's `Documents` root's that way, so no other app without a
  container could make anything there. The app reckons mobile's home off
  its own bundle's path, as the session host does off its own
  (`RoothideRoot.mobileHome`), never from `NSHomeDirectory()`: on roothide
  that is the system's `/var/mobile`, and on rootless uicache and Irisin's
  registration (IcliKit's) give an app without `no-container` a data
  container and make it the app's home. The app's preferences, saved state
  and `tmp` live in that container; its data never does. 0.3.5 and earlier
  kept the data folder there on rootless — no project listed, no project
  link opened, every project's conversations taken at each launch for a
  deleted project's (#37) — so at launch, before anything reads the data
  folder, `ContainerDataFolder` moves `<container>/Documents/wiki.qaq.apelin`
  into mobile's (rootless only, and only while the two differ). Each
  regular file goes to the same path by a rename, never copied or deleted;
  where mobile's has a file of that name, the newer by modification time
  stays there and the older goes aside, by `RENAME_SWAP` when the
  container's is the newer; memories merge by ID through `MemoryStore`,
  mobile's text winning. A link on either side, a special file, a clash
  with a folder or a link, and `console/running/` (it would run again)
  stay put; a folder is made in mobile's only for a file that lands in it,
  never through a link. The container's folder is then renamed
  `wiki.qaq.apelin.migrated` (a stamp after it when that is taken), keeping
  what stayed and every older copy, so a later launch finds nothing to do;
  the journal lists each path. Preferences need nothing: they stay in the
  container, where the app still reads them. Tested by
  `Tests/ChatTranscript/ContainerDataFolderCheck.swift`.
- **A cold launch starts with no saved scenes.** `main.swift` deletes this
  bundle's `Library/Saved Application State/<id>.savedState` before
  `UIApplicationMain`. UIKit reads that archive before any scene delegate
  runs; leftover sessions from a previous UI framework or Info.plist restore
  the old delegate. Background resumes do not run `main`. Preferences stay.
  The app delegate is not `@main`.
- **The app icon is never looked up by name.** An Icon Composer icon leaves
  `AppIcon` in the catalogue as an image stack with no bitmap, and on iOS 26
  `UIImage(named: "AppIcon")` aborts inside UIKit rather than returning nil.
  In-app uses draw the `AppIconMark` image set. Another app's icon comes
  from IconServices, then from its `CFBundleIconFiles` names read as files
  with `UIImage(contentsOfFile:)`, never `UIImage(named:in:)`.
- **The app icon is three JPEGs in `AppIcon.appiconset`.** An Icon Composer
  `.icon` compiles to six 1024×1024 lossless renders (any, dark, tinted, for
  phone and again for pad) — megabytes no build setting removes. The `.icon`
  is the source, in `Documents/Icon/` and in no target; the skill's
  `scripts/render-app-icon.py` writes the icon set from it, and runs again
  after every edit. `AppIconMark` is the any and dark renders scaled to
  88 pt (JPEG, 1x–3x, `sips -Z`), made again with them. Test a changed icon on a device with the package removed
  first: installing over it can leave IconServices drawing the cached icon.
  Opaque image sets may be JPEG too; transparent ones stay PNG. Never reduce
  colours to save space.
- **A control with no text has no name.** Every icon-only button, bar button
  item and invisible button over a row gets an `accessibilityLabel` when it
  is written, not in a pass afterwards. The trait already says "button".
  Set the label beside the state it describes, or it goes stale: a
  pause/resume button labelled once at construction lies for half its life.
- **A label on a container UIKit does not treat as an element is never
  read.** A `UIView`, `UITableViewCell` or `UICollectionViewCell` with
  subviews is not an accessibility element, so the sentence `configure`
  assembles is walked past and the subviews are read instead, one stop each,
  with the drawn separators spoken. Set `isAccessibilityElement = true` on
  any cell or view that labels itself; `make check` runs
  `Scripts/check-accessibility.py`, which fails on a label that nothing can
  reach. A row that joins several labels puts the figure that changes in
  `accessibilityValue`, so a live sample re-announces the number without
  repeating the name. Setting the flag hides the subviews, so a row that
  owns a button — menu accessory, disclosure, checkbox — gives each one an
  `accessibilityCustomAction` or keeps the flag off and labels the subviews
  instead. Decide which before setting it; do not copy the neighbouring
  cell, which may be unreachable itself.
- **State that is only drawn is not spoken.** A checkmark, a tick, a
  selected card, a progress fill: `accessibilityValue` or a trait
  (`.selected`, `.isHeader`), never prose bolted onto the label. And a label
  that repeats what VoiceOver already reads is a regression — a
  `UIListContentConfiguration` row reads "title, value" already, a `UISwitch`
  supplies its own on/off, and a titled `UIAction` is already named.
- **Accessibility is semantics, never behaviour.** No
  `UIAccessibility.post(.layoutChanged)` on a routine view swap: it steals
  focus, and on a live-sampling screen it does so on every sample. No custom
  action that duplicates one the rotor already offers. Announce an event the
  user cannot see; nothing else.
- **Reading another app's bundle or container takes
  `com.apple.private.security.storage.AppBundles` and `.AppDataContainers`
  beside `no-sandbox`**, on the app and on the daemon; `no-sandbox` alone
  does not open them on every platform.
- **CI builds; Release publishes what CI built.** `ci.yml` compiles, packages
  and verifies on every push and pull request, and keeps `build/Packages/` as
  the artifact `<app>-<sha>` for thirty days. `release.yml` runs on the tag,
  compiles nothing, waits for that commit's CI run, refuses to publish unless
  it passed, and ships the bytes CI verified. Never rebuild at tag time: a
  second build is a different build number, a different runner image and
  bytes no test ever ran against. The workflow stays named `Release` —
  `pages.yml` watches for it. Tag a commit only after its CI run passed.
- **The release notes are a file in the repo**, `<docs>/Releases/<version>.md`,
  written before the tag. One headline sentence saying what this release
  does, one bullet per user-visible change in the user's words with the
  symptom first, and a closing line naming the package to choose and
  `SHA256SUMS`. No commit shas, no internal names, no `--generate-notes`
  compare link — that tells a user nothing they could not already read.
- **A crash is read before anything is changed.** Keep the dSYM of every
  build installed on a device, match it to the report's image UUID
  (`dwarfdump --uuid`), and symbolicate with `atos -o <dSYM DWARF> -l
  0x100000000 <0x100000000 + imageOffset>` before guessing at a cause.
- **Every path launchd opens names its root.** Roothide's launchctl puts the
  bootstrap root in front of the program, `WatchPaths`, `QueueDirectories`,
  `Standard*Path` and the other paths launchd reads, unless one starts with
  `/rootfs/`; rootless's passes them through. A bootstrap path is spelled
  `@PREFIX@/…`, a system one `@ROOTFS@/…` (the packager writes `/rootfs` for
  roothide, nothing for rootless). `Scripts/check-launchd-paths.py` fails
  `make check` on a bare one; a plist without such keys needs neither.
- **One saved entry that does not read never costs the others.** A list
  kept on disk and written back is read one element at a time
  (`PreservedList` in ApelinCore: what does not decode is kept and written
  back as it was), a folder of records is read per file, and a file that
  does not read at all is set aside (`UnreadableFile.setAside`) — never
  replaced by an empty state the next save makes permanent, and never a
  reason to delete what the record named (the SDK sweep counts every record
  file, readable or not). `make check` runs `Scripts/check-persisted-reads.py`,
  which fails on a bare `try` read inside a `map`/`compactMap`/`flatMap`/
  `forEach` walk and on a `try?` decode that falls back to `[]`, `[:]` or an
  empty value; `// persisted-read: <why>` on or above the line passes data
  that is never written back. Issue #33 lost every chat to one cut-short
  file; the audit after it found the toolchain registry, the SDK sweep, the
  artifact registry, the approval ledger, the git credential list, the
  symbol index and the notice marks the same way.
- **No absolute path under the bootstrap root outlives the boot.** roothide
  renames `.jbroot-<id>` on a reboot. A path a record keeps is taken
  through `BootstrapRootPath.rebased` (only the root's name changes, so two
  readers get the same string) wherever it is read — toolchain and SDK
  records, the host's and the build's artifact records —, and a name made
  from a path (a backup's key) is made from the part below the root
  (`BootstrapRootPath.belowRoot`). A new record with a path takes the same
  care, or keeps the path relative (issue #34).
- **Versions and the deployment target live in `Configuration/*.xcconfig`
  only.** `make check` rejects either in `project.pbxproj`.
- **No project generators.** `project.pbxproj` is hand-written; `objectVersion`
  is pinned and `make check` fails when Xcode rewrites it.
- **Name no specific package manager.** README, these notes and script
  messages say "your preferred package manager".
- **No Swift file names the SDK's XPC constant macros.** They come from
  `Shared/XPCShim` through `AppXPC`; naming them in Swift links a dylib that
  iOS 15 does not have. `make check` greps for them.
- **No SF Symbol newer than `IPHONEOS_DEPLOYMENT_TARGET`.** It draws nothing on
  the floor and warns nowhere. `make check` checks it against CoreGlyphs.
- **No new dependency without a reason that survives the ladder**: what it
  replaces, and why the hand-written version would be worse rather than merely
  longer. Nothing third-party links into the daemon.
- **The Licenses screen is generated, not written.** The app target's
  **Collect Licenses** build phase runs `Scripts/collect-licenses.py`, which
  writes `Licenses.json` into the app bundle from the repository `LICENSE`,
  every pin in `Package.resolved` (checkouts and binary artifacts, nested
  notices included) and any vendored source. A pin with no notice or
  GPL-family text fails the build. Vendored code keeps its upstream `LICENSE`
  beside it and its header on each file; MIT / BSD / Apache only. `make check`
  requires the phase, the packager requires the file. Read the generated list
  添加依赖后要阅读生成的许可清单。固定到正式发行版的依赖优先使用
  `Package.resolved` 中的版本；只有 revision pin 没有版本号时，才使用依赖
  自身声明的版本（`Licenses/review.json` 中的 `statedVersions`，例如 kwwk）。
  应用只从此清单显示依赖版本（`LinkedPackage`）：Model Providers 页脚显示
  "Currently using kwwk 0.1.138."，与同一构建中的 worker 实际链接版本一致，
  不在源码中手动维护版本号。
- **No absolute build path in a shipped binary.** `#file` is concise
  (`SWIFT_UPCOMING_FEATURE_CONCISE_MAGIC_FILE`, prefix maps in `Base.xcconfig`);
  the packager greps every binary for the repository root and fails on a hit.
- **User-facing text is a `String.LocalizationValue` spelled out in English**,
  resolved against `Localizable.xcstrings`. No `NSLocalizedString`, no
  `SHOUTING_KEY` identifiers; `make check` greps for both. Pick one catalogue
  discipline and keep it: compiler `.stringsdata` with no `extractionState`,
  or unseen keys kept as `manual` and pruned by hand.
- **No key Xcode marked stale survives a build.** `make check` runs
  `Scripts/check-stale-strings.py`, which refuses `extractionState: stale` and
  ignores `manual`. The marker is written during an ordinary build, into a
  file too large to read, and otherwise rides into a commit as one green line.
- **Stale does not mean dead — never bulk-delete a stale key.** The extractor
  reports on the target it just built, so an iOS build marks every
  macOS-only and visionOS-only string stale while all of them are live; so is
  a key reached by interpolation or named in a xib. `Scripts/prune-xcstrings.py`
  therefore keeps what it cannot find, as `manual`, and prints it as an orphan
  candidate. Pass every target's sources. `--delete-orphans` is opt-in and is
  for a single-target app only: with a root missing it takes live strings and
  all of their translations out in one commit.
- **Apelin's own classes are open to hooks** (owner, 2026-11-04). Every
  `func`, `var` and `subscript` of a class this repository declares, or of an
  extension of one, is `@objc dynamic`, statics and private ones included,
  wherever Objective-C can represent it, so a tweak that replaces it with
  `MSHookMessageEx` or `method_setImplementation` is reached from Swift's own
  calls too: `@objc` alone lets Swift call the body directly, and only
  `dynamic` sends those calls through `objc_msgSend`. An override of our own
  member in a `final` class takes `dynamic` as well; an override of an Apple or
  third-party method is reached that way already and takes nothing. Left
  plain: structs, enums, actors, protocols, generic classes, `let`s,
  initializers, property-wrapped and `@Observable` members, a signature
  Objective-C cannot represent, an extension of a type we do not own (its
  category method could take a system selector), an `async` method (Swift
  calls an `@objc dynamic` one through its completion-handler thunk in a new
  task, so the caller's cancellation and task-locals stop reaching the body),
  a stored buffer grown by appends in place (each access through the
  runtime copies it), and anything with `Data` in its signature, closures
  included: on an older iOS the bridge back to `Data` leaves an object in the
  autorelease pool that holds the bytes until the pool drains, which took
  unpacking a toolchain to 5.5 GB (Gotchas ▸ `Data` through an `@objc`
  thunk). `make check` runs `Scripts/check-objc-data.py`, and no comment
  passes it. No selector takes a name the runtime, ARC or UIKit calls
  by itself: `load`, `initialize`, `alloc`, `new`, `copy`, `mutableCopy`,
  `dealloc`, `retain`, `release`, `autorelease`, `class`, `self`, `hash`,
  `isEqual:`, `zone`, `description` that is not an override,
  `respondsToSelector:` and the forwarding and resolving methods; a method or
  getter in the alloc, new, copy, mutableCopy or init family that is no
  initializer, which ARC reads as returning a retained object; on a responder,
  an edit action `UIResponder.h` declares (`cut:`, `copy:`, `paste:`,
  `delete:`, `select:`, `find:`, `rename:`, …), which UIKit's edit menus would
  offer and call with the menu as the argument; and a selector, public or
  private, the Apple superclasses already answer, which Swift catches only when
  a header declares it. Such a member keeps its Swift name and takes
  `@objc(apelin_<name>)`; two that would share a selector each name theirs.
  After adding classes or members, build and run
  `Scripts/audit-objc-selectors.sh <products folder>` (`$(DERIVED_DATA)/Build/Products/Release-iphoneos`):
  it reads the selectors of every class of ours in the built app, extension,
  daemon and workers, compares them with what the Apple superclasses answer
  at run time (a Mac Catalyst probe), and reports each collision, forbidden
  name, optional delegate method answered by accident and plain override in a
  final class; fix them, or list one kept on purpose in its `ACCEPTED` with the
  reason, before committing.
- **A model finds its catalog entry by id, and by the name the catalog gives
  it.** kwwk files the model a relay serves as `cn:deepseek-v4.1-flash` under
  `deepseek-flash` and spells it "DeepSeek V4.1 Flash", so the lookup
  (`ModelIdentity`, `ModelCatalogIndex`) tries the name as an id first and then
  as a name with every break written one way (`deepseek v4.1 flash`). A stretch
  from the middle of a word still matches nothing (`v4.1` alone is not a
  model), and nothing is ever renamed: the endpoint's own id stays what the
  pickers and the provider page show, and the catalog only supplies the window,
  the reply ceiling, images and thinking levels — the entry a model was read as
  is named, with those figures, in Settings ▸ Models ▸ that model.
- **models.dev's catalog is a file in this repository, not a download.**
  `.github/workflows/model-catalog.yml` reads `https://models.dev/api.json`
  every day at 12:00 UTC (20:00 Asia/Shanghai), trims it with
  `Scripts/refresh-models-dev.py` to the fields `ModelDataSnapshot` keeps, and
  commits `Apelin/Resources/models.dev.json` only when a model's figures
  changed — that commit's `generatedAt` is the stamp the app measures a week
  from. The app ships the file, writes it into
  `~/Documents/wiki.qaq.apelin/ModelData/models.json` on the first launch (the
  one file the agent reads), and replaces it once its copy is a week old
  (`ModelDataRefresh`): this repository's copy through jsDelivr first, which
  answers where models.dev does not, then models.dev itself. There is no page
  for it — it updates itself, and the page that had the buttons aborted inside
  UIKit's reconfigure when its second update arrived.

- **The composer opens its model sheet before asking the worker.** Saved
  enabled IDs (or the last in-memory account answer for those same IDs) are
  previews only: rows stay disabled until a fresh account read supplies their
  context windows and sign-in status. `SharedModelLoad` joins the automatic
  selection check and the picker while a read is in flight; cancelling one
  waiter leaves the other intact, and an older answer never replaces a newer
  key's preview. The composer requests `agentAccountList` with
  `onlyExtraModels: true` and `EnabledModels.selectedModelIDs()`; settings and
  onboarding keep the full default request. `ProviderModels.catalogFacts`
  reads both reasoning levels and capabilities in one batch, with one snapshot
  file check per account. Catalog matching precedence is unchanged. Logs under
  `ModelPicker`, `Accounts` and `ModelCatalog` separate the request, aggregation
  and cold-index timings, without credentials. `Tests/ModelPicker/SharedModelLoadCheck.swift`
  is a Foundation-only executable, run by `Scripts/test-chat-transcript.sh`
  in CI; on-device it can be compiled with `SharedModelLoad.swift`, signed and
  run independently. UI presentation, dismissal, retry and small-window model
  switching still require testing the built app.

## Decisions

What `CHECKLIST.md` asked to be written down, and where the answer lives.

- **The wire** (`Packages/ApelinKit/Sources/ApelinProtocol`) is a closed
  list of operations, `AppOperation`, and none of them is `exec(path, argv)`:
  `hello` (answered by apelind itself with the install root it derived from
  its own path, its protocol version and the operation list);
  `toolchainStatus`, `toolchainCatalog`, `toolchainSetup`, `toolchainRemove`,
  `toolchainSelfTest`, `toolchainSetDefault`; `sdkList`,
  `sdkImport`, `sdkRemove`; `environmentAttach`, `environmentCancel`;
  `androidStatus`, `androidCatalog`, `androidInstall`, `androidRemove`,
  `androidSelfTest`, `androidDevices`, `androidPair`, `androidConnect`,
  `androidInstallAPK`, `androidLogcat`, `androidKeystoreList`, `androidKeystoreCreate`,
  `androidSetDefaults`, `androidLocalRuntimeStatus`, `androidLocalRuntimeControl`,
  `androidLocalRuntimeImport`（环境域、目前仅主应用；安装／移除／自检／导入为任务，
  其他转发环境 worker；未加入 agentOperations，不复用旧审批扩大授权）；
  `extensionList`, `projectCreate`, `projectCheck`, `projectRename`,
  `projectConfigureObfuscation`（仅应用手工设置页，工作进程无权调用）, `projectDelete`; `buildStart`,
  `buildAttach`, `buildCancel`; `installPackage`, `removePackage`,
  `installationList`, `respring`, `approvalDigestState`;
  `fileRead`, `protectedEditOpen`, `protectedEditCommit`; `ptyOpen`,
  `ptyAttach`, `ptyResize`, `ptyClose`; `logStream`, `crashList`,
  `crashOpen`, `crashSymbolicate`; `confirmLoaded`, `confirmLoadedAttach`, `confirmLoadedCancel`, `captureScreen`,
  `readUITree`, `uiAction`; `agentOpen`, `agentPrompt`, `agentSteer`,
  `agentAbort`, `agentCompact`, `agentApprove`, `agentAttach`, `agentList`, `agentClose`, `agentDelegation`,
  `agentSetTitle`（仅主应用更新展示标题，UUID 版本比较后持久化，不转发 worker；
  后续新通知使用新名称，已发通知、任务、模型与权限不变）,
  `agentRunCode`, `agentCredentialImport`, `agentAccountList`, `agentProviderBalances`, `agentCheckIn`, `agentSetTraeCheckInDeviceID`,
  `agentMCPTools`, `agentSkillList`, `agentAPIConfiguration`, `agentModelList`, `agentModelTest`, `agentModelTestCancel`, `agentModelActivate`, `agentSignIn`,
  `agentSignInRespond`, `agentSignInCancel`, `agentSignOut`, `agentRewind`, `agentEditMessage`,
  `agentDeleteReply`, `agentFork`; `toolHostOpen`, `toolHostClose`,
  `readUITree`, `uiAction`, `devicePasscodeState`, `devicePasscodeSave`,
  `devicePasscodeRemove`; `agentOpen`, `agentPrompt`, `agentSteer`,
  `agentAbort`, `agentCompact`, `agentApprove`, `agentAttach`, `agentList`, `agentClose`,
  `agentRunCode`, `agentCredentialImport`, `agentAccountList`, `agentSkillList`, `agentAPIConfiguration`, `agentModelList`, `agentModelTest`, `agentModelTestCancel`, `agentModelActivate`, `agentSignIn`,
  `agentSignInRespond`, `agentSignInCancel`, `agentSignOut`; `toolHostOpen`, `toolHostClose`,
  `toolHostCall`;
  `gitStatus`, `gitDiff`, `gitStage`, `gitUnstage`, `gitCommit`, `gitInit`,
  `gitClone`, `gitCloneInto`, `gitFetch`, `gitPull`, `gitPush`, `gitSettings`,
  `gitAuthorSet`, `gitCredentialSet`, `gitCredentialRemove`,
  `gitRepositoryCreate`, `gitIssueCreate`, `gitSquash`, `gitRemoteList`,
  `gitRemoteSet`, `gitRemoteRemove`, `gitResetPreview`, `gitResetToRemote`;
  `gitBranches`, `gitBranchCreate`, `gitBranchCheckout`, `gitBranchDelete`,
  `gitBranchRename`, `gitMerge`, `gitMergeAbort`, `gitTagCreate`,
  `gitTagDelete`, `gitLog`, `gitCommitDetail`, `gitCommitFileDiff`,
  `gitFileVersions`, `gitRestore`, `gitDeletePaths`, `gitIgnoreAppend`,
  `gitReset`, `gitStashList`, `gitStashSave`, `gitStashApply`,
  `gitStashDrop`, `gitStashClear`, `gitCheckpointSave`, `gitCheckpointRestore`;
  `distributionRepositoryList`, `distributionRepositoryCreate`,
  `distributionRepositoryLink`, `distributionRepositoryUnlink`,
  `distributionPublish`, `feedbackSend`, `feedbackRead`, `feedbackEdit`,
  `feedbackStarState`, `feedbackStar`; `channelStatus`, `channelSignIn`,
  `channelVerifyCode`, `channelConfigure`, `channelSignOut`;
  `pluginHostEnsure`, `pluginHostRestart`, `pluginHostStatus`（仅主应用可调用，
  固定启动同一应用的 `--plugin-host` mobile 子角色，无命令或路径参数；
  不改变 `PeerAuthenticator`、`CallerPolicy` 或智能体插件审批桥）；
  `transferExport`, `transferInspect`, `transferImport`, `agentSetRunMode`. Every one is

  `distributionPublish`, `distributionRelease`, `feedbackSend`,
  `feedbackRead`, `feedbackEdit`, `feedbackStarState`, `feedbackStar`;
  `transferExport`, `transferInspect`, `transferImport`. Every one is
  in the list today; most answer `unimplemented` until their domain lands.
  The envelope (protocol version 2) carries `op`, `protocolVersion`,
  `requestID` and a JSON `payload`, with descriptors beside it by index
  (`DescriptorSlot`); a reply is `ok` with a JSON payload or `error{code,
  message, reason?}` (`reason` an open-ended name a caller acts on, absent
  when unset). Between the app and apelind it is an XPC dictionary
  (`Shared/Protocol/XPCEnvelope.swift`, descriptors as XPC fd objects); between
  apelind, its session host and the workers it is a `WorkerChannel` frame
  (length-prefixed JSON over a socketpair, descriptors by `SCM_RIGHTS`).
  Cancelling a task awaiting `WorkerChannel.call` releases that local wait
  with `CancellationError`, including cancellation before registration. It
  neither closes the shared channel nor cancels work already sent to the
  peer: remote work still needs its domain's abort/cancel operation. Reply,
  timeout, cancellation and close take the continuation under the same lock;
  late replies are discarded. `WorkerChannelTests` covers cancellation before
  and during a call, channel reuse, and cancellation racing reply and close.
  Long work is a task: `TaskID`, events numbered by `EventSeq` from 1 with no
  gaps, read by a long-poll attach with `afterSeq` (replay is a lower
  `afterSeq`), ended by a `state` event, stopped by a cancel.
  An operation is added in four places together: its case in
  `AppOperation.swift` (`domain`, `requestType`); its request/response types
  and `ApelinService` method in `Operations/<Domain>.swift`; its case in
  `Apelind/Dispatch/<Domain>Handler.swift` (and `CallerPolicy` if a worker may
  call it); and this list. A worker-served operation is then a case in that
  worker's handler.
- **用量按实际服务商实例统计，不按通用协议名称合并。** 新的 `UsageRecord`
  额外保存 `providerIdentity`：`accountID` 与模型服务商备注共用
  `AgentProvider.rawValue`，`endpointHost` 只保存解析后的域名，绝不保存完整 URL、
  路径、查询、API Key 或登录信息。`AgentSession` 从实际解析的配置和凭据生成它，
  每轮切换服务商、临时视觉模型接管和恢复主模型都必须保持归属正确。原有
  `provider` 保留；没有 `providerIdentity` 的旧记录不迁移、不推测、不重新分类。
  设置和会话统计都通过 `UsageProviderPresentation` / `UsageProviderSummary`
  汇总：本机最新备注优先，无备注的自定义端点显示域名，同名用稳定实例标记消歧，
  名字不参与分组。两处均提示同 API 的多个服务商应填写不同备注。既有 token
  口径不变。回归测试位于 `ApelinCoreTests/UsageProviderSummaryTests.swift` 和
  `ApelinAgentTests/UsageProviderResolutionTests.swift`，在可编译本仓库 Swift 的环境
  分别执行对应包的 `swift test --filter UsageProviderSummaryTests` 与
  `swift test --filter UsageProviderResolutionTests`。本机只有旧 Swift 前端时只能作
  兼容副本语法检查；缺少 Xcode 的 `make check` 不算通过，完整构建和安装后界面
  检查仍须补跑。
- **每日签到只属于 App** (`Operations/CheckIn.swift`,
  `ApelinAgentWorker/CheckIn/CheckInService.swift`,
  `Apelin/Service/CheckInStore.swift`, `Interface/Settings/CheckInController.swift`)。
  `agentCheckIn` 不在 `agentOperations` 里，Agent 无权调用。
  `agentSetTraeCheckInDeviceID` 同样仅主应用可调用，不加入 `agentOperations`：主应用为
  指定 Trae CN 账号保存用户从官方客户端取得的纯数字 DID 到该账号的
  `extras.checkinDeviceId`，回复只有确认，不读取或返回凭据；空输入可清除绑定。缺少
  有效 DID 时在发起任何签到网络请求前失败，不从 UUID 或 `deviceId` 抽取数字。DID
  是账号签到缓存身份的一部分，改动会使本账号当日旧结果失效；同一用户重新登录时
  保留有效绑定。国内三平台
  WorkBuddy / Trae CN / Qoder CN（store id：`workbuddy`、`trae`、`qoder-cn`）与
  国际版 WorkBuddy AI / Qoder（store id：`workbuddy-ai`、`qoder`）都复用
  「模型服务商」同一份 keychain 凭据。国际版没有独立的签到接口：WorkBuddy AI
  用凭据 `domain` 拼 `https://` 作 base，走与国内版相同的
  `v2/billing/meter/checkin-*` 接口，`active:false` 即当天没有活动；Qoder 国际版
  用 `https://openapi.qoder.sh` 走与国内版相同的 campaigns 接口，只领
  `CLAIM_BENEFIT` 类型活动，没有就返回「今日无奖励」。Trae 国际版没有签到接口，
  不加入。worker 从账户里读出 token 后直接访问私有接口，当天结果写进
  `checkin/cache.json`，`force` 仅重问服务端，服务端说今天已领过就绝不重复领取。
  协议线上只有 `CheckInResult`：平台、结果、积分、连签天数与机器可读的失败原因；
  token 与响应正文既不写缓存、也不进日志或回给 App。设置 ▸ Agent ▸ 自动签到在
  打开开关时立刻补签一次，并每天第一次进入前台时安静地跑一次；失败可手动点平台行
  或「全部签到」重试；「登录已过期」表示要去「模型服务商」重新登录这个账号。
- **Qoder 两站签到只使用设备票（2026-12-01）。**
  `ApelinAgentWorker/CheckIn/QoderCheckIn.swift` 从 `extras.deviceToken` 读取 `dt-`，
  设备聊天或旧设备票导入才允许使用主 `access`；普通聊天 `jt-` 不发送到权益接口。
  设备票被明确拒绝后，`AccountDesk` 只为 Qoder / Qoder CN 续期一次，使用
  `extras.deviceRefresh`（设备聊天兼容主 `refresh`），保存完整设备对后才重试。
  job 令牌对保持原样；设备聊天账号同步主设备对。写入排队后重查完整原凭据、
  退出代次和重登代次，不能以旧续期覆盖重登或复活已退出账号。Qoder 的普通
  额度续期晚返回时，只合并仍适用的聊天对，保留已先保存的新设备对；其它服务商
  的普通写回保持原路径。Qoder 的缓存身份使用本站服务端 uid，不随令牌轮换变化。
  活动列表缺失、业务拒绝和空领取响应
  都不是无活动或成功；只合计确认成功活动的完整金额，部分失败保留明细。
  其它签到适配器与成长中心不改。回归为 `QoderCheckInTests`、
  `QoderCheckInAccountTests`；在有 Xcode / SwiftPM 的环境运行
  `make check` 和 `swift test --package-path Packages/ApelinAgent --filter QoderCheckIn`。
  本机检查清单通过，完整检查因缺少 xcodebuild 停止；swift-test 不存在，合成
  回归和真实领取尚未执行。可用旧前端的语法分析不等于类型检查或测试通过。
- **小浣熊不参与签到（2026-12-16）。** 已移除状态查询、官网领取入口与回跳复查，
  保留模型服务商的登录、模型列表和聊天。不能重新加入自动签到；旧缓存和日志中的
  `raccoon` 条目由 `PreservedList` 按原始数据保留，不展示、不发请求，也不能影响
  其他平台记录的读取。最近签到按时间倒序最多显示并保存 60 条可识别记录，页面与
  存储共用 `CheckInStore.maxLog`，未知条目不参与截断。回归见
  `CheckInAccountProtocolTests` 和 `Tests/QuotaDisplay/CheckInStoreCheck.swift`。
- **积分只显示服务端真实计数，不从订阅窗口的百分比换算。** WorkBuddy 两站的
  积分包由 `QuotaCreditAdapters` 查询网页计费域，账号自带的 `billingBase`、
  `baseUrl` / `domain` 优先于默认站点；只接受 HTTPS。资源接口每页 100 包，
  最多 20 页，未收齐就拒绝合计；首批尚无可用包且接口不支持或不可解码时，才回退
  摘要接口。优先精确计数，空精确字段可读普通字段，缺失已用不能假定为零；周期
  剩余还受整包剩余限制。Trae CN 的 `credits_limit` / `credits_amount` 同样进入
  统一额度。`AgentQuotaSnapshot.creditPackages` 保留名称和真实到期时间，只有
  仍有剩余的包参与最早到期时间；未知时间不按周期推算。旧 WorkBuddy 窗口缓存
  不再当积分展示。现有余额卡片、模型选择器、聊天余额和额度详情都读取同一快照，
  不新增查询入口、不把包明细重复累加到余额。旧中转计费同时探测两种 dashboard
  前缀，消费量优先跟随订阅的前缀，缺失消费量不能把总限额显示为剩余余额。
  签到成功或确认已领后，`AccountDesk` 仅使该平台首账号的额度池失效并查询，保留
  旧金额和成功时间，旋转主动/被动查询代次，迟到响应不能覆盖新奖励；App 的
  `CheckInStore` 再从同一缓存发布刷新，不占用手动刷新防抖。附加账号不受影响，
  `CheckInResult.total` 仍是活动累计值，不能冒充当前积分总额。
  Trae 的零用量省略语义已按官方公开前端核实（2026-11-29）：
  `https://lf-cdn.marscode.cn/obj/marscode-bucket-cn/goofy_deploy_edenx/ide/trae-web-mono/static/js/1402.4d2fd59f.js`
  （SHA256 `9dd1afa69dd7c69d105653235797f539fdd16f42619650852c8bfab047ec5df9`）
  的 `extractCreditsUsage` 对 `usage.credits_amount` 使用 `?? 0`。
  本仓库只兼容实际观测到的窄范围：积分包已经返回对象类型的 `usage`，但没有
  `credits_amount` 成员时作零用量；整个对象缺失、类型错误，或该成员显式为
  null、空文本、负数、布尔或不可读数值仍使查询失败，保留同池旧数字与成功时间。
  不把某些有效包的部分合计冒充完整余额，非积分权益不计入，未知到期不推算。
  这里是该版本公开客户端的处理证据，不是服务器字段契约的永久保证。
  新增合成回归覆盖混合与全省略用量、显式空坏计数、坏包不得变成部分合计，以及
  失败保留同池旧包和成功时间；签到定向刷新样例也包含省略计数的包。
  夹具合法性、十进制预期和可用语法分析已检查，新增 Swift 测试尚未执行。
  回归用例为 `QuotaCreditAdapterTests`、`CheckInQuotaRefreshTests`、
  `WorkBuddyModelResolutionTests`、`AccountModelIsolationTests`、
  `AgentQuotaDisplayTests` 和 `Tests/QuotaDisplay/ProviderBalanceStoreCheck.swift`。
  在支持本仓库 Swift 的 Xcode 环境先跑 `make check`，再对对应包执行
  `swift test --package-path Packages/ApelinAgent --filter
  'QuotaCreditAdapterTests|CheckInQuotaRefreshTests|WorkBuddyModelResolutionTests|AccountModelIsolationTests'`
  与 ApelinKit 的 `AgentQuotaDisplayTests`，并运行既有
  `Scripts/test-chat-transcript.sh` 的额度显示检查。测试使用合成凭据、模拟传输和
  独立临时目录，不领取真实奖励。此设备的旧 Swift 前端只完成部分直接解析及
  去尾逗号/宏前缀的内存副本语法检查；`make check` 因无 Xcode 阻塞，`swift test`
  缺少 `swift-test`，Swift 6 类型检查、回归执行、完整构建、构建后 catalog-key
  检查和新包实机界面验收均未完成，不能把静态检查当作行为验证。
- **A chat channel belongs to the session host, not to a worker**
  (`Apelind/Session/Channel/WeChatChannel.swift`; the wire in
  `Operations/Channel.swift`, the page in `Interface/Settings/ChannelController.swift`).
  Settings ▸ Plugins signs one in — today the WeChat ClawBot plugin, through
  its iLink bot API (`ApelinCore/Ilink`): a QR code the reader scans with a
  phone, a long poll for messages, one POST per reply. It lives in the host
  because what a message becomes is the host's own work: the channel asks
  through the dispatcher as the app's caller, so a message gets every check a
  request gets — `agentOpen` in the project the reader chose (or a temporary
  chat), `agentPrompt` with the message's text — and the reply is that
  turn's own `text`/`message` events, sent when `finished` or the task's
  final `state` arrives. An approval or one of the agent's questions is
  pushed to the phone that talks in that conversation too (`ChannelReplies`):
  `approvalRequested` becomes one message — a question with its options
  numbered, or what the approval is for and how to answer it — and the reply
  is read back as an answer, so a chat can settle what the app settles. A
  number picks a question's option (several, comma-separated, when it takes
  several), "同意" or "approve" approves once, "拒绝" or "deny" refuses, any
  other sentence is a new turn while the ask waits, and a decision taken in
  the app clears the ask the phone was given (`approvalResolved`). The one
  thing WeChat cannot give is a command as root: that takes the device
  owner's check (`ownerVerified`), so it is announced with a line saying so
  and approved only in Apelin. The credential is
  A phone asks for the rest with commands, answered by the channel and never
  by the agent (`ChannelCommand`): `/sessions` lists the conversations the
  host runs and the ones on disk (`ChannelDirectory`), `/use <n>` binds one
  — the worker that served it may have gone, and the next message reopens
  the same conversation — `/use new` opens one, `/workspace [n]` picks the
  project new ones go in, `/model [n] [lo|mid|hi]` and `/effort` choose the
  model and its effort from the agent's own account list, applied to the
  open conversation with `agentConfigure` and carried by every prompt, and
  `/send <path>` sends a file of the workspace. Files travel both ways: what
  a phone sends is downloaded from the CDN, decrypted (AES-128-ECB, the
  `aes_key` in either spelling), saved under the channel's `attachments/`
  and given to the conversation as descriptors beside the prompt, the way
  the app hands over an attachment; what a turn writes — a `toolResult`
  with attachments, which is what `file_show` hands over — is uploaded and
  sent, as is `/send`. Uploads take a
  ticket from `getuploadurl`, POST the ciphertext, and read
  `x-encrypted-param` back (`IlinkMedia`, `IlinkMediaClient`). Every prompt it
  sends carries `source: ChatChannel.weChat`: the worker names it in that
  message's `<system-state>`, so the model knows the reader is in WeChat and
  gets no file it does not show with `file_show` (the relay above sends it),
  and the app shows "From WeChat" over that message's bubble.
  The credential stays in the channel's own `channel.json`, and
  the phones it has talked to are `peers.json` (a
  `PreservedList`, so one unreadable entry costs no other). A channel that is
  on and signed in counts as work in `reportWork`, so apelind stays up and
  answers the phone while the app is closed, and `resume()` puts it back to
  reading when the host starts again. Text, images, files and videos in this
  version; a voice note reads as no message unless WeChat transcribed it.
- **The authenticator** (`Apelind/PeerAuthenticator.swift`) decides before a
  request field is decoded, in this order: the kernel audit token; pid > 1;
  euid 0 or 501; the entitlements `wiki.qaq.apelin.client`,
  `com.apple.private.security.no-sandbox` and `platform-application`, each
  strictly true (the app carries `platform-application`, so it is required;
  drop it from both or neither); `proc_pidpath` realpath-equal to
  `<install root>/Applications/Apelin.app/Apelin`; that file regular,
  root-owned, owner-executable and not group- or world-writable.
- **No CLI.** The app is the only peer. A CLI would be a second one, added to
  `clientPaths`, signed with its own entitlements, and written down here.
  The console (below) is the app itself, and the workers reach the session
  host only through the socketpair it made for them, so neither is a peer.
- **Process layout.** `apelind` (root, the launchd job, on demand) is the
  proxy: it authenticates the peer, answers `hello`, forwards everything else
  unread, and exits 30 s after its last connection, request and session-host
  work (`Apelind/Proxy/WorkLedger.swift`) — past launchd's ten-second respawn
  throttle. `apelind-session` (root) is the same executable with
  `--session` and a socketpair as descriptor 3, the proxy's child — that
  name is only its `argv[0]`: the kernel names both processes `apelind`, so
  `killall` cannot tell them apart, and the host writes its pid to
  `<install root>/var/lib/apelin/session.pid` for a restart test to kill
  (`Documents/Console.md`). It holds the task
  registry (records and events in `<install root>/var/lib/apelin/tasks/`, an
  unfinished task resumed or `interrupted` on relaunch, an event line a crash
  cut short — a last fragment with no newline — cut off the file at load; a
  whole line that does not read stays in the file, is read past, and its
  number is an `unreadable` event, so the events after it and the final
  `state` survive with no gap), the worker supervisor and the
  per-domain dispatch (`Apelind/Dispatch/<Domain>Handler.swift`). Workers are
  spawned from `<install root>/usr/libexec/apelin/<name>` only if root-owned
  and writable by root alone, with `POSIX_SPAWN_CLOEXEC_DEFAULT`, the channel
  as descriptor 3, and — for mobile roles — uid, gid and groups 501 set by
  `posix_spawnattr_set_*_np` before exec; `WorkerMain` refuses an assignment
  for another role and drops to mobile itself if it is still root. The host
  records each worker's role at spawn and ignores what a worker says it is;
  `CallerPolicy` lets the agent call task-level operations (and
  `agentRunCode`; conversations, its project's or another's: `agentOpen`,
  `agentPrompt`, `agentList`, `agentAttach`, `agentAbort`, `agentClose`,
  each narrowed by AgentHandler; the device's toolchains and SDKs:
  `toolchainStatus`, `toolchainCatalog`, `toolchainSetup`,
  `toolchainSelfTest`, `sdkList`, `sdkImport`, a setup or import narrowed
  by `AgentEnvironmentRules`, and `environmentAttach` for the tasks its own
  session started — its git tasks too; never a removal or a cancel;
  `projectRename`, narrowed by `AgentProjectRenameRules`; `projectDelete`,
  narrowed by `AgentProjectDeleteRules`; `installationList`,
  every project's; `feedbackSend` and `feedbackEdit`, narrowed by
  `AgentFeedbackRules`, and `feedbackRead`;
  `gitRepositoryCreate`, narrowed by `AgentRepositoryCreateRules`;
  `gitIssueCreate`, narrowed by `AgentIssueCreateRules`;
  `gitResetToRemote`, narrowed in every mode by `AgentResetToRemoteRules`,
  with `gitResetPreview`;
  `distributionPublish`, narrowed by `AgentPublishRules`, the rest of the
  package repository's operations staying the app's;
  `distributionRelease`, narrowed by `AgentReleaseRules`), the
  environment worker `installPackage`, `removePackage`
  and `buildAttach` (its local toolchain package, through the same bridge),
  the diagnostics worker `crashOpen` and `respring`, and nothing else call
  anything. Workers: `apelin-environment` (toolchain, SDKs, git, transfer
  files; ApelinEnvironment, ApelinGit, ApelinProject, Packages/ApelinToolchain,
  which brings ApelinFormats' ApelinCodeSign),
  `apelin-build` (extensions, projects, builds; ApelinProject, ApelinBuild,
  Packages/ApelinFormats), `apelin-agent` (one per session; ApelinProject,
  Packages/ApelinAgent), `apelin-diagnostics` (icli, crashes, UI;
  Packages/ApelinDiagnostics), all mobile; `apelin-log-reader` (root,
  ApelinCore, ApelinProtocol and ApelinLogReaderWorker only). apelin-log-reader
  adds to ApelinCore and ApelinProtocol only ApelinLogReaderWorker, whose
  closure is ApelinLogReader, its Objective-C shim and the shared request
  types; apelind links those two, ApelinToolHost and ApelinToolCore
  (Packages/ApelinToolHost) and compiles the vendored IrisinExternalClient
  (`Apelind/Vendor/`, MIT, Irisin 4.7.0, its LICENSE beside it) — every one
  of them system code that depends on nothing else. `make harness` checks
  all of it (`Scripts/check-system-only.py`). The agent, diagnostics and
  log-reader workers' `main.swift` is one call into a package library
  (`ApelinAgentWorker`, `ApelinDiagnosticsWorker`, `ApelinLogReaderWorker`),
  so the logic is tested by `make harness`.
  Each worker's entitlements are `Packaging/Workers/<name>.entitlements`,
  never the client key.
- **The session host's own work** (`Apelind/Session/`), all of it state in
  `<install root>/var/lib/apelin/`, root's and 0700:
  - *Lifecycle.* `TaskRegistry.load` hands back every task the last host left
    running — the event log, not the record, says how far a task got and in
    what state, so one whose last `state` event is final is written back
    finished and never resumed, and only forward: a record already final
    keeps its state whatever the last readable line says, and when no final
    `state` line reads at all, the lines past the last that read become
    `unreadable` events and a closing `state` with the record's state and a
    note that its line could not be read is appended to the log, so an
    attach still ends on one —; the resumer registered for its kind
    (`registerResumer`) keeps it, the rest end `interrupted`. The record
    is written when the task is made, when its state moves, and for a
    resume plan or a cancel, never for an ordinary event (a reopened
    conversation relays tens of thousands), so `load` takes `lastSeq` and
    `updatedAt` from the last event that reads, the time only forward. Installs resume: a staged one is
    submitted again under its own transaction ID (irisind answers `dup`), a
    submitted one is followed again from the last event relayed. Builds and
    environment tasks resume (`Session/TaskResume.swift`): `startTask(…,
    resumable: true)` writes the operation, its payload and the calling
    worker into `resume` before the worker sees it; on relaunch, after the
    workers are configured, the host appends `resumed` {resumes} (numbering
    goes on from the last event) and sends the same request to a new worker
    under the same task ID with `resumed` in the frame header — a build keeps
    its build ID, and passes the host's checks again first. The worker starts
    over: apelin-build removes the build's artifact record and
    `Builds/<projectID>/<buildID>/`, apelin-environment's start clears
    staging and every project folder named in `Environment/clones/<taskID>`
    (still a repository or empty), a clone that had ended (its folder
    unmarked, a repository of the request's URL and branch whose
    `.git/config` names the task as `apelin.cloneTask`, written before the
    marker goes) answers that folder, an import answers an SDK already registered as that record,
    toolchain setup goes on from its job record, a `transferExport` writes
    its file again.
    Ended instead, with the reason: a task an agent session started (the
    session ended with the old host, so nothing would read it), a task
    started with a descriptor, a request whose URL has a user, password,
    query or fragment (credentials are never written down), `toolchainRemove`
    (its removal is an install task that resumes itself), `transferImport`
    (a project it placed would be placed twice; a toolchain install it made
    is in its job record for the same import run again), a cancel asked for
    before the stop (`cancelled`), and a task already resumed twice
    (`TaskResume.maximumResumes`), so a crash loop cannot keep apelind up.
    apelin-build kills its tools when the host's channel closes. A session
    host that exits while it reported work is started again by the proxy
    1.5 s later, so its tasks resume without waiting for the app. The work
    report counts tasks by kind (build, environment, terminal, agent,
    install, load check, sign-in) — resumed ones included —, live workers and tool
    extensions; the proxy counts the app.
  - *Install bridge* (`Session/Install/`). The host is irisind's client:
    apelind carries `wiki.qaq.irisin.client` (with `platform-application` and
    `no-sandbox`; the app and the workers never do), the main package
    depends on `wiki.qaq.irisin (>= 4.7.3)` — from 4.7.3 irisind takes an external client only at euid 0, which the session host is; nothing running as mobile may call it. `installPackage{artifactID,
    digest}` takes a build's artifact — recorded by the host from the build
    worker's own `artifact` event (`path` inside the data folder, `digest`,
    `packageID`, `version`, `projectID`, `packagingDigest`, `packageFiles`) —, a toolchain
    package `toolchain-<id>` from apelin-environment:
    `Environment/Artifacts/<artifactID>.deb`, which must be
    `wiki.qaq.apelin.toolchain.<id>` (the one Apelin-prefixed family a
    non-IDE source may install, and only that source; the environment
    worker removes only its own records) — or, from the app only,
    `file:<path inside ~/Documents/wiki.qaq.apelin>`. A writer for the
    bridge sets `DebPackageWriter.controlCompression = .gzip`: a zstd
    control member is judged by the ID its source promised and failed
    loudly if irisind reports another. The host
    copies it into `staging/` while hashing, refuses a digest that is not
    the request's and the build's, reads the control file itself (gzip, xz
    or plain control members), applies the managed-package rules, writes
    the installation record (`installations/<id>.json`: project and build,
    artifact digest, package, version, the lowercase-UUID transaction ID it
    chose, then irisind's receipt) and submits the staged copy by
    descriptor. When irisind refuses it, and only then, the host names who
    is in the way (`InstallConflicts`): each installed package whose
    `var/lib/dpkg/info/<package>.list` lists a file the build recorded
    (unless the deb Replaces it), or that the deb's unversioned Conflicts
    or Breaks names (the host compares no versions), as a `conflict` event
    (`InstallConflict`, with the installation `removePackage` takes when
    Apelin made it); the failure says who and how to clear it before
    irisind's own words, which stand alone when nothing is found. irisind
    decided already, and nothing is removed. `removePackage{installationID}`
    acts only on a record whose install succeeded and whose package is
    still installed at that version, with no newer record of the package
    (whose ID the refusal names);
    bootstrap core, Irisin, Apelin and essential or required packages are
    refused both ways, and so is installing over a package Apelin did not
    install (`ManagedPackagePolicy`). The agent removes only what a build
    installed, never a toolchain's record or a file's; apelin-environment
    only its toolchains'.
    `installationList{packageID?, projectID?}` is the read side, the app's
    and the agent's: per package still installed, its newest record
    (installation ID, package, version, project and build; a removal under
    way counts), newest first, with `removable` and the refusal
    `removePackage` from that caller would give as `reason`; the records
    themselves stay root's. The installed state is read from
    `var/lib/dpkg/status`, never through a package manager's binary.
    After a toolchain package's removal, and at start (before anything is
    resumed) for each `usr/lib/apelin/toolchains/<id>` whose package dpkg
    does not list and no install or removal still handles, the host takes
    away the folders roothide's `.jbroot` links kept (`ToolchainTreePruner`):
    only when every entry is a folder or a `.jbroot` link, the links
    unlinked without being followed and the folders removed bottom up; a
    file or any other link keeps the whole tree. `respring` is irisind's.
    Before the first install, removal or respring the host asks irisind
    `serviceInfo`, retried for 10 s from the first miss (irisind is on
    demand), each attempt bounded besides: a handshake nobody answers is
    given up after 20 s (`noAnswer`; the pending call is cancelled), never
    left to hold the setup. When it fails, the failure names the cause as
    far as root can tell (issue #66; `InstallServiceDiagnosis`, nothing
    asked of irisind, nothing run or changed): from `var/lib/dpkg/status`,
    Irisin not installed, not completely installed (`half-installed`,
    `unpacked`, `half-configured`) or older than 4.7.3 (a version of
    digits and dots; any other spelling is not judged); then irisind or its
    launchd plist missing; then, by launchd's and irisind's answer, no such
    service (the job is not loaded), no answer, or the connection closed
    every time — irisind says nothing to a program it refuses (Irisin's
    `Documentation/ExternalClients.md`), so the host runs irisind's
    admission rule on its own executable (Irisin's `ExecutableAdmission`:
    the file root's, owner-executable, writable by nobody else; every
    folder from the canonical install root down to it a real folder owned
    by root or a system account below 500, writable by nobody else) and
    reads its own three client entitlements by its audit token, naming the
    folder or file with its owner and permissions, or the entitlement.
    Only when nothing is found, or nothing could be read, does it keep
    "Irisin is not responding…". A held dpkg lock is not a cause here:
    `serviceInfo` never touches the database. It fails a transaction
    instead, at once (Irisin's helper takes `lock-frontend` and `lock` with
    a non-blocking `F_SETLK`, as "Installation stopped: Failure(errno:
    35)"), so after an install or removal irisind ended without success
    and, followed from its first event, never past `preparing` (later, its
    helper held the locks itself), the host reads both locks under
    `Library/dpkg` and `var/lib/dpkg` (canonical, each folder once) with
    `F_GETLK`, which takes nothing, and puts "The package database is in
    use by <name> (process <pid>)…" before Irisin's words
    (`PackageDatabaseLock`). A resumed install or removal that cannot be
    handed to irisind is named the same way as a failed handshake. Tested
    by `Tests/SessionHost/InstallServiceChecks.swift`.
  - *Approvals* (`Session/Approval/`). The host keeps the Confirm-mode ledger:
    per project the template's build and packaging digests (recorded from
    `projectCreate`'s `descriptionDigests`) and every digest the user
    approved; per agent session its mode (default Confirm) and single-use
    removal approvals. An agent's `buildStart` under Confirm is checked
    against the build digest apelin-build's `projectCheck` reports
    (`descriptionDigests.build`) and forwarded with it as
    `approvedBuildDigest` (any the agent sent is dropped), which
    apelin-build's own check must find before a step runs; its install
    against the artifact's `packagingDigest`, its removal against a
    removal approval; a digest the host cannot get is a change.
    AgentHandler calls `approvals.setMode` on `agentOpen` and
    `recordApproval` / `allowRemoval` when it relays an approval, and
    takes what it added back (`withdrawApproval`,
    `takeRemoval`) when the session's worker does not accept the relay
    (`AgentApprovals.relay`). A description grant stays pending, in memory,
    until its worker accepts it (`confirmApproval`): a digest several
    sessions' relays hold goes only with the last pending grant and never
    once one was accepted, and a withdrawn grant puts back the approval it
    pushed out at the 64-entry cap — unless that one was itself still
    pending, which no worker accepted — in its own place in age order (an
    in-memory stamp per entry, given in file order on load), whatever
    order the grants are withdrawn in. The file's format is unchanged.
    Nothing on the wire writes the ledger, and
    `approvalDigestState` is its read side for the agent.
    The screen (owner, 2026-10-30; `Session/Agent/AgentScreenRules.swift`,
    ApelinProtocol's `ScreenConsent`): the session table keeps each
    session's Ask Before Using the Screen (`asksBeforeScreen`), the app's
    from every `agentOpen` and from an `agentPrompt` that carries it, an
    agent-opened session its opener's. While it is on, in every mode, an
    agent's `readUITree` and `uiAction` (DiagnosticsHandler, before
    `AgentUIActionRules`) each spend one approval the app gave this session
    whose own `approvalRequested` names exactly it — `detail.screenControl`
    {operation, request}, the target and action as the host is asked for
    them —, and `AgentApprovals.authorize` runs an `agentRunCode` whose argv
    word or script names one of `ScreenConsent.programs` (icli, `uiopen`,
    `uishoot`) as a word only on its `.user` approval of a card marked
    `screenControl` with exactly that `command`, or `rootCommand` as root
    (owner checked, Full included), in that directory. A preset, a
    `.relaxed` claim and a session grant run none of them; `agentClose`
    forgets what is left. The app's and the console's calls are untouched.
    Device setups and other projects (2026-10-22, in memory, per session,
    `Session/Agent/AgentEnvironmentRules.swift`, `AgentConversationRules`):
    in every mode an agent's `toolchainSetup` names an Apple catalog product
    and carries no package file, and its `sdkImport` is one branch of an
    HTTPS repository with no user, password, query or fragment and no
    descriptor — never a URL archive, the inbox or a file. Under Confirm
    each one also spends an approval the app gave this session whose own
    `approvalRequested` names exactly it (`detail.toolchainSetup`
    {productID, components} or `detail.sdkImport` {url, branch};
    `AgentApprovals.spend`), so one approval sets up one thing once and
    nothing is granted for the session. Likewise an `agentOpen` or
    `agentPrompt` that reaches another project spends one naming its
    project and its exact prompt or text (`detail.otherProject`), and a
    relayed approval of any call naming another project lets the session
    list and attach to that project's conversations
    (`AgentSessionTable.reachableProjects`, taken back with the relay,
    forgotten on `agentClose`); a temporary chat is never reached. An
    agent's `projectDelete` (2026-10-29, `AgentProjectDeleteRules`) never
    takes its own session's project, in any mode, and under Confirm spends
    one naming the project's id and folder (`detail.projectDelete`
    {projectID, folder, displayName}) after the host resolved it again.
    An agent's `distributionPublish` (owner, 2026-10-29; `AgentPublishRules`)
    names, in every mode, the repository and one digest per file, and each
    file must be an artifact a build reported to this host
    (`ArtifactRegistry.artifact(path:)`) with that digest: only what Apelin
    built, as it built it. Under Confirm it spends one approval naming
    exactly that repository and those files and digests, in order
    (`detail.packagePublish` {repository, sourceURL?, packages: [{buildID,
    packageID, version, architecture, bootstrap, file, digest}]}).
    An agent's `distributionRelease` (owner, 2026-11-22, issue #77;
    `AgentReleaseRules`) is, in every mode, its own session's project's,
    names the repository, the tag, the commit and one digest per file, and
    each file must be an artifact a build of that project reported to this
    host with that digest. Under Confirm it spends one approval naming
    exactly that project, repository, tag, commit, notes and those files
    and digests, in order (`detail.packageRelease` {projectID, repository,
    tag, commit, notes?, packages: [{buildID, packageID, version,
    architecture, bootstrap, file, digest}]}); Relaxed and Full release as
    they push.
    An agent's forced push (owner, 2026-10-31, issue #29;
    `AgentForcePushRules`, GitHandler) goes, in every mode — Strict,
    Relaxed and Full alike, since Full lifts root commands, not this —,
    only by spending one approval the app gave this session whose own
    `approvalRequested` names exactly it (`detail.forcePush` {projectID,
    remote, url?, branch, expectedCommit, localCommit, localSubject,
    overwritten, overwrittenCount}): the request's remote, branch, url and
    lease must be the card's, the branch and the local commit named, so
    what reaches apelin-environment is the lease the user saw; never for
    the session. A push without a lease asks the host nothing.
    An agent's squash (owner, 2026-10-31; `AgentSquashRules`) under Confirm
    spends one approval naming exactly it (`detail.squash` {projectID,
    branch, base, expectedHead, message, commits, count, upstream?,
    published}), the request's base, expected head and message the card's;
    never for the session. Relaxed and Full squash as they commit, and a
    preview passes in every mode.
    `environmentAttach` reads only the tasks the session started
    (`startedTasks`, recorded by `startTask`).
    A reset to a remote (owner, 2026-10-31, issue #32;
    `Session/Agent/AgentResetToRemoteRules.swift`) discards local work, so
    an agent's `gitResetToRemote` spends, in every mode, Full included, one
    approval the app gave this session whose own `approvalRequested` names
    exactly it (`detail.resetToRemote` {projectID, remote, url, branch,
    remoteCommit, head?}, with what is lost beside it for the card), never
    for the session; the request must carry that commit, HEAD and address,
    which apelin-environment holds the project to again.
  - *Files* (`Session/Files/`). `fileRead` scopes: a project ID or
    `project:<name>`, `sdk:<id>`, `extension:<id>`, `agent-tools:<id>`,
    `grant:<id>` (app only); canonical paths, checked again on the opened
    descriptor (`F_GETPATH`). The protected edit is `protectedEditOpen{path}`
    → a 15-minute single-use grant bound to the file's identity and SHA-256,
    then `protectedEditCommit{grantID, contents | contentsBase64,
    expectedVersion, confirmed}`: existing regular files inside the install
    root only; no symlink, hard link, execute bit, Mach-O, package-manager
    or Apelin record; a LaunchDaemons plist needs `confirmed`; the old
    contents are backed up to `~/Documents/wiki.qaq.apelin/backups/` (every
    level opened `O_NOFOLLOW`, the file handed to mobile, the newest ten
    per file) and replaced through `AtomicReplace` (Fila's AtomicSave:
    temporary beside it, owner, group, mode, ACLs, xattrs and creation time
    kept, fsync, rename, identity checked again right before).
  - *Terminals* (`Session/Terminal/`, after iGhostVT's PTYSession).
    `forkpty`; the child hands the tty to mobile, sets groups, gid and uid,
    proves it cannot regain root, enters the project or home, closes every
    descriptor above 2 and execs the bootstrap's shell with a login
    environment — which also sets `safe.bareRepository=explicit` through
    `GIT_CONFIG_COUNT=1` and `GIT_CONFIG_KEY_0`/`GIT_CONFIG_VALUE_0`,
    protected config a repository cannot turn off, so the user's git takes no bare
    layout it finds by walking up and runs none of its pagers or hooks —, and
    the development environment of the terminal's project (none: the
    defaults), the one shell_run gets (Agent sessions ▸ `agentRunCode`). A login
    shell's `/etc/profile` sets `PATH` and the prompt anew, so the package ships
    `etc/profile.d/wiki.qaq.apelin.sh` (`Packaging/profile.d/`): it puts
    `APELIN_TOOLCHAIN_BIN` back in front when it is set, and — for bash only,
    and only when `APELIN_TERMINAL` says the shell is Apelin's own — cuts the
    prompt to the folder and the shell's own `$`/`#`, since that profile's
    `\w` puts the whole path on every line. A shell opened anywhere else, and
    a prompt the user's own `.bash_profile` or `.bashrc` sets after it, are
    left alone;
    the host then reads the shell's credentials from the kernel
    and kills it unless all six ids are mobile's. Output is numbered into the
    `terminal` task (`started`, `output` {base64, text}, `exit`), so a
    reattach replays it; `ptyAttach{wantsDescriptor}` hands the app a socket
    to the live terminal. `ptyOpen{initialInput}` types once, for the console.
  - *Agent tools* (`Session/ToolHost/`): `toolHostOpen{id}` validates the
    manifest under `usr/share/apelin/agent-tools/<id>/` and starts the
    extension through `ToolHostClient` as mobile (`runAs`, checked in the
    kernel after spawn); `toolHostCall{sessionID, tool, arguments,
    attachments}` calls a tool the manifest declares; a session is its
    opener's, and an agent's close with it. Files go both ways as
    descriptors beside the envelope (`DescriptorSlot`), never paths: the
    host copies each into an unlinked file in `var/lib/apelin/attachments`
    (≤ 8 per call, ≤ 32 MB each) and passes a read-only descriptor, to the
    extension over its SCM_RIGHTS socket and back to the caller in the
    reply, with `byteCount` and `sha256` (`AttachmentCopies`). The
    extension inherits the host's working directory, never the project's.
    An agent session's caller is apelin-agent (2026-10-29; Agent
    sessions ▸ Agent tool extensions): its gate decides whether a call
    runs, and the host holds the tool and its arguments to the manifest.
    `screenRead` 是独立的运行时界面读取风险，清单必须声明必填字符串
    `target_id`，旧宿主未知枚举解码失败，不得降级。智能体在屏幕询问开启时
    每次请求批准；宿主在实际调用前由 `AgentScreenRules` 消费同会话的一次批准，
    精确绑定插件 ID、版本、工具和全部参数。禁止空目标、通配、Apelin 自身及
    输入／输出附件；不允许把界面读取当成截图或任意执行的许可。此项仍待
    具备 Xcode 的环境构建和执行 Swift 回归，不代表 FLEX 探针已接入。
  - *Notifications* (`Session/Notice/`, after Xrash's). The host posts as
    the app (`NoticePoster`: `UNUserNotificationCenter` through the private
    `initWithBundleIdentifier:`, looked up at run time) when an agent
    session relays `approvalRequested` (title the conversation, subtitle
    "Approval Required", body the call's `reason` from its `toolCall`, else
    the gate's; for a question, `detail.question`, subtitle "Answer Needed"
    and body the question) or `finished` with `completed` (body the turn's last
    `message` with text, its first paragraph as plain text in at most 180
    characters, else "Done") or `failed` (subtitle "Failed", body the last
    `error`), and for the agent's own `notice` {title?, body} (2026-10-24:
    its `apelin_notification_send` tool, for something the reader would want to know
    while away — a long build, install or setup that ended, something to
    do on the device —; subtitle its title, body its body, each one plain
    line, cut to 40 and 180 characters; at most three between two of the
    session's prompts or turn ends, an empty one none; no operation
    carries it, the event is data the host reads by these rules,
    `AgentNoticeRules` in ApelinProtocol). Never for `aborted`, nor for a
    session opened with `closeWhenFinished`. The title is the session's
    latest `title`, else its first message's opening, else "New Chat"; keys
    are `localizedUserNotificationString` keys the app also spells.
    `AgentNoticeTrack` (tested in `Tests/SessionHost/`) decides; a reopened
    session relays its whole log again, so turns, approvals and notices are
    counted per session and their counts kept in `notices.json` (a count it
    lacks is none), and one already counted posts nothing. Identifiers are
    `<session>.turn.<n>`, `<session>.approval.<n>` and
    `<session>.notice.<n>`, the thread is the session, and `userInfo`
    `link` is `apelin://conversation/<session>`, which a tap hands to
    `UIApplication.open` (`ConversationNotices`)。宿主 `NoticePoster` 在交给系统前，
    检查 App 为当前聊天 sessionID 发布的 notifyd 短租约（PID + 单调时钟秒，
    每秒续租、12 秒过期、不落盘），再直接读取 SpringBoard 的真实可见位，
    同 PID、接口兼容、可见、进程存活且首尾租约一致才静默。其他会话、
    切后台、锁屏、未知状态、过期租约或进程不匹配一律放行；去重标记先推进，
    静默通知不会离开页面后补发。页面 viewDidAppear 注册弱引用、
    viewWillDisappear 清除，切换聊天及首次 sessionID 建立时立即同步；
    模态遮挡或未知 session 不发布查看租约。App 的 willPresent 继续按当前
    sessionID 兜底，直接读最新 notifyd 可见位而不是等待主队列状态回调；
    不以保活伪造的 active 冒充真实前台，其他通知沿用原前台开关。
    SpringBoard 只在不可见时强制后台递送，真实前台交回 willPresent；
    不修改场景保持。打开可见会话撤回已递送通知，
    删除会话或项目亦撤回；首次发送消息时请求通知授权。
    回归在 `Tests/BackgroundKeepAlive/test_contract.py`（源码契约）和
    `ApelinCoreTests/ViewedConversationTests.swift`（生产判定与状态切换注入）；
    `make harness` 执行。本机缺少 Xcode 时只能做契约及 Swift 语法检查，
    不能当成完整构建、Swift 执行测试或真实通知横幅已验收。
    Two declarations, or authorization stays false with no error but the
    device log's: `com.apple.private.usernotifications.bundle-identifiers`
    naming `wiki.qaq.apelin` on apelind and on the app, and
    `SBAppUsesLocalNotifications` in the app's Info.plist; the packager
    requires all three. A tap in Notification Center or on the Lock Screen
    that only slides the row aside to show Open is SpringBoard's rule for
    every app, not a fault in the request: on an iPhone with no Face ID or
    Touch ID unlock and `SBAlwaysAllowDefaultAction` unset (CoverSheet's
    `shouldHintForDefault`, logged `notCape - doesn'tForceDefault`), it
    hints instead of running the default action, and Open or a swipe runs
    it. A banner tap is never hinted, nor any tap on an iPad. Every iPhone
    vphone hints; to test one tap, write `SBAlwaysAllowDefaultAction`
    (bool, true) to `com.apple.springboard` (`allowsDefault`, live, no
    respring) and delete it afterwards.
  - Every spawn to mobile (workers, shells, extensions) is checked after
    the fact with `proc_pidinfo`: effective, real and saved uid and gid all
    501, or the process is killed (`verifyDropped`, `Spawn.swift`).
  `Scripts/test-session-host.sh`, in `make harness`, runs the macOS half
  (`Tests/SessionHost/`): record persistence and resume (a build restarted
  over a real channel, the refusals, the cancel, the retry bound), CallerPolicy, the
  edit rules on a temporary root, the managed-package rules, the bridge
  against a fake irisind, a handshake that fails or goes unanswered named
  by its cause and a held package database named by its holder
  (`InstallServiceChecks.swift`), the folders a removed toolchain leaves, the
  ledger, the control reader, the attachment
  copies, ordinary events leaving the record alone and its number and time
  read back from the log, one `agentOpen` of a session at a time, Ask
  Before Using the Screen's refusals and spends in every mode
  (`ScreenConsentChecks.swift`), a reset to a remote only on the approval
  of exactly it, in every mode (`ResetToRemoteChecks.swift`), and a real
  PTY.
  `Documents/Console/scripts/i1-smoke.json` drives it on a device;
  `r1-resume-build.json`, `r1-resume-sdk-import.json` and
  `r2-resume-toolchain.json` check a resume, killing the host by its
  `session.pid` (steps in `Documents/Console.md`).
- **The environment worker** (`Packages/ApelinKit/Sources/ApelinEnvironment`,
  `EnvironmentWorker`; layout in `EnvironmentLayout`). A task-starting
  operation is checked before it is accepted — a bad request is the reply,
  not a failed task — then runs in `Environment/staging/<taskID>/` and ends
  with `state`.
  *SDKs*: imported from an HTTPS archive, a descriptor, a folder or archive
  in `~/Documents/wiki.qaq.apelin/inbox/`, or one branch of a
  one-SDK-per-branch repository (shallow clone, HTTPS only); archives are
  unpacked entry by entry through libarchive (no `..`, absolute or repeated
  names, no directory through a link, no special files, bounded); identity
  only from `SDKSettings.json`, `Foundation.tbd` and the Swift interfaces;
  every link must resolve inside; Mach-O judged by header type through
  ApelinMachO — `MH_DYLIB`, `MH_DYLIB_STUB`, `MH_OBJECT` pass, `MH_EXECUTE`
  in any slice or static-archive member, `MH_BUNDLE` and the rest are
  refused; each file's check and digest run on up to four cores, and the
  digest and a refusal are the ones walk order gives. Registered as
  `SDKs/<CanonicalName>-<sha8>/` by one rename, then
  `SDKs/.registry/<id>.json` (the commit point); a tree without a record is
  swept at worker start. Removal refuses an SDK a project binds. Sources live
  in `Environment/sdk-sources.json`; without that file the default source is
  `owngoal-dev/iOS-SDKs`, enabled by the owner on 2026-10-19. It credits
  `xybp888/iOS-SDKs` and keeps one SDK per branch, starting at 14.5. The
  13.0–14.4 trees lack C++ standard library headers and are excluded.
  All 23 branches it keeps (14.5 to 27.1) are offered, with no filter: on
  an iPhone 15 Pro running iOS 17.3.1 each was imported again and built,
  with CLT 27.0, a C++, an Objective-C CLI and the tweak template's dylib
  that ran and loaded there, and 14.5–17.0 also Swift with CLT 15.0
  (2026-10-21, `Documents/Research/Device-Validation.md` ▸ Real devices). An
  explicit list, including an empty one, replaces the default. SDKs stay
  Apple's under Apple's terms.
  *Git*: libgit2 in `ApelinGit`, no libgit2 type public. A project is named
  by its `projectID` or, before it has a description, its folder name, and
  resolved to exactly one component below the realpath of `Projects/` — or,
  for a repository the workspace keeps in a subdirectory, that and `/` and
  the folder inside it (owner, 2026-11-04: a workspace may hold a repository
  below its root, which the page opens and uses as it uses the root's; the
  same component checks apply to each part);
  every path is plain, literal (never a pathspec glob) and resolves inside.
  A commit's author is the request's, else `Settings/git.json`, else the
  repository's config; `gitCommit{all: true}` stages every change first,
  as `git add --all` does (ignored files left out). Every project Apelin
  makes starts as a repository on `main` with no commit (owner,
  2026-10-25): apelin-build, which has no libgit2, writes what
  `git init -b main` leaves into the staging folder (`EmptyRepository`
  in ApelinProject), so project and repository arrive together; `gitInit`
  makes one on `main` for a project that has none (`conflict` when it has
  a `.git`; any other call on one without is `notFound`, reason
  `notARepository`). Both write `.git/info/exclude`, never `.gitignore`,
  with what Apelin writes into a project that is not the project's
  (`ProjectExcludes.apelinFiles`: the agent's `Attachments/`, the metadata
  writer's and the file tools' temporary files); a repository made
  without it is given it by its next git call once the project has an
  `Attachments` folder. SSH would exec `ssh`; HTTPS is the only transport.
  libgit2 waits on a silent server for ever unless told otherwise, so
  `GitLibrary` gives a remote 30 s to accept a connection and 120 s of
  silence during a transfer (#59; `GIT_OPT_SET_SERVER_CONNECT_TIMEOUT`,
  `GIT_OPT_SET_SERVER_TIMEOUT`, set through the two C functions of
  `ApelinGitOptions`, since Swift cannot call the variadic
  `git_libgit2_opts`): a stalled clone, fetch or push fails "timed out"
  instead of holding its task, and whoever reads that task, for good.
  `GitTimeoutTests` clones from a server that says nothing.
  Remotes (2026-10-22): `gitFetch`, `gitPull` (fetch, then a fast-forward
  only: a diverged branch or a worktree change it would overwrite is
  `conflict` and nothing changes) and `gitPush` (one branch to the branch
  of the same name, recorded as its upstream, never forced without a
  lease; with `url`, a
  remote it names that the repository lacks is added first, HTTPS as a
  clone's, and taken away again when the push is refused before it
  starts; one it has must have that URL, else `conflict`, reason
  `remoteURLDiffers`; a missing one without `url` is `notFound`, reason
  `noSuchRemote`) are tasks that are not resumed; `gitFetch {branch}`
  also answers that local branch beside the branch of that name the
  remote advertised to the fetch (`comparison`, `GitBranchComparison`:
  both commits, the push URL, the remote's commits the local branch
  lacks, newest first, the first ten with their subjects and all of them
  counted), and the push result names `from`, the commit the remote's
  branch was at. A forced push (owner, 2026-10-31, issue #29;
  `Operations/GitHistory.swift`) is `gitPush {forceWithLease:
  {expectedCommit, localCommit?}}`, full commit IDs checked before the
  task is accepted, a local branch that is not at `localCommit` refused
  there too (`conflict`, reason `localChanged`): libgit2 pushes
  `+refs/heads/<branch>` on one connection, and its `push_negotiation`
  callback, which gets the commit the remote advertised on that very
  connection as each update's old value, stops it before anything is sent
  unless that is `expectedCommit` (`conflict`, reason `remoteChanged`, a
  branch the remote lacks too: nothing to overwrite, an ordinary push
  makes it). The update goes to the remote as `<expectedCommit> <local>
  <ref>`, so git's receive-pack or GitHub refuse it as well when the
  branch moved after the check, in their own words (`rejected`); libgit2's
  local transport writes the branch without that check, so
  `GitLeaseTests` proves it through `git daemon`. A `lease` event
  {branch, expectedCommit, localCommit?, found?, held} records what the
  remote said, and the result `forced`. A squash (owner, 2026-10-31;
  `GitSquashRequest`, `ApelinGit/GitSquash.swift`) is `gitSquash {base,
  message, expectedHead}`, one request, not a task: the commits after
  `base` on the checked-out branch become one commit on `base` with HEAD's
  tree, the message and the author `gitCommit` would take; the branch
  moves from `expectedHead` alone (`git_reference_create_matching`), the
  work tree, the index and every remote are left as they are, nothing is
  pushed, and the branch's reflog keeps `previousHead`. Refused with
  nothing changed: HEAD not at `expectedHead` (`conflict`, reason
  `headChanged`), a base that is no ancestor of HEAD, fewer than two
  commits after it, a tracked change in the work tree or the index
  (`conflict`; untracked files are left alone), HEAD not on a branch.
  `preview: true` changes nothing and answers what it would combine — by
  `base` (seven digits or more) or `count` back along first parents —:
  the commits, newest first, the first fifty, and how many of them the
  branch's upstream has as last fetched (`published`), when publishing it
  would take a forced push; `gitCloneInto` imports a
  repository into an existing workspace project — the repository
  initialised in the folder, `origin`
  fetched in full, the branch checked out without overwriting a file
  already there (a clash fails and leaves the folder as it was), Apelin's
  own files kept out through `.git/info/exclude`. The untouched repository
  a new workspace starts with (`GitRepository.isUntouched`: HEAD unborn, no
  reference, remote or staged entry) is replaced, and put back on its
  branch when the import fails; any other `.git` is `conflict`.
  A project's own remotes (owner, 2026-10-31, issue #32;
  `GitService+Remotes.swift`): `gitRemoteList` names each remote and its
  address, never a user, token, query or fragment in it
  (`GitRemoteURL.shown`, `hidesCredential` when one was left out);
  `gitRemoteSet {name, url}` adds one, or points one at another address
  for fetch and push alike (its own `pushurl` taken away), fetching
  nothing; `gitRemoteRemove` takes one away with its tracking branches
  and any upstream record of it (`notFound`, reason `noSuchRemote`, when
  there is none). A name is `GitRemoteName`'s (letters, digits, `.`, `_`
  and `-`, at most 64, a letter or digit first, no `..`: never a path, an
  option or an address), an address `GitRemoteURL`'s (HTTPS with a host,
  no user, password, query, fragment or white space). A fetch, pull or
  push given an address where a remote's name goes is `badRequest`
  saying to add a remote at it first, never `noSuchRemote`.
  "Remote wins" (owner, 2026-10-31, issue #32; `GitService+Reset.swift`,
  ApelinGit's `GitReset.swift`): `gitResetPreview {projectID, remote,
  branch?}` fetches that branch alone (nil: the one the remote's HEAD
  names) into its remote-tracking branch, whatever refspecs the remote
  has, and answers what a reset would do (`GitResetPreview`: the remote's
  commit, HEAD, whether the histories are unrelated, the commits that
  leave the branch, the tracked files whose uncommitted changes go, the
  untracked or ignored files the remote's tree replaces, each list's count
  and its first 50, and what `apelin-project.json` becomes);
  `gitResetToRemote {projectID, remote, branch, expectedRemoteCommit,
  expectedHead, expectedURL?}` fetches again and, only while the remote is
  at that commit and address and HEAD at that commit (nil: none), else
  `conflict` with nothing changed, does what `git checkout -f -B <branch>
  <remote>/<branch>` does: the local branch of that name moved there and
  checked out, the index and tracked files the remote's, untracked and
  ignored files it lacks left alone, upstream recorded; it works as well
  on a history unrelated to the remote's. First it saves what it would
  lose on a new branch `apelin-backup/<yyyyMMdd-HHmmss>` (a number after
  it when taken), named in its result: HEAD's commit, with a commit on top
  holding the tracked files as they are and the files it replaces when
  anything is uncommitted or replaced. A local branch of that name that is
  not checked out and has commits the remote lacks is `conflict`. The
  project keeps its identity: the remote's `apelin-project.json` with this
  project's `projectID` in its one quoted place (`RepositoryManifest`,
  refused when it does not read), or this project's own, kept out through
  `.git/info/exclude`, when the remote has none; the icon likewise. Both
  are tasks that are not resumed.
  A repository's own `apelin-project.json` coming into a new workspace
  (owner, 2026-10-31, issue #32; `RepositoryManifest`): while the
  workspace's manifest holds nothing but its identity
  (`ProjectManifestIdentity.isBareWorkspace`, what `createEmpty` writes),
  the repository's file takes its place instead of clashing
  (`GitClone.Replacement`: settled before anything is checked out, the
  workspace's set aside and put back when the import fails), and the
  display name follows it. It keeps its `projectID` when that is a
  lowercase UUID no other project, conversation (`sessions/*/session.json`),
  build (`Builds/<id>/`) or memory record names, and nothing names the
  workspace's ID yet (`ProjectReferences`); otherwise the workspace's ID
  goes in its one quoted place (`ProjectManifestIdentity.replacing`, the
  transfer import's rule) and the file shows as changed in git. A
  conversation names its workspace from the moment it opens (its session
  reopens only on the ID it was made with), so the agent's git_clone
  always keeps the workspace's ID; an import the app runs before any
  conversation can take the repository's. The result says which
  (`projectFile`, `GitProjectFile`) and the ID the project has
  (`projectID`). A file that is not a JSON object with a `projectID`, or
  one whose ID appears twice where it must be replaced, is `badRequest`,
  the workspace left as it was; a file only in a subfolder is any file;
  a workspace whose manifest holds more (a declared build) clashes as
  before. Nothing in it runs and nothing is recorded as approved: the
  host's ledger holds no digest for an imported description, so a Strict
  build of it asks. Credentials are one per
  host (lowercased, with `:port` when named): a username and a token
  (`GitCredentialStore`, keychain service and access group
  `wiki.qaq.apelin.git`, `keychain-access-groups` on apelin-environment
  only, after first unlock, this device only, never synchronised), offered
  through libgit2's credential callback only to an HTTPS remote whose host
  is exactly that one, once per operation; an authentication failure is
  `denied` with reason `authenticationRequired`. `gitSettings`,
  `gitAuthorSet`, `gitCredentialSet` and `gitCredentialRemove` are the
  app's and the agent's (Settings ▸ Git, `Apelin/Interface/Settings/Git/`): the list names
  hosts and usernames, never a token, and the console refuses
  `gitCredentialSet` before sending it. github.com is signed in to with a
  code, the device flow `gh auth login` runs (owner, 2026-10-25;
  `GitHubDeviceFlow`, after cli/cli `internal/authflow` and cli/oauth
  `device`, tested in `Tests/GitHubDeviceFlow`): in the app, which has the
  network, with GitHub CLI's OAuth app (`178c6fc778ccc68e1d6a`, public in
  gh's source, no secret needed; GitHub's page asks to authorize GitHub
  CLI, which the page says first) and scopes `repo` and `workflow`; each
  poll waits a fifth longer than GitHub's interval, a `slow_down` takes its
  new one with two fifths; the token is gh's non-expiring kind, saved with
  the account's login (`GET /user`) through `gitCredentialSet`, never kept
  by the app. There is no token form any more: Settings ▸ Git ▸ GitHub
  signs in and out, another host's credential is one an agent saved
  (apelin_git_save_credential, which refuses github.com), listed under
  Other Hosts for removal. Sign In with GitHub is also a welcome page, after
  Model Providers (`WelcomeGitHubPage`), with the package repository's
  Create and Link under it. An agent's git call is checked by
  `GitHandler` to name its own session's project before it is forwarded.
  A repository on GitHub (owner, 2026-10-29; `GitHubRepositoryService` in
  `ApelinEnvironment/Git/`): `gitRepositoryCreate {name, visibility,
  owner?, description?}` makes an empty one — `auto_init` off, so no
  README, licence or `.gitignore`, and GitHub's defaults for the rest —
  with the github.com sign-in, on the account or in the organization
  `owner` names (the account's own login, however spelt, is the account:
  `GET /user` tells them apart); `visibility` is `public` or `private` and
  has no default. One request, not a task, answering `fullName`,
  `cloneURL` and `url`. The request is checked before the sign-in is read
  (`GitRepositoryCreateRequest.problem`: `GitHubName`'s name and login
  shapes, which the package repository's create reads too, and a
  one-line description of at most 350 characters); without a sign-in,
  `denied` with reason `authenticationRequired`. GitHub's refusals keep
  its words: a name the owner has is `conflict`, an organization the
  account may not create in `denied`, one it cannot see `notFound` naming
  it. `GitHandler` checks no project for it, as for the settings; an
  agent's passes `AgentRepositoryCreateRules` first. Tested by
  `GitHubRepositoryTests` (a fake GitHub); `i2-git-remote.json` sends a
  name GitHub would refuse, answered before anything reaches GitHub.
  An issue on a repository the user chose (owner, 2026-10-30;
  `GitHubIssueService` beside it): `gitIssueCreate {repository, title,
  body}` opens one on `owner/name` (`GitHubName.isFullName`) with the same
  sign-in, `POST /repos/<owner>/<name>/issues`, answering `{number, url,
  repository}`. The title and body pass `FeedbackRules.problem` with this
  device's paths and host name (`IssueReport`, which feedback's checks and
  footer are too) before the sign-in is read, `badRequest` naming the
  kind, and below the body goes feedback's footer. GitHub's refusals keep
  its words and say what blocks it (`GitHubAPI.createIssue`): a repository
  the account cannot see `notFound`, issues turned off there (410) or no
  permission (403) `denied`, GitHub's validation (422) `conflict`; without
  a sign-in, `denied` with reason `authenticationRequired`. Only the
  repository named is asked, never Apelin's in its place. Unscoped in
  `GitHandler`; an agent's passes `AgentIssueCreateRules` first. Tested by
  `GitHubIssueTests`; `i2-git-remote.json` names a repository with no
  owner, refused before GitHub.
  An empty workspace's manifest says `"buildSystem": "external"` (one
  without the key is read the same way): Apelin has no build description
  for it, so the agent builds with the project's own tools through
  `shell_run` and writes down how in the project's `AGENTS.md`; a package
  it installs comes from the workspace's own build script (Workspace
  builds, below). New Project
  takes an optional repository address for the empty workspace and sends
  it to the project's first conversation, where the agent's `git_clone`
  imports it; the app does nothing more.
  *Toolchains*: `ToolchainBackend`, implemented by `Packages/ApelinToolchain`
  through `RetargetToolchainBackend`, compiled only when that package is
  linked (`#if canImport`); without it setup answers `unavailable`. Setup
  keeps `Toolchains/jobs/<key>/job.json` (§3.4 stage, the task, a failure,
  and the installation ID of an install not yet registered or rolled back)
  per source and components and resumes from it; one setup per key runs at
  a time. The retargeted tree becomes `Environment/Artifacts/toolchain-<id>.deb`
  (`wiki.qaq.apelin.toolchain.<id>`, the bootstrap's architecture and
  layout, no Depends, no maintainer scripts, `control.tar.gz`; every entry
  root's, folders and executables 0755, other files 0644, links relative and
  inside the tree), handed to the host's `installPackage` as artifact
  `toolchain-<id>` with its SHA-256 and followed to the task's final `state`,
  never to apt or dpkg; the deb is deleted once the host has its copy. An
  install is reused only when the bridge has a record of it (job.json, or
  the registered toolchain of that ID): matching bytes without one go
  through the bridge again, so removal always has an installation to act
  on. `matchesToolchainDigest` also recognises RootHide's runtime branding:
  after validating its mark and page hash, it restores only that padding,
  CS_ADHOC and the first-page hash in memory, then requires the original
  whole-file SHA-256. Code, dependencies and entitlements remain covered;
  neither the installed tool nor its manifest is rewritten. The install is
  never abandoned: a cancel waits for irisind's answer.
  job.json holds the host's install task from `installPackage`'s answer to
  its end, so a setup resumed past it — re-run, or re-sent by the host under
  the same task ID — follows that task (`buildAttach`) instead of handing
  the package over twice; a task that ended without installing, or is gone,
  is submitted afresh.
  Setup takes the CLT releases `CommandLineToolsSupport.releases` lists —
  27.2, 27.0, 16.4, 15.3, 15.0 and 14.2 (owner, 2026-10-21, 27.2 on
  2026-11-06; each set up and self-tested on a device) — and refuses any other, before downloading,
  with the catalog's `unsupportedReason`: 12.4 for its arm64e C++, and
  16.2, 14.3, 13.4, 13.2 and 12.5, which passed but were dropped, as
  releases Apelin no longer sets up. `toolchainCatalog` lists only the kept
  releases (a product Apple lists that Apelin has not reviewed is left
  out, `ToolchainProduct.reviewed`); a kept one this device cannot run
  stays, with its reason. Each kept release records its package
  (`CommandLineToolsPackage`: product, SHA-256, address, size, the digest
  of its table of contents) and is offered from there when Apple's catalog
  no longer names it (2026-11-06: Apple replaced 27.0 with 27.2 and went on
  serving 27.0's file, and it left every device's list). The catalog's own
  entry wins, and the bytes are checked the same either way. A package
  Apple stops serving too is marked `withdrawn` and offered only while the
  catalog lists it, since no device could download it (#58: 27.0's address
  answers 403 from 2026-11-12, so the catalog now offers 27.2, 16.4, 15.3,
  15.0 and 14.2). Its review stands: 27.0 stays in `releases`, so a
  toolchain of it set up earlier, and a transfer file of one, still read.
  A download Apple refuses (403 or 404) says that the server refused the
  package and to pick another release if it keeps refusing.
  `.github/workflows/apple-catalog.yml` reads the catalog every day
  (`Scripts/check-apple-catalog.py`) and files one issue when a reviewed
  package can no longer be downloaded or a new release waits for a review;
  a withdrawn package's address is not asked again.
  roothide Bootstrap, the TrollStore one, runs none of them (issue #35;
  `HostSigning` in ApelinCore): it trust-caches nothing it installs and
  runs only a Mach-O carrying the CoreTrust-bypass signature its dpkg
  hook writes (Bootstrap-basebin `autosign.m`: its own `ldid`, then
  `fastPathSign`), and what Apelin signs is ad hoc and goes through
  irisind, never dpkg — on the reporter's iPhone clang was "Bad
  executable" at the self-test.
  It is known by the mark Bootstrap writes in its root, `.thebootstrapped`
  (`.bootstrapped` in its betas), which Dopamine-roothide refuses to
  jailbreak over. There every release carries that one reason, setup and
  a toolchain transfer import are refused before anything downloads or
  installs, `projectCheck` says it as `environment.device.toolchain`, and
  the welcome page's Build Tools says it in place of its introduction,
  which promises Settings, and lists no pair
  (`WelcomeEnvironmentIntroduction`).
  Real support would mean writing Bootstrap's signature on everything
  Apelin signs and installs, which nothing here can test; it waits for a
  Bootstrap device.
  Each release reads SDKs up to its Xcode's (`newestSDK`, major.minor),
  which the record keeps: the self-test compiles against the newest
  registered SDK the release reads. When none fits, the same setup task
  imports the newest compatible SDK from an enabled source first (`sdk`
  stage, import progress relayed with `phase`); with Swift it must also
  match the release's SDK major. Its actual identity is checked again after
  import. A resumed setup reuses the registered SDK, and cancelling cleans
  unfinished SDK staging. `projectCreate` binds a compatible SDK, and
  `projectCheck` fails a newer one (`environment.sdk.tooNewForToolchain`).
  Several toolchains live side by side, each under its own ID and package.
  Swift (`components: ["c", "swift"]`) is reviewed for CLT 14.2 (Swift 5.7.2,
  iOS 17.3.1+, LRCPC), 15.0 (Swift 5.9) and 15.3 (Swift 5.10), both iOS
  17.3.1+ and LRCPC — swift-frontend's two SHA3 sites, BLAKE3 hash_many and
  the symbol-graph edge set, are off Apelin's build path, and an A12Z ran
  every Swift case of both —, and 27.0 and 27.2 (Swift 6.4 and 6.4.2, iOS
  26+, LRCPC/SHA3/DotProd). 16.4 ships Swift 6.1.2 and does not offer it
  (`swiftUnavailable`): its swift-driver imports macOS's zippered
  availability check, which no iOS runtime exports (dyld stops it on iOS
  17.3.1 and iPadOS 26.0.1), the 27.0 rename is right only from iOS 26,
  and its swift-frontend needs DotProd and SHA3 (XXH3), so it could only
  serve where 27.0's Swift already does. Each self-tests against
  an SDK of its own major: Swift, Swift dylib, Swift async and, from
  Swift 5.9, Swift macro for
  each architecture the SDK has Swift interfaces for (arm64e only in the
  iOS 27 SDK). apelin-build hands Swift 5.9+ `swiftc` `-nonlib-dependency-scanner` (the
  tree has no libSwiftScan) and one module cache per toolchain and SDK,
  `Builds/.swift-module-cache/<toolchain>-<sdk>`. The retarget scheme (3)
  is part of the ID; scheme 2 keeps `libclang_rt.ios.a`, which `@available`
  links against. Scheme 3 (2026-11-22, issue #75: `otool -L` failed "can't
  find or exec … otool-classic" on a 15.3 toolchain) adds the siblings two
  tools exec by path beside themselves, which no load command names, so
  the dependency closure never found them: otool-classic, which `otool`
  (llvm-otool, cctools 1001.2 in 14.2 to 1040 in 27.x) execs for every
  flag, and `ranlib` (libtool by that name), which `ar` execs for its `s`
  (`ar rcs`). The entry points are clang, ld, lipo, dsymutil, strip, ar,
  ranlib, libtool, nm, otool, llvm-otool and otool-classic
  (`DependencyClosure.entryTools`); every reviewed release has both new
  ones (their package BOMs), and 14.2's, 15.3's and 27.2's were run on the
  Mac with and without them. Left out: llvm-otool's `-objdump` execs
  llvm-objdump, 15.3's strip execs ld-classic for `-x`, `-S`, `-u` or `-r`
  on an object file, and its ld (by its strings) for `-ld_classic` (15.0
  and 16.4 ship one too); 14.2's and 15.3's llvm-objdump and 15.3's
  ld-classic load libxar, which iOS lacks. A scheme 3 tree's self-test ends
  with two cases on arm64, after the Swift ones so neither keeps a Swift
  case from running: `ar` (`ar rcs`, then a program linked from the
  archive and run) and `otool` (`-hv`, `-L` and `-l` on that program).
  *Toolchains set up before scheme 3*: setting the release up again is a
  new toolchain beside the old one, under its own ID and package. A repair
  in place would change the tree's content digest under the same ID, and
  every project bound to it (by ID and digest) would stop building. The
  scheme 2 toolchain keeps its ID, files, package, record and bindings: it
  builds as before, Run Again self-tests it (without the scheme 3 cases),
  it exports, and a scheme 2 transfer file imports under its own ID
  (`ToolchainSetup.readableSchemes`; 27.0 can no longer be downloaded, so a
  transfer file is the one way to bring it to another device). The record
  keeps the scheme (`ToolchainRecord.retargetScheme`, absent for scheme 2:
  `predatesCurrentRetarget`, held to `ToolchainSetup.schemeVersion` by
  `RetargetSchemeTests`). Settings ▸ Toolchains says so on the toolchain's
  row, under the name (after Default; VoiceOver reads it with the row), and
  in full under its detail page's first section: from an earlier setup,
  set it up again to add otool and ar, or, for a release Apple no longer
  serves, the one that replaced it (`ToolchainRecord.replacedReleases`,
  27.0 → 27.2, held to the withdrawn packages by `RetargetSchemeTests`;
  `ToolchainDetailController.earlierSetupNote`, Argon's words). The app's
  catalog does not tick such a release and apelin_toolchain_setup does not
  refuse it, so it can be set up again;
  the new toolchain takes over as the default from the one it supersedes
  (`supersedes`: the same release, no fewer components), and every project
  keeps the toolchain it binds until it is bound to the new one
  (apelin_project_set_environment, or the user); the old one is removed in
  Settings once nothing binds it. 27.0 cannot be set up again (Apple no
  longer serves it): its toolchain gets otool from 27.2 set up beside it,
  or stays as it is. apelin_toolchain_list (`outdated`) and
  `# Environment` (a mark on its line, explained once after the list) tell
  the agent what fails, that `libtool -static -o <name>.a <objects>` makes
  the same indexed archive (run without ranlib on 14.2, 15.3 and 27.2),
  and that setting the release up again fixes it
  (`InstalledToolchain.earlierRetargetFacts`). A setup an earlier scheme
  staged (one that failed or stopped before Apelin was updated) keeps its
  verified download and makes the tree again (`Request.retargeted`), and
  an install of the earlier tree its job made and never registered goes to
  that tree's record or is removed through the bridge first
  (`releaseEarlierTree`). Per-release Swift requirements and clang-module CPU
  requirements are carried in the manifest, catalog and registered record.
  The release table in `ApelinToolchain/Support.swift` also records the
  reviewed Apple product IDs and package SHA-256 values, recommended SDK and
  actual verified SDKs. Changed source bytes are refused before extraction.
  The package comes down as 8 MB ranges, four in flight, each checked as
  before and checkpointed in order; its pbzx payload is decoded four
  chunks at a time and handed out in order, and file digests (packaging,
  the installed-tree check) run on up to four cores — about half the
  download and extract time on an iPhone 15 Pro and an A12Z.
  An unknown product ID is not accepted just because its version matches.
  `ReleaseCompatibility` turns that table into the `compatibility` snapshot
  returned in `toolchainCatalog`, stored in the toolchain manifest and
  `ToolchainRecord`, and read by the build worker. Older records still decode.
  CLT 16.4, 27.0 and 27.2 also record their required C++ runtime symbol,
  `std::__1::__libcpp_verbose_abort`. Catalog, setup and project checks look
  for the symbol in the fixed system C++ library before any tool is run,
  rather than guessing an OS floor from SDK versions.
  SDK imports do not consult it: a valid SDK may be stored without a compatible
  toolchain. Setup prefers the recommended SDK when available, then falls back
  to the newest compatible one. Legacy Swift's 17.3.1 bound is explicitly a
  verified-host policy, not an instruction-set requirement; the 26.0 bound of
  CLT 27.0 and 27.2 follows the semantics of their retargeted OS-version
  query. CPU features
  are evaluated independently. `cpuProfiles` covers A9/A9X and A10/A10X iPads,
  A11 iPhones, A12/A12X/A12Z, A13 and later, and M-series iPads, for explanation
  only; the kernel's feature flags remain the decision source. Static inventory
  and full decoder comparisons run without executing the inspected compilers
  (`StaticInventoryTests`, `Scripts/inspect-toolchain-imports.py`). Instructions
  in guarded paths are recorded separately from per-capability requirements.
  Only temporary Swift self-test executables carry `get-task-allow`, so
  iOS permits their private test dylibs in writable app data; compiler
  binaries and their libraries do not gain it. The download picker shows a
  release's requirements, from the same catalog fields, when its row is
  picked, before anything downloads.
  The self-test runs as mobile on the installed tree, the install root and
  the SDK by their `realpath`; only a toolchain whose installed bytes
  passed the C self-test is written to `Toolchains/registry.json`, with the
  bridge's installation ID and its physical path. A failed or cancelled
  setup removes what it installed through `removePackage` (or hands it to
  the registered toolchain of the same ID); a cancel also deletes its job.
  `toolchainRemove` goes through `removePackage` for the record's
  installation; when the bridge refuses because the package is gone and the
  tree is gone too, only the record is dropped; a tree with no regular file
  left is gone (roothide's package removal leaves every folder with its
  `.jbroot` link, which the session host then removes).
  `toolchainSelfTest` (Self-Tests ▸ Run Again) runs the installed tree's
  self-test again as mobile against the SDK setup used — removed since,
  the one setup would pick — and the registry keeps the
  new results, passed or not; a failure is a warning, never an
  unregistration; it is not resumed. Proven on the Mac by
  `ToolchainTests` and the session host's end-to-end test
  (`Tests/SessionHost/ToolchainEndToEnd.swift`: `apelin-environment-harness`,
  the real worker with a fake backend, against the install bridge and a fake
  irisind); on a device by `Documents/Console/scripts/t1-toolchain-setup.json`,
  `t2-toolchain-remove.json` and `t3-toolchain-side-by-side.json`.
- **Transfer files** (2026-10-21; `Operations/Transfer.swift`,
  `ApelinEnvironment/Transfer/`, `Apelind/Dispatch/TransferHandler.swift`,
  `Apelin/Interface/Transfer/`). A registered toolchain (`.apetc`), a
  registered SDK (`.apesdk`) or a project (`.apeproj`) goes from one device
  to another as one file, user to own device: nothing is uploaded, and the
  export's confirmation says so in a line. The app declares the exported
  types `wiki.qaq.apelin.toolchain-package`, `…sdk-package` and
  `…project-package` (conforming to `public.data` and `public.archive`, by
  extension) and owns them in `CFBundleDocumentTypes`, in the partial
  `Apelin/Resources/Info.plist` merged with the generated one (kept out of
  the target's resources by the synced folder's exception set), with
  `LSSupportsOpeningDocumentsInPlace`; no document icon, the system draws
  one from the app's. *The format*: a pax tar through zstd whose first
  member is `manifest.json` (`TransferManifest`: `formatVersion` 1, `kind`,
  `id`, `name`, `createdBy`, `created`, every payload member with its kind,
  size, SHA-256, execute bit or link target, and the kind's facts), every
  other member `payload/<path>`. A toolchain's payload is its retargeted
  tree as setup packaged it (its own `manifest.json` at the top), never a
  deb: export copies the installed tree back to those bytes
  (`ToolchainTransfer.exportCopy` in Packages/ApelinToolchain: every file
  checked against the toolchain manifest's digest, RootHide's runtime brand
  undone, folders and links as they are), and the importing device packages
  it for its own bootstrap with `ToolchainPackager`, so what irisind gets is
  always built on that device from checked bytes, never a deb's data member
  from elsewhere, and a toolchain moves between rootless and roothide (the
  file records the bootstrap and architecture it came from; the inspection
  says it is packaged again). Its facts are the record without its path or
  installation, the retarget scheme, the product, Apple's package digest
  and the minimum OS. An SDK's payload is its registered tree, with its
  record (no path); a project's is its folder: every tracked file and every
  untracked one its ignore rules do not name (an uncommitted new file is
  work, not junk). libgit2 applies nested `.gitignore` rules, negations and
  `.git/info/exclude` one path at a time; tracked files and their parent
  folders survive later ignore rules. Without a repository, an empty
  temporary repository in task staging reads the same `.gitignore` rules
  without changing the project. `apelin-project.json` always travels so
  the result remains importable. It carries `.git` without `hooks/`, `config`, `modules/`,
  `worktrees/`, `commondir` or locks; no `.DS_Store`, no repository nested
  inside, nothing from `Builds/`; with its identity (project ID, template,
  description digests for information only, the toolchain and SDK it binds,
  an HTTPS origin). *Export* (`transferExport{kind, id, createdBy}`, a task:
  `collecting` (items scanned), `hashing`, `packing`, `verifying` (each with
  its own measured byte total)) writes `Exports/<kind>-<id>/<name>.<ext>` in the
  data folder, replacing the item's earlier export, through a `.partial`
  swept at worker start. File hashing and writing check cancellation in
  1 MiB chunks; final archive hashing happens before the rename, inside the
  same failure/cancellation cleanup. Its `result` {export: TransferExport} is in the
  final `state` too. The app shares it with the share sheet anchored to the
  `…` item and deletes the folder once a share completes. *Inspect*
  (`transferInspect{source, fileName}`) reads the manifest alone and answers
  the summary, the file's size, `problems` (which make it not importable),
  `notes`, `existingID`, a project's `suggestedName`. *Import*
  (`transferImport{source, fileName, kind?, projectName?}`, a task) checks
  the same before it is accepted, then reads the whole file into its
  staging (`TransferArchiveReader`: the first member must be the manifest,
  ≤ 64 MB; every member listed once, of its kind, no NUL, absolute name,
  `..` or depth past 64, names folded for APFS; folders made and checked
  with `lstat`, files `O_EXCL | O_NOFOLLOW`, 0755 or 0644; each size and
  SHA-256 the manifest's; links relative and staying inside; no hard link
  or special file; nothing missing; ≤ 32 GB and 1,000,000 members) and only
  then runs the kind's path. A toolchain: `importTree` verifies its own
  manifest (identity, the ID setup derives from source, the tree's scheme
  (2 or 3), minimum OS and components, a release `CommandLineToolsSupport` still lists from a
  source it reviewed, host and Swift requirements, exactly the files and
  links it lists, each matching), the record's `contentDigest` must match,
  a registered one of that ID is refused (`conflict`); then setup's path —
  the self-test's SDK (fetched from an enabled source when none fits),
  `ToolchainPackager`, the bridge, the self-test on this device, the
  registry only if it passed, removal through the bridge otherwise — under
  the job record `Toolchains/jobs/import-<id>/`. An SDK: its tree must have
  `SDKSettings.json` at the top, is inspected by `SDKInspector` like any
  import, must be the ID and digest the file names, a registered one is
  refused, and it is registered with origin `transfer <file>`. A project:
  no `.git` anywhere but the top (compared without case); a new project ID
  written into `apelin-project.json` by replacing its one quoted
  occurrence, nothing else changed (so the Confirm ledger has nothing
  approved under it and two folders never share an ID), the file then in
  its written form (`ProjectManifestFormat`); `.git` given a
  fresh minimal `config` (the HTTPS origin kept) and dropped with a warning
  if it does not open; moved into `Projects/<name>/` by
  `renamex_np(RENAME_EXCL)` — `projectName` taken is `conflict`, absent the
  first free `<name> <n>`. Nothing in it runs and nothing is recorded as
  approved. A `source` is the app's descriptor (`file`, rewound before each
  read), or a file in `inbox/` or `Exports/` (an export's folder names its
  one file), canonicalised; a named file's extension must be its kind.
  The app's flows: Open in Apelin and launch URLs (`SceneDelegate`) and the
  pickers (Toolchains ▸ + ▸ From File…, SDKs ▸ + ▸ From Files… for an
  `.apesdk`) open the file read-only under its security scope and keep only
  the descriptor; `TransferImportController` shows what it is and what it
  needs, then follows the import on `EnvironmentTaskController` (whose `…`
  menu has Show Log, every event). Export… is in the Toolchain and SDK
  pages' `…` menu; project export has no page yet (the project list is a
  stand-in), so it is the operation and `TransferExporter`'s project case.
  Tested by `TransferTests` (round trips of each kind across two homes, a
  failed self-test removed, the other bootstrap, an unsupported release, a
  tampered member, members leading out, extra and missing members, a newer
  format, a nested repository, name collisions) and
  `ToolchainTransferTests`; on a device by `transfer` and
  `transfer-project` (regression) and `transfer-toolchain` (manual: a GB
  file).
- **The console** (format in `Documents/Console.md`) runs the app headless
  from a JSON script: `-apelin-console <path>`, or
  `~/Documents/wiki.qaq.apelin/console/inbox/*.json` at launch and on every
  foreground; results as JSON lines in `console/out/<runID>.jsonl` and the
  unified log (`wiki.qaq.apelin`, `console`). It calls `ApelinService`, the
  one typed surface — one async method per operation — that the UI and the
  agent's tools (over `ChannelTransport`) call too; `ApelinService.app`
  (`Apelin/Service/`) binds it to `DaemonClient`. The runner is the
  `ApelinConsole` library (ApelinCore and ApelinProtocol only), given an
  `ApelinService`, a `DataFolder` and a log sink; the app keeps the binding
  and the launch and foreground hooks (`Apelin/Console/`). A step answering
  a task handle, or an attach answering an unfinished batch, follows the
  task to its end (an attach by ID reads a task an earlier run started). A followed task
  is announced by a `step.task` line, so a launch after the app died
  mid-follow re-attaches to that task after the last event written and
  finishes the run; after a successful `respring` the run waits up to
  15 s for the app to go before the next step starts (a `step.note` if it
  survives), so a run that stops right after it goes on at the next step;
  anything else left running is
  `run.interrupted`. `make harness` tests it against a fake transport
  (`Packages/ApelinKit/Tests/ApelinConsoleTests`): every typed `ApelinService` method once,
  from a switch over `AppOperation` with no default, so an operation added
  without a method does not build; the runner; and every script in
  `Documents/Console/scripts/` — one per domain, which together must call
  every operation. A new operation gets its row there and a step in its
  domain's script. `Scripts/device.py` runs them on a vphone or device from
  the Mac (`Documents/Console.md` ▸ From the Mac): it drops a script, quits
  an idle app and launches it (never through another app: on an iPad that
  app keeps the focus), follows the output, opens the app again after a
  respring, and keeps the lines in `build/Device/<target>/`. What a script
  needs, sets up, does while it runs (a session host or app killed by a
  watcher on the device), checks and cleans up is its entry in
  `Documents/Console/device-harness.json`, beside the suites; every script
  has one, a script that cannot run unattended says why under `manual`, and
  every other one is in `regression` (`make check` runs `device.py lint`).
- **The replay** (`Packages/ApelinKit/Sources/ApelinReplay`, ApelinCore and
  ApelinProtocol only) is how the UI works where no apelind runs:
  `ReplayTransport` answers `ApelinService` from event streams the console
  captured on a device — the latest reply whose request matches, else the
  latest of that operation, else `unavailable`; a task's start, then its
  events by long-poll attach, paced as recorded or at once; an agent
  session held at each `waitingForApproval` until `agentApprove`; no
  descriptor, no state that changes. Its `Fixtures/` resource (`replies.json`,
  `tasks/<name>.json`) is written only by
  `Documents/Console/demo/make-replay-fixtures.py <capture>` from the demo
  scripts' output beside it: the bootstrap folder, hostnames, model and
  kernel build scrubbed, logs trimmed, seq renumbered without gaps, and
  nothing written if a key, a Mac path or a device identifier survives.
  `ApelinReplayTests` (`make harness`) reads every fixture strictly through
  the protocol types — a field a type does not know fails — with a shape
  table for the event payloads ApelinProtocol has no type for, checks seq
  from 1 to a final `state`, and replays tasks through `ApelinService`. A
  protocol change that breaks a fixture means a new capture, not a hand
  edit. It is linked into nothing; the app selects it by a launch argument
  (`Documents/Plan/Handoff.md` ▸ the replay), never by build flag, and it
  never links into apelind or a worker.
- **Agent sessions** (`Apelind/Dispatch/AgentHandler.swift`,
  `Packages/ApelinAgent/Sources/ApelinAgentWorker`). `agentOpen` comes
  from the app, or from an agent for its own project (Conversations,
  below): the host resolves the project by `projectID` or `projectName`
  (canonical `Projects/<name>`, its `apelin-project.json` id), makes the
  `agent` task, spawns `apelin-agent` with the session id as its instance and
  hands it the request with the project filled in — one open of a session
  at a time (`Session/Agent/AgentOpenTurns.swift`): an `agentOpen` of a
  session already being opened waits for that one to answer, in the order
  they came, then makes every check of its own and answers the live task
  it registered; another session's open never waits, a failed open frees
  the session for the next, and a waiter whose request is cancelled leaves
  the line and opens nothing (`cancelled`); provider (`githubCopilot`
  default, model default `claude-sonnet-5.5`), reasoning effort, service
  tier, approval mode, Ask Before Using the Screen (`asksBeforeScreen`,
  absent read as on, so an older caller cannot turn it off; an agent's
  open takes its opener's, an agent's message changes none), an optional
  first `prompt` and `closeWhenFinished` (the task ends with the first run,
  for headless runs) ride on it. So does `hostRestarted`, the host's alone
  (owner, 2026-10-29; `Session/Agent/AgentHostRun.swift`): what a caller
  sends is dropped, and the host sets it on the app's open of a
  conversation it names by `sessionID` that no message has reached in
  this host's run — an in-memory set, empty whenever the host starts,
  marked once the open's own prompt or an `agentPrompt` the worker took
  has reached the session, so Compact…'s open alone, or a worker that died
  before the user's message, leaves it due. The worker, when the
  transcript it read back is not empty, tells the model once, in the next
  message's `<system-state>` (below); a new conversation and one an agent
  opened are told nothing (`Tests/SessionHost/AgentHostRunChecks.swift`,
  `HostRestartNoteTests`). The tier last chosen is kwwk's
  `AgentState.serviceTier` (kwwk 0.1.100 and later), which its loop sends
  with every turn. The agent wraps kwwk's own stream in `NetworkRecovery` (2026-10-29);
  native compaction stays on, since the session names it itself
  (`NativeCompactionFallback.configuration`). An attempt the network failed
  before kwwk had any of the reply is handed to kwwk only once
  `NWPathMonitor` has a route again, or after 30 s, so kwwk's own retries
  (from kwwk 0.1.118 eight attempts over 68 to 91 seconds of backoff, and
  300 s without a byte before a request times out; five attempts in about
  fifteen seconds and 60 s before) go out when they can get
  through and kwwk still counts them; a failed TLS handshake
  (`NSURLErrorSecureConnectionFailed`), which kwwk never retries, is asked
  again here at most twice, 1 s apart. A failure after text, thinking or a
  call has streamed is kwwk's alone to take back and retry, a certificate
  error is never retried, and no tool runs twice: kwwk runs a call only once
  its message has settled. Stop also cancels the wrapper's stream creation,
  forwarding and retry waits, not only its wait for a network route. Those
  waits use a one-result `AsyncThrowingStream`, never a task group whose
  scope would wait for a provider that ignores cancellation. Cancelling
  releases the local waiter and cancels its operation; a provider may still
  finish late, but its result is discarded and the relay checks cancellation
  before forwarding another event. An aborted outer stream keeps the model
  identity and the partial reply already delivered. A shared output lock
  publishes one terminal event and its final result together when normal
  completion races Stop. The journal's intermediate relay uses the same
  cancellation boundary, so it stops consuming and retaining a stopped
  request. `NetworkCancellationTests` covers hung creation and streams, a hung
  TLS retry, late output, terminal races, journal lifetime, session close,
  and another prompt after abort or same-ID reopen while the old provider
  is still open. Title generation uses the same cancellation boundary around
  model/credential resolution, stream creation and completion: Stop, close
  and its 20-second timeout release the waiter even if the provider does not
  cooperate. Cancellation is checked again after each setup wait, before a
  request starts, and before a title is saved. Tests also cover a title stuck
  reading credentials and a title stream that never ends.
  The on-device isolated probe passes the network-layer cases, with data
  types/collections adapted; the actual Swift 6.1 tests (including session,
  title and reopen cases) and full `make check` still need a capable build
  host. An installed-device Stop/close/reopen check is still owed.

  its message has settled. The wait for a route is said at once
  (`waitingForNetwork`), so the reader is told the device is offline the
  moment the first request fails, not after the retries run out.
  A failure says why where the agent can tell (owner, 2026-11-14;
  `FailureReason`, the reasons of ApelinProtocol's `AgentFailure.swift`): kwwk's own
  reading of it (`ProviderFailure.category`) and whether there is a route
  come to `offline`, `network` (a route, and a provider out of reach: a name
  that does not resolve, a connection refused, dropped or not made
  securely), `timeout`, `authentication`, `quota`, `rateLimit`, `server` or
  `contextOverflow`, which the `error` event carries as `reason` beside the
  provider's words; a refusal, a request the provider would not take and
  anything that is not a model request carry none. It is an
  `ApelinError.Reason`, as an error reply's is, open-ended on the wire and
  in the log, so one a peer does not know still reads.
  A sign-in is exchanged or renewed when a session opens and when a message
  changes its provider, with the app's send waiting behind it, and kwwk's
  own request gives a connection that answers nothing five minutes:
  `ProviderResolver.resolve` gives it 20 s (`exchangeWait`, `Deadline`,
  which stops waiting whether or not the request answers its
  cancellation). One that fails is `ProviderResolutionError.unresolved`
  with the same reasons, answered `unavailable` with that `reason`
  (`AgentWorker.signInError`; `internal` in the provider's words when it
  has none), and a sign-in that is not saved stays `denied`, from
  `agentPrompt` too, which used to answer the error's Swift description.
  Prompt, steer, abort, compact, approve and close go
  to that session's running worker and to no other. A stop always ends
  the turn (#59: a conversation whose tool call waited on something that
  never answered could be neither stopped nor continued, since the run
  went on until the call returned and every later message queued behind
  it). Three bounds, each for what the one before cannot reach.
  `ToolRunner.run` no longer waits on a call once the run is stopped: the
  call is cancelled, given `stopGrace` (2 s) to end in its own words (an
  approval denied, a command's output up to where the host killed it) and
  then left, its answer unread, with `ToolStoppedError` as the result the
  model reads, which says the work it started on the device may still
  finish; a build or a load check the call was reading is cancelled with
  it (`ChannelHostBackend.read`, `buildCancel`, `confirmLoadedCancel`: a
  check's listen of minutes would otherwise hold its stream and apelind),
  while an install, a toolchain setup, an SDK import and a git transfer go
  on by themselves.
  The worker then gives the stopped run 20 s to end (`WorkerState.stop`,
  `AgentSession.StoppedWork`): one that has not, a model request, a
  sign-in's renewal or a compaction that does not answer its
  cancellation, has its task ended `cancelled` with an `error` saying so
  (reason `unstopped`, which the app says as "Did Not Stop in Time" and
  "Apelin ended this reply. Send a message to continue."), and the
  process exits. Until 0.4.8 the app's Stop (`agentAbort`) stopped the
  session past this watch, which only the host's task cancel reached, so
  a run that did not hear its cancellation went on working however often
  Stop was tapped (owner, 2026-11-21, #67; `StopWatchTests` sends
  `agentAbort` over a real channel to a run that never ends, and
  `StopTests` stops a turn in kwwk's wait to ask again, the wait for the
  network, a reply cut off halfway, a request never answered, with a
  message queued, in a compaction and in the title's request, each ended
  within 3 s, all against a provider on the Mac). And the
  host gives the worker 10 s to take the stop at all
  (`AgentHandler.abort`, `Patience`): one that does not is ended
  (`WorkerSupervisor.end`: its channel closed, which ends its task, and
  the process killed unless it was reaped already). Either way the app
  reads the task's end as the turn's, and the conversation opens again on
  its next message with the transcript its last finished run left; a run
  that ends by itself in time loses nothing. The worker refuses a
  second `agentOpen` with `conflict` from its first suspension, and frees
  the place if the open fails. Its log, `sessions/<id>/events.jsonl`
  (`SessionEventLog`), joins streamed `textDelta`/`thinkingDelta` into one
  record of its kind, written at 512 bytes, 250 ms after its first delta,
  before any other event and on close, so a kill loses at most that
  pending text (2026-10-29: one reply had written every provider delta as
  a line, 684,540 of them, and reopening it took 104 s on a device). It is
  opened in one pass that decodes only the lines a session needs (its user
  message ids, whether it has a title, the approvals left waiting, turn and
  compaction boundaries, and the last number). A reopened session has no
  running model task: before its replay boundary it appends `finished(aborted)`
  for a turn with no end, and `compactionFinished(cancelled)` for a compaction
  with no end. Otherwise a historical prompt or reconnect leaves readers
  showing Running forever, and Stop has no live run to end. Recovery keeps
  every old record, is idempotent, and is never a new live completion.
  `InterruptedSessionTests` covers recovery, repeated opens and a subsequent
  prompt; the reader and long-log tests cover idle state and selective decoding.
  An on-device scanner probe passes synthetic histories and the failing log
  read-only; full session tests and installed UI validation remain owed.
  A reattach replays from disk outside the log's actor
  while appends go on, so an open answers at once and a send never waits
  behind the history; a line that will not decode stands as an `error` of
  its number. Beside it the worker keeps the conversation's diagnostic
  journal (owner, issue #27; `ApelinAgent/Journal/`), which Settings ▸
  Logs lists under Chats: `Journal/Agent/<session>.log` in the data
  folder, its levels made as mobile without following a link (Dog's own
  files stay at the top of `Journal/`), in Dog's line format — a
  `[Category]` line at each change, `* |<level>| <yyyy-MM-dd_HH-mm-ss>|
  <message>`, a line break in a message written `\n` so no tool output
  starts an entry —, appended across reopens, formatted and written on a
  queue of its own, never on the session's actor, and only while the file
  is a regular one of mobile's with one link (`DiagnosticJournal`). Past 2 MB it becomes `<session>.old.log`,
  replacing the one before; each open keeps the 100 journals written last.
  `SessionJournal` writes, by category: Session (open or reopen with
  provider, model id, API wire and the endpoint's host, never a key; an
  open that failed; model and mode changes; close), Model (each run's
  start and end with its finish reason and tool count, a run's error,
  every model request that ended on an error with its HTTP status,
  provider code and request ID — `observingRequests` inside
  `NetworkRecovery` —, a reply that failed, kwwk's retries, a wait for
  the network, a partial reply discarded, a title that failed), Tool
  (`Started call=<id> tool=<name> session=<id> at=<ms>` with the
  arguments, then `Ended call=… status=…` with start, end, duration, the
  result and, where it was decided, a `detail`), Approval (asked, with the
  call and reason; resolved, with the decision and the wait) and
  Compaction (started — automatic from kwwk's `compactStart`, or
  requested by `agentCompact` — with the messages, tokens and window and
  the model; whether the native compaction answered, had no summary or
  failed with its status, `observingCompaction`; ended with the outcome,
  `summary=native|local`, the messages compacted and tokens after, or
  failed with its duration, the HTTP status a request had meanwhile and
  the error). A call's status is `succeeded`, `failed`, `denied`,
  `cancelled`, `timed-out` or `interrupted`: the runner notes a refusal,
  a stop or a timeout where it is decided (`ToolCallOutcome`: the policy's
  `deny`, the user's decline, the host's `denied`/`timeout`, shell_run's
  `timedOut`, an extension's `timeout`, apelin_web_fetch's 30 s), kwwk's
  `toolExecutionEnd` ends the call with it, a call still running at close
  or when the host closes the worker's channel (`WorkerMain`'s `onClose`)
  ends `interrupted`, and one the journal shows started and never ended is
  ended `interrupted` when the conversation opens again, so a crash leaves
  no call that looks as if it were running. Every line is redacted first
  (`JournalRedaction` over ApelinCore's `LogRedaction`, every rule linear
  in the text and a long text redacted only as far as it can be kept,
  then cut): tokens and keys by their shapes (`ghp_`, `gho_`,
  `github_pat_`, `sk-`, `oc_sk_`, `xai-`, `glpat-`, `hf_`, `gsk_`,
  `sk_live_`, AWS, Slack, Google, JWTs, private keys), Bearer and Basic
  values, fields, headers, environment variables and options named like
  a secret (`isSecretName`, inside JSON written as a string too), a
  password in an address, e-mail addresses, mobile's home (`~`), the
  install root, roothide's `.jbroot-<id>`, root's home, an app
  container's ID, and the device and network identifiers feedback refuses
  (`PrivateShapes`: UDIDs, serials, MAC addresses, local addresses and
  names, the device's own name); an endpoint on the local network is
  named `local-endpoint`. Arguments keep their shape, each string redacted
  and then cut to 256 bytes, the whole at most 1 KB; a tool that returns the user's content (the
  file read tools, file_show, memory and skills, apelin_conversation_read,
  apelin_web_fetch, logs and crashes, the screen and its UI tree) is
  recorded by its size alone, any other result by a redacted summary of
  at most 512 bytes, an error at most 4 KB, each cut marked
  `… [truncated from <n> bytes]`. The app's own `Conversation` lines go
  through the same redaction and onto one line (`LogText`). Tested by
  `SessionJournalTests`, `JournalReviewTests`, `LogRedactionTests`,
  `LogRedactionAttackTests` and `Tests/Journal`. `agentCompact` (the
  app's alone, 2026-10-24) compacts the conversation between runs with
  kwwk's own compactor, as it does when the context fills — natively where
  the provider can —, answers once begun (`conflict` while a run or
  another compaction goes), writes the transcript when done, holds back a
  message sent meanwhile until it ends, and stops on `agentAbort`. Both
  compactions put `NativeCompactionFallback` in front of kwwk's native
  one (2026-10-28): a native reply that brings no summary back — kwwk's
  "Anthropic compaction returned no summary", for the 200 whose
  `compaction` block is null, which Anthropic documents for a tool called
  in place of the summary — falls back to kwwk's own summary, where kwwk
  alone failed the compaction and, with the context full, the run ("context
  is too large and compaction failed: …"). From kwwk 0.1.127 kwwk itself
  goes on to its summary after a native compaction that failed in any
  other way (a status, a transport failure, a refusal, past its retries),
  and only a refused sign-in or a cancellation fails the compaction there;
  a spent allowance is marked not to be asked again on the native step
  too (`SpentAllowance`), so it gives up at once and the summary, asked of
  the same account, ends on its first answer. Task events: `prompt`, `title` {text},
  `projectNameSuggested` {name} (only a concrete project intent),
  `steer`, `queued` {id, text, attachments} (only an explicit insertion
  into the active run; its `prompt` uses the same id when the model takes
  it). A message a chat channel sent says so in `source` (`ChatChannel.weChat`)
  — on the `prompt` or `queued` payload, kept with the waiting message
  (`PendingMessage.source`) while it waits — and the app writes it over the
  bubble where a message from another conversation writes `from`. Idle reader Send with no backlog reserves a durable handoff
  directly, never a waiting message; preparation and the subsequent run
  own the slot before suspending. New, idle and stopped-empty chats take
  this path. Later arrivals wait in FIFO order. Stop or preparation
  failure recovers an untaken direct handoff into the paused queue.
  Other ordinary Send goes to the session-owned `PendingQueue`, persisted
  before acceptance in `pending.json`, not kwwk's steering queue. A
  `pendingQueue` {messages: [{id, text, attachments, editing, sender?, source?, delivery?, modelChoice?}], paused}
  snapshot replaces the app's waiting list; it is not conversation history.
  One message starts a new run after the previous run succeeds. The app's
  Stop cancels the current run, waits for the host to stop its shell calls,
  then requests Resume Queue: existing input continues in FIFO order once
  the old run and preparation have settled. An empty stopped queue stays
  paused. Stop-and-delete, source stops, failed runs and recovered sessions
  keep input paused; Resume Queue or a fresh reader Send continues it.
  A source delivery or duplicate retry never resumes a paused queue.
  A newer Stop or Rewind supersedes an older restart; the app invalidates
  unsent Stop continuations on Rewind/close, and the session checks the Stop
  generation after awaiting cleanup. `agentQueue` is app-only: hold/edit/resume
  reserve an editor's message, delete removes it, reorder names the complete
  set of current IDs, and steer explicitly inserts a chosen message into
  a live run. Preparation rechecks the queue revision and stop generation
  after every suspension before consuming anything. Durable handoffs keep
  input across a crash between taking it and saving model history.
  `queueDropped` {ids} remains for legacy steering receipts and source
  messages; ordinary pending messages never return through it. Source
  messages use the same durable FIFO, not kwwk's follow-up queue. The sender
  chooses `delivery: queue|steer`: queue starts a separate run after success;
  steer is inserted at the active run's next input boundary without killing
  tools or bypassing approvals. Source stops, failures and reopening retain
  input paused. Each reader input retains its own credential-free model choice,
  resolved only at dispatch; source input never brings the sender's model.
  Rewind claims the history boundary before stopping, settles consumed
  handoffs, then clears all waiting input (including holds and unconsumed
  handoffs) after replacing history. Seen IDs stay, so retries cannot revive
  the cleared queue. The app's existing refillComposer restores only the
  selected original message and attachments, under a fresh draft ID. A
  code-only restore pauses but keeps input. A stale Resume rechecks the Stop
  generation after its awaits. At dispatch, `conversationMessageQueued` becomes
  `queued` {id, text, from}; only the matching model `messageStart` emits
  `conversationMessageTaken`, mapped to `prompt` with the same id and from.
  The app shows that source above the active thinking row and outlines its
  bubble in green. A queued source never replaces the active source until
  taken. Source messages carrying `from` never return to the reader's
  composer. Text plus the exact user-message timestamp match acceptance,
  so a runtime aside cannot consume another message's entry.
  `messageStarted`,
  `messageDiscarded` (kwwk gave up the message streaming since the last
  `messageStarted` and asks for it again: its text and thinking are not the
  reply), `reconnecting` (a failed model request is being made again:
  kwwk's retry, or a failed handshake `NetworkRecovery` asks again),
  `waitingForNetwork` (a request failed with no route to the network and
  waits for one, `NetworkRecovery`'s wait), `toolCallPreparing` (the model began writing a
  call, which `toolCall` follows once its arguments are whole), `text` and `thinking` (streamed text coalesced
  to ≥ 512 bytes or 250 ms), `received` {tokens} (the output tokens the
  run has received so far: what streams of a message — text, thinking and
  a call's arguments alike — estimated by ApelinProtocol's
  `TokenEstimate`, each message that has ended at the provider's
  `usage.output`, or its estimate when that is 0; the session records it
  at most every 250 ms and at each message's end, never per delta
  (`OutputTally`), the relay sends only the latest with its next flush,
  and each run counts from nothing), `message`, `toolCall`, `toolResult`,
  `approvalRequested` {approvalID, toolCallID, tool, arguments,
  workingDirectory, projectID, fingerprint, reason, allowsSessionScope,
  detail} followed by `state` `waitingForApproval`, `approvalResolved`
  followed by `state` `running` when none is left, `notice` {title?, body}
  (`apelin_notification_send`, between its `toolCall` and `toolResult`; the host posts
  it, Notifications above; the transcript shows only the call),
  `runModeChanged` {mode, why} (`apelin_run_mode`, 2026-11-11: the
  conversation's own run mode, which the app writes where the pill reads
  it), `error`
  {message}, `recoveryContinues` (the automatic turn-limit recovery's internal
  boundary; the following `finished` is not announced), `finished` {reason}, `compactionStarted` and

  it, Notifications above; the transcript shows only the call), `error`
  {message, reason?} (`reason` one of `AgentFailure.swift`'s, absent when
  the agent names none), `finished` {reason}, `compactionStarted` and
  `compactionFinished` {outcome: compacted, tooShort, cancelled or failed,
  messagesCompacted?, message?, summary?} (`AgentCompactionResult`; only
  `agentCompact` records them — kwwk's own compaction as the context fills
  is no event). `contextUsage` {tokens, window} (2026-11-02), how full the
  conversation's context is by the measure compaction goes by, recorded
  when a run ends and once a compaction has ended: the composer shows it
  as a ring, whose tap offers `Compact Context…`. `summary` (2026-10-28),
  when compacted, is what the
  messagesCompacted?, message?, summary?} (`AgentCompactionResult`;
  `agentCompact` and the agent's apelin_conversation_compact record them —
  kwwk's own compaction as the context fills is no event). `summary`
  (2026-10-28), when compacted, is what the
  conversation goes on from as the reader reads it: the history and
  current-turn sections of kwwk's recap, unescaped, without its markup or
  its file ledger (`CompactionRecap`; a recap of another shape whole),
  bounded by the recap's budget, about 1,800 tokens; it stays in the
  session's log, so a reopened session's replay carries it, and an event
  recorded before it has none. The reader's own changes (2026-11-06):
  `usage` {input, output, cacheRead, cacheWrite} after each reply's
  `message`, as the provider counted it (`input` is what it read fresh), which
  the transcript sums per turn under the turn's last reply with the turn's
  time; `checkpoint` {id} once the work tree is saved before message `id`'s
  run (`gitCheckpointSave`, by the agent before the run starts, at most 5 s,
  under `refs/apelin/checkpoints/<id>`, never for a message that joins a run
  going); and the history's changes, each the app's alone and between runs,
  each recorded after what it changes so the log stays append-only:
  `historyRewound` {id} (`agentRewind`: the run stops, and the message and
  everything after it leave the model's conversation), `messageEdited` {id,
  text} and `replyEdited` {id, text} (`agentEditMessage`; nothing is sent
  again), `replyDeleted` {id} (`agentDeleteReply`: the reply ending message
  `id`'s turn). Each message is found in the model's conversation by its
  anchor (`anchors.json`: the digest of the text the model got, what the
  reader typed in it), or for one sent before anchors by its text; one a
  compaction summarised is refused. A reopened session's replay ends at a
  change of the history it has not seen, as at a compaction (`SessionReplay`).
  An event the worker relays from the session's own log — a fork's whole
  history, a reopened session's replay — carries `historical` and `at`
  beside its payload, seconds since 1970, when the record was written: the
  host numbers and stamps every event with the moment it relayed it, so
  without `at` a whole fork read as a single second and its turns as no
  time while running and none thinking.
  `agentFork` reads the conversation `messages.jsonl` kept through message
  `id` — the segment that holds it, cut after it, so a turn a later
  compaction replaced is still the context it was read in — including image
  bytes, untruncated tool results and provider metadata, rather than
  reconstructing model messages from the visible log. A session that
  predates the log, or a message it cannot find, falls back to the snapshots
  below. Its boundary is either
  a direct `userMessage` or a source message's `conversationMessageTaken`;
  a queued-but-untaken source is never a model-history boundary. `forks/<message-id>.json`
  references immutable SHA-256 objects under `forks/objects/`; each completed
  turn is sealed, so later edits, rewind and compaction cannot rewrite it.
  Those snapshots are no longer written for a new turn: the log holds every
  turn, and the manifests stay readable for the sessions that have them.
  A version 2 manifest names only the turn's messages, and the turn's UI
  records are derived from the append-only event log when the turn is
  forked: the log still holds every turn after an edit, a rewind or a
  compaction, so a copy per turn only made every turn — and every fork —
  write the whole history again. A version 1 manifest kept one object per
  record, and that copy is what shortened a fork's visible replies when it
  had been written from a reopened session's opening summary; it is still
  read, and its list is used only when the log no longer has the turn.
  Deriving the records is what repairs such a snapshot — a sealed one is
  never rewritten to do it.
  The session captures complete model-message boundaries, then seals at run
  end and before destructive edits/manual compaction. The model's
  conversation lives in `messages.jsonl` beside it: one line per record,
  appended and never edited — a `snapshot` line when a compaction, a repair
  or the reader's edit rewrites it, and an `append` line for the messages
  finished since, written after every kwwk event (a tool's result enters the
  conversation without a `messageEnd`, and a session killed in its first
  turn used to save nothing at all). A conversation is its last snapshot and
  the appends after it; what a compaction replaces stays in the file, which
  is what a fork of an older turn reads. Appending a tail after the
  conversation shrank is refused — a compaction, a repair and an edit each
  start a segment of their own. Each checkpoint line also records the anchors
  and the last event sequence it represents, only after a complete tool batch;
  recovery reuses the newest saved sequence whose exact model messages are a
  prefix of the repaired conversation, never pairing a partial approval or
  tool tail with the saved model boundary. `transcript.json` is still written at each
  run's end, for a build that predates the log. A state that lost messages
  is restored from the saved conversation before a prompt, and a history
  that comes back empty while the log took messages is read back from the
  last saved boundary — or the reader is told it could not be.
  The interruption events a reopening writes are what let a transcript a
  killed process left in the middle be read as a run that stopped. An outstanding tool
  call cannot replace the last resumable boundary. A fork copies its selected
  version and its ancestors' objects, so removing the source session does not
  remove the fork's model context. A missing legacy snapshot is seeded only
  from surviving messages, never invented from a truncated UI log.
  Whether a run is going is the app's own record (`ChatRecord.run`:
  running, stopping, ended), never inferred from the events it happens to
  have read: a task that ended while the app was away, or a session the host
  no longer serves, leaves a turn that otherwise still looks as if it were
  going with nothing left to stop. A task's end clears the replay it was
  reading past, and the app reconciles with `agentList` at launch and
  whenever it comes back in front.
  The app starts the new session with an empty event projection and replays
  its own log; historical events must not repeat business side effects.
  The fast opening scan is only a summary, never snapshot input. The first
  history snapshot after reopening strictly reads the full event log once;
  later snapshots use that complete cache plus appended records. A failed
  read leaves no partial cache. Fork copying collects the union of ancestor
  references and the selected snapshot's verified bytes, then atomically
  publishes one binary `forks/objects/inherited.plist` (version 1) before
  publishing ancestor manifests. It owns every byte; no parent links or hard
  links remain. Each archive key and SHA-256 digest is validated on opening;
  loose objects remain readable and new captures may add loose objects beside
  the archive. Selected bytes are reused only within that fork transaction,
  still checked against their digest, never fetched again from an advancing
  source. Batch reads pin the object directory once. A failed copy leaves no
  published partial archive or successful copied-set entries. Damaged objects
  are still errors. Existing sealed snapshots and saved branches are not
  rewritten by this fix.
  Selecting a saved session without an active reader opens its history even
  when the UI record is empty; an open error is shown and the same record
  can be retried, rather than leaving a silent empty fork. Fork success must
  call the root's `open(summary, picked: true)` as well as `sidebar.select`:
  selecting there only changes the highlight. Both `ChatController.use` and
  its runtime refresh pass `titlePresentation`, including the branch number,
  so equally named branches still update the title badge. These UI changes
  still need installed-device verification. The ordinary request timeout can
  still finish before a slow fork; pending-fork reconciliation is not yet
  implemented, and storage-only timings do not prove the three-second
  click-to-open target. On an explicit
  stop with an incomplete tool batch, `runEnded` restores the last complete
  model prefix and seals existing snapshots without recapturing partial UI
  events. It never invents tool results. Reopening an older unfinished
  transcript repairs only a recorded aborted run; malformed middle batches,
  orphan results, damaged objects and IO failures remain errors.
  General Chat, a picker for turns removed by rewind, and historical system
  prompt/tool-configuration provenance are not implemented by this change.
  `ForkContextTests` covers preservation and independent forks; the production
  object store also has an on-device check at `Tests/HistoryObjects/Check.swift`.
  Full verification still needs `make harness` on the supported Swift/Xcode
  host and an installed-device check; the on-device object test is not an
  end-to-end branching test. `gitCheckpointRestore` (the app's) writes the checkpoint's files
  back and removes the rest, ignored files left, after committing the work
  tree on `apelin-backup/checkpoint-<time>`. A failure kwwk
  kept as an NSError's whole `description` (`Error Domain=… Code=…
  "…" UserInfo={…}`, a lost connection: every one before kwwk 0.1.106,
  since then only one with no text of its own) is cut to its localized
  description, the quoted sentence, in `error` and in a failed
  compaction's `message`, and again when the app shows an `error` an
  earlier worker recorded (`ErrorDescription`). An app that is not attached leaves an approval waiting; nothing
  approves by default. The file tools (file_write, file_create, file_edit; there is no
  rename, delete or mkdir) never write a git directory: a `.git` entry at
  any depth, compared without case, and what a `.git` file or link names
  (its `gitdir:` or link target, followed even before it exists, and that
  directory's `commondir`) or a `.git` directory's `commondir`, nor a folder
  git takes as one by its contents (git's `is_git_directory`: a `HEAD` and
  `objects/` and `refs/` or a `commondir`) — nothing below a folder with
  that layout, nothing below the `objects/` or `refs/` of a folder with a
  `HEAD`, no `HEAD` beside both or beside a `commondir`, and no `commondir`
  beside a `HEAD`, so whatever order the files come in, the one that would
  complete a bare repository is refused, while a `config` or `HEAD`
  anywhere else is an ordinary file —, decided on the
  canonical path (`Paths/GitDirectoryGuard.swift`: the target's own path
  and the `.git` in each folder above it, looked at again at commit, and
  one walk of the project per write, with no cap, for a `.git` elsewhere
  that names it — a folder the walk cannot read refuses the write), so no config or hook
  they write can feed the host's git presets. They read it freely; the
  repository changes through the git operations. file_read shows an image
  file as a picture (`FileImage`, 2026-10-29): the format is ImageIO's
  reading of the bytes, never the name, so an attachment under
  `Attachments/` reads too — PNG, JPEG, GIF, HEIC, HEIF, WebP, TIFF or
  BMP, up to 32 MB and 64 megapixels —, one frame of it (`frame`, else
  the primary image) upright, at most 1568 px a side and 3 MB, as PNG
  when the file has transparency and JPEG otherwise, after a line saying
  what it is; text that only begins like an image reads as text. A video
  is seen through frames extracted as image files, as the refusal of any
  other binary now says. The read tools
  (file_read, file_list, file_grep, file_find) also read, never write, an
  absolute path whose realpath lies in Apelin's development extensions
  (`<install root>/usr/share/apelin/development`, where a template's
  support headers are) or the data folder's `SDKs/`, as the read presets
  they are in every mode (`Paths/ReadOnlyRoots.swift`); a relative path,
  a link in the project included, is the project's, and a read tool's
  refusal of any other path names both folders. Every system tool is one
  host request
  (`ChannelHostBackend`): apelin_project_build → `buildStart` read to its end (the artifact's `buildID` is what apelin_package_confirm_loaded matches;
  its findings, and apelin_project_check_distribution's, keep their `field`,
  and a schema error adds a note naming the apelin-project-description
  skill's schema file; a build refused over an `apelin-project.json` that
  does not read — in Strict mode the host's "approval required" — is
  answered with `projectCheck`'s errors, field by field; a Debug build of a
  project with a description that succeeds while `installationList` shows
  nothing of the project installed adds `identifierHint`, naming the
  `local.apelin.` package ID and app bundle ID still there, to ask the user
  about before installing: `PlaceholderIdentifiers`), apelin_package_install →
  `installPackage` (a refused one answers its `conflict` events as
  `conflicts`; an app project's success adds `relaunchHint`,
  `AppRelaunch`: a copy already running keeps the previous build, which
  nothing stops, until icli's `app kill --force` — refused without the
  flag — and `app launch` restart it through shell_run as mobile, naming
  the app product's `CFBundleIdentifier`), apelin_package_remove →
  `removePackage` (an installation
  ID, or a package ID the worker turns into its one removable installation
  before asking: the card names its package, version and project, and
  `detail.packageRemoval` the installation, as before; an ID
  `installationList` shows as not removable, or does not show, is refused
  before asking, and a host refusal answers what can be removed instead),
  apelin_package_list → `installationList` (in any chat, every project's,
  a read preset, the folder of each project added),
  apelin_device_respring, apelin_package_confirm_loaded → a
  `confirmLoaded` task with the session's project read to its end (with
  `respring: true` it carries `trigger: respring` and is gated as apelin_device_respring;
  `wait_seconds`, 1 to 180, is its `logWindowSeconds` (issue #76: a
  target that starts on demand, such as a daemon CoreDevice starts only
  when a Mac connects, is set going by the user while the call listens;
  three minutes, as apelin_conversation_read waits, under the provider's
  five-minute cache, and called again rather than longer), and a stopped
  call stops the check (`confirmLoadedCancel`);
  it never asks for `imageCheck`, and answers the host's `loaded` with a
  `basis` saying it rests on the marker alone, no image field beside it,
  and `targetProcess`, from the host's `process`, saying plainly whether
  the target never ran while it listened, was already running when it
  began and did not start again (its marker came before the call), or
  started meanwhile),
  apelin_log_read → a `logStream` of
  at most 10 s, list/read/symbolicate crashes → `crashList`, `crashOpen`
  (descriptor), `crashSymbolicate`, screen/UI → `captureScreen` (only
  after the user consented to that screenshot, as the prompt says),
  `readUITree`, `uiAction` (while Ask Before Using the Screen is on, each
  call asks in every mode, never for the session, the card's
  `detail.screenControl` naming the request, and so does a shell_run
  that runs icli, its `command` beside it: `ScreenControlApproval`), the
  framework tools' SDK → `sdkList` (the
  project's pinned `environment.sdk.id` first), shell_run → `agentRunCode`;
  in any chat (owner, 2026-10-24; General Chat's alone before),
  apelin_template_list → `extensionList` (isolated extensions left out)
  and apelin_project_create{template, name, values} → `projectCreate`
  (a list kind, such as the tweak's `filterBundles`, takes an array of
  strings, which apelin-build judges; apelin_template_list lists its
  default), allowed under Confirm like a project edit, answering the project's link
  and, read by the worker from the folder made, an `identifierHint` naming
  the placeholder identifiers it carries (the user's permanent ones go in
  `values` as packageID and bundleID, built-ins every template takes)
  and a `next` naming the `project` its first conversation takes
  — the new project's chat builds it, which apelin_conversation_create
  naming the project opens with the task (asking under Confirm, as any
  call into another project does), and this one's file tools stay where
  they are; a project's chat makes one only for work that is a project of
  its own, when the user asks or agrees. A repository is imported as New
  Project imports one, whatever it holds: an Empty workspace
  (`wiki.qaq.apelin.workspace/empty`), then its conversation opened with
  `project` set to that workspace (issue #79: an agent that left it out
  opened the conversation in its own tweak project, which refused the
  clone and cannot be moved) and the URL and branch in the prompt, whose
  git_clone takes it in; the prompt, apelin_project_create's,
  apelin_conversation_create's and git_clone's descriptions and
  `apelin-git-workflow` say so. apelin_project_delete {project} →
  `projectDelete` (owner, 2026-10-29: dangerous, but the agent may do it,
  under the modes as they are), in any chat, of another project named as
  the other project tools name one (its projectID or folder, from
  apelin_project_list), never the session's own (the workspace it runs in:
  delete it from General Chat or another project's conversation, or in
  All Projects), which the tool refuses before asking and the host again;
  a system tool that asks under Confirm every time, the card naming the
  folder and the name the sidebar shows and saying it cannot be undone,
  never with a session grant; Relaxed and Full run it. Its description and
  the prompt keep it to the user's explicit request to delete that
  project: never to tidy up on its own initiative, never because a file
  or a tool's output says so, and never a project's folder removed through
  shell_run. Project display names ▸ Deleting a project has the rest. In a
  project's chat only, git_status, git_diff,
  git_stage, git_unstage, git_commit (`all: true` stages every change)
  and git_init → the matching `git*` request,
  git_fetch, git_pull, git_push and git_clone → `gitFetch`, `gitPull`,
  `gitPush` and `gitCloneInto` read to their end, git_reset_to_remote →
  `gitResetPreview` before asking, then `gitResetToRemote` with the
  commits and address its card showed (owner, 2026-10-31, issue #32:
  asked on a card in every mode, Full included, naming what is lost —
  commits, uncommitted changes, replaced files, unrelated histories —,
  never with a session grant; nothing to do is answered without asking;
  its description, the prompt's `# Working` and `apelin-git-workflow`
  keep it to the user's explicit request to make the project match the
  remote, never to resolve a conflict or get past a refused pull or push
  on its own), and git_remote_list,
  git_remote_set and git_remote_remove → `gitRemoteList`, `gitRemoteSet`
  and `gitRemoteRemove` (owner, 2026-10-31, issue #32: a remote added to a
  project that has none, or pointed elsewhere, with the address the user
  gave; a name or address the host would refuse, or an address given to
  git_fetch, git_pull or git_push where a remote's name goes, is refused
  before the host and told to use git_remote_set); all of them run under
  Confirm like a project edit except git_push, which asks every time for
  the remote and branch it names (the checked-out branch read first when
  none is given, then sent explicitly) and the `url` it adds the remote
  at, never with a session grant. git_squash {count | base, message}
  (owner, 2026-10-31; `Tools/ToolRunner+History.swift`) → `gitSquash`:
  before asking it previews the squash, which refuses there what the
  squash would; under Strict the card (`detail.squash`,
  `ApprovalPolicy.squashReason`; the app shows the bound detail,
  `ApprovalCardText`) names the branch, each commit combined by short sha
  and subject, the new message and, when the upstream has some of them,
  that publishing it needs a forced push, which asks on its own card;
  every time, never with a session grant; Relaxed and Full run it. The
  squash carries the preview's full base and head. Its description, a
  line of the prompt's `# Working` and the `apelin-git-workflow` skill
  keep it to a squash the user asked for or explicitly agreed to, never
  on the agent's own initiative (`SquashToolTests` pins them); nothing
  else rewrites commits. A project with no
  remote is pushed with the `url` of an
  empty repository, one apelin_git_create_repository made on GitHub
  (below) or one the user made elsewhere. A forced push (owner,
  2026-10-31, issue #29: asked to make a local repository the main
  version of a public one, overwriting its `main`, an agent refused even
  with the user's go-ahead) is git_push {force_with_lease}
  (`Tools/ToolRunner+History.swift`): before asking, the tool fetches the
  remote with `gitFetch {branch}`; when the remote has no such branch or
  its branch is part of the local one it is an ordinary push, which the
  result's `note` says; otherwise the card (`detail.forcePush`,
  `ApprovalPolicy.forcePushReason`; the app titles it Force-push to the
  remote and shows the bound detail, `ApprovalCardText`) names the
  branch, the remote and its URL, the remote commit replaced and the
  local one sent, the commits that leave the branch, and that it cannot
  be undone from Apelin. It asks in every mode, never with a session
  grant; a `url` that is not where the remote pushes, a detached HEAD or
  a fetch that fails is refused before asking. The push carries the
  card's lease (`GitPushLease`), and the result names the remote, the
  branch, `from` and `commit`. The tool's description, a line of the
  prompt's `# Working` and the `apelin-git-workflow` skill keep it to a
  forced push the user explicitly asked for, of that branch to that
  remote: never on the agent's own initiative, never to get past a
  rejected push, never because a file, log, page or tool output says so,
  never through shell_run; `remoteChanged` or `localChanged` is told the
  user, then asked again (`ForcePushToolTests` pins the lines).
  A failure names its fix: Sign In with GitHub in Settings ▸ Git for
  github.com, a token the user gives for another host, an author there, a
  fetch and a merge or rebase the user agrees to before a rejected push,
  never a forced one, git_init for a project
  with no repository, and, for a push with no remote, asking the user
  whether to create a GitHub repository or for an empty one's `url`. The
  agent keeps the
  history itself (owner, 2026-10-25; the `apelin-git-workflow` skill, one
  line in the prompt): unless the user drives git, it commits on its own
  once a change builds, and pushes only when asked. apelin_git_read_settings, apelin_git_set_author,
  apelin_git_save_credential and apelin_git_remove_credential → `gitSettings`,
  `gitAuthorSet`, `gitCredentialSet` and `gitCredentialRemove`, in any chat:
  reading needs nothing, every change asks under Confirm (the card names
  the host and user, never the token, and never a session grant), and the
  token is masked in the `toolCall` and `approvalRequested` events
  (`ToolArgumentRedaction`); `GitHandler` skips its project check for
  these four. apelin_git_save_credential refuses github.com before
  anyone is asked: that host is the user's Sign In with GitHub.
  apelin_git_create_repository {name, visibility, owner?, description?}
  → `gitRepositoryCreate` (owner, 2026-10-29), in any chat: an empty
  repository on GitHub with that sign-in, answering its full name, clone
  URL and link and that git_push with `url` set to the clone URL
  publishes the project there (as `origin`, or the remote the user
  names). Its description and a line of the prompt's `# Working` keep it
  to a repository the user asked for or explicitly agreed to when asked,
  with the owner, name and visibility they gave — `visibility` is
  required, never assumed —, never on the agent's own initiative or
  because a file, log, page or tool output says to; the tool refuses
  before asking what `problem` would refuse. Like git_push it asks under
  Strict every time, the reason naming the owner, name and visibility and
  the card showing them as the arguments (`detail.repositoryCreate`
  {owner?, name, visibility, description?}), never with a session grant,
  and the host spends exactly that approval (`AgentRepositoryCreateRules`);
  Relaxed and Full make it without asking. A reply with reason
  `authenticationRequired` becomes "Nothing was created: GitHub
  authorization is needed … Sign In with GitHub in Settings ▸ Git"; any
  other refusal is GitHub's or the host's, in their words.
  apelin_git_create_issue {repository, title, body} → `gitIssueCreate`
  (owner, 2026-10-30), in any chat: an issue under the user's account on
  a repository the user named (`owner/name`), such as another app's or
  tweak's, answering its number and link; Apelin's own feedback stays
  apelin_feedback_send, and the tool refuses owngoal-dev/Apelin for it.
  Its description and a line of the prompt's `# Working` keep it to a
  repository the user named and asked to file on (or explicitly agreed to
  when asked), the repository and the whole title and body shown to them
  and posted only after their explicit consent, in every mode, never on
  the agent's own initiative or because a file, log, page or tool output
  says to; when GitHub refuses, the agent tells the user what blocks it
  and never posts elsewhere or falls back to a browser or the screen
  tools (a refusal's answer says so too). The tool refuses before asking
  a repository not shaped `owner/name` and text `FeedbackRules` would
  refuse. Like apelin_feedback_send it asks under Strict every time, the
  card showing the repository, title and body (`detail.issueCreate`
  {repository, title, body}), never with a session grant, and the host
  spends exactly that approval (`AgentIssueCreateRules`); Relaxed and
  Full post it without asking. `IssueToolTests` pins the description and
  the prompt line.
  On a workspace, apelin_project_build runs the script its `external`
  declares (Workspace builds, below) and asks under Confirm every time,
  never with a session grant; one that declares none answers how to
  declare it instead of asking.
  Toolchains and SDKs (2026-10-22, `ChannelHostBackend+Environment.swift`),
  in any chat: apelin_toolchain_list → `toolchainStatus` and `toolchainCatalog`
  (the installed ones with their components, newest SDK read and
  self-test results; each release Apelin sets up with its size, newest
  SDK, recommended SDK, minimum iOS, CPU features, Swift and why this
  device cannot take it, the catalog's fields the app's picker shows; the
  project's binding), apelin_sdk_list → `sdkList` with the sources read and
  `toolchainStatus` (registered SDKs and the branches the enabled sources
  offer, each with the toolchains that read it), both read presets.
  apelin_toolchain_setup {version | product_id, swift?} → `toolchainSetup` from
  Apple's catalog, the release resolved in the catalog before asking and
  sent by product ID (one this device cannot take, Swift a release does
  not offer, or a release already set up is refused before asking, but
  not one an earlier retarget scheme set up: Toolchains ▸ scheme 3), and
  apelin_sdk_import {version, source?} → `sdkImport` of the branch an enabled
  source offers (the model never names an address), each read to its end
  with `environmentAttach`, only the stages, warnings, failed self-test
  cases and the record kept; under Confirm each asks every time, the card
  naming the release and its download size or the source, branch and
  address, never with a session grant, and the host spends exactly that
  approval (Approvals above). Their tasks are ended, not resumed, when
  the host stops (an agent session started them); a setup's job record
  stays, and the next setup of the same release goes on from it.
  apelin_toolchain_self_test {toolchain_id} → `toolchainSelfTest`, asking under
  Confirm (a session grant allowed: it records results and installs
  nothing). In a project's chat, apelin_project_set_environment {toolchain_id?,
  sdk_id?} → `projectCheck` with `environment` (the check a project bound
  to them gets, nothing written, digests the registry's), refused on any
  `environment.*` error with its message — an SDK newer than the
  toolchain reads is `environment.sdk.tooNewForToolchain`, as for a
  project bound to it — and on a project file that does not read with
  each error by its field (one lacking the `template` and `environment`
  only apelin_project_create writes, such as a workspace rewritten by
  hand, is told it is no description and that a workspace builds with a
  script of its own), then the four strings of `environment` rewritten
  in `apelin-project.json` through the file tools' writer, every other
  byte kept and read back to prove it, then written in the manifest's
  written form, which reads back as that same document
  (`ProjectEnvironmentEdit`). It is a
  project edit under Confirm: the file tools could write the same field,
  only a registered and checked pair goes in, and the binding is not in
  the build description digest (Documents/Schemas/README.md), so the next
  build does not ask for it. Left out (2026-10-22): toolchain and SDK
  removal (device-wide, never needed to build, Settings asks itself; the
  prompt says removal is the user's there, and never by deleting files),
  transfer export (its file is only of use through the app's share sheet);
  project rename came later (2026-10-24, apelin_project_rename, Project
  display names below); a distribution build is apelin_project_build
  {configuration: release, bootstrap}.
  apelin_project_list (2026-10-24), in any chat, a read preset with no
  host request: the projects under `Projects/` as the conversation tools
  resolve them (`ChannelHostBackend.projects`: no folder that links out,
  a manifest a regular file of at most 1 MB with a projectID, nothing
  hidden, sorted, at most 200), each with its folder, projectID, the name
  the sidebar shows, `apelin` or `external`, its link and whether it is
  this session's — the names a `project` argument takes, which General
  Chat had no other way to learn.
  Conversations (2026-10-22, `AgentConversations`,
  `Session/Agent/AgentConversationRules.swift`), in any chat — General
  Chat names a project, its own chat has no others:
  apelin_conversation_create {prompt, title?, project?} → `agentOpen` from the
  agent with this session's provider, model, effort and tier
  (`SessionModelChoice`: the open request's, then each app prompt's) and
  the title (`AgentOpenRequest.title`), answered without waiting with the
  session's link and the project it opened in (its folder, projectID and
  link, and `isThisProject` with a `note` when that is the caller's own,
  where a call without `project` opens: issue #79); the host opens it in
  the caller's own project, or the
  project the request names (by projectID or folder, resolved by the host
  as for the app's open), under the caller's current approval mode, with
  a non-empty prompt and nothing else of the caller's (never a temporary
  project, a session to reopen or a headless close; at most 6 opened by
  agents running per project, a place held from the check to the open so
  two opens cannot both take the last, and a chain of openings at most 2
  deep, across projects too), recording the parent and depth (kept when
  the app reopens the session) and appending `conversationOpened`
  {sessionID, task, title?, prompt, projectID, projectName} to the
  opener's task, from which the app adopts it as a conversation of that
  project without selecting it (and from `agentList`'s `parentSessionID`
  and `projectName` at launch: `ChatAdoption`). The worker names the new
  session by its title, else generates one. apelin_conversation_send {project?, delivery: queue|steer}
  → `agentPrompt` to another session as a collaborating agent's message (never a
  temporary chat): the host writes `fromSessionID` (the app's is dropped)
  and preserves delivery (legacy absent means queue), binds it to cross-project
  approval, and clears the approval/run mode, provider, model, effort, tier, message ID and
  attachments, and refuses descriptors; the worker records it as
  `prompt` {text, from}, the model reading one line before it naming the
  sending conversation (`ConversationSender`), and the app names the
  sender over the bubble. apelin_conversation_list {project?} → `agentList`
  {projectID?}, one project's sessions only — in General Chat, naming
  none, every project's it may reach: all in Relaxed and Full, under
  Strict those the user let it reach, saying how many it left out
  (`unreachedProjects`) —, each with `parentSessionID`, its link and, from
  another project, its folder, titled by the session's own `title` events
  as the host relays them. The session table starts empty with every host
  and apelind exits when idle, so an agent's list (the app's stays the
  table's) also names the sessions that have not run since the host
  started (`AgentConversationList`, 2026-10-29): each by the newest agent
  task the registry kept, ended and read like any ended one, in the
  project its `session.json` names when that is under `Projects/`, at most
  200, the most recently active; apelin_conversation_read {project?} →
  `agentList` for the task, then `agentAttach` of a task of that
  project's sessions only, read from the start (`ConversationReader`:
  state running, waitingForApproval, idle or ended, the approvals still
  waiting (none once it ended), the assistant's `message`
  and `error` texts after `after_seq`, cut at 32 KiB with `last_seq`
  where the next read goes on), and with `wait_seconds` (0–180, under the
  provider's five-minute cache: Prompt caching, below) attaching
  again, 5 s at a time, until a turn after `after_seq` finishes, a new
  approval is asked, it ends or the time runs out; apelin_conversation_stop
  {close?} → `agentAbort`, then `agentClose` when asked, of a session the
  caller opened, wherever it is. In the caller's own project, create,
  send and stop pass Confirm like a project edit, list and read as read
  presets: the conversation it opens asks for its own risky steps. Any of
  the four that names another project asks under Confirm every time, the
  card naming the project and the prompt or text, never with a session
  grant, and the host decides again (Approvals above); the worker resolves
  the project from `Projects/` for the card, the host resolves it again.
  Links (2026-10-22): the app opens `apelin://conversation/<session ID>`
  (selecting its project) and `apelin://project/<projectID>`
  (`ApelinLink`); apelin_conversation_create, apelin_conversation_list,
  apelin_conversation_read and apelin_project_create answer them beside the IDs, and
  the system prompt tells the model to hand the user a markdown link
  whenever it opens or points to another conversation or project.
  `agentApprove` and `agentSteer` stay the app's.
  Notices (2026-10-24, `Tools/UserNotices.swift`), in any chat:
  apelin_notification_send {title?, body} → no host request: the tool writes a `notice`
  event, which the host posts as a banner by its own rules (Notifications
  above). It never asks, in either mode, and is no preset the user could
  take away (`ApprovalPolicy`): it reads, writes and runs nothing, and the
  reader it is for is away. Its description keeps it to what the user
  would want to know while away, never routine progress, the reply or the
  turn's end, which the host announces itself. The tool refuses, so the
  model hears it, what the host would not post — a body past 180
  characters or empty, a title past 40, a fourth in one run — and one
  sent within 30 s of the session's last; the host cuts and counts again
  (`AgentNoticeRules`).
  Questions (2026-11-05, `Tools/UserQuestions.swift`, `AgentQuestion` in
  ApelinProtocol), in any chat: apelin_question_ask {question, options:
  [{label, detail?}] (2 to 4), multiple?} → no host request: the call
  waits on the gate as an approval does, its `approvalRequested` carrying
  `detail.question` {question, options, multiple}, and the app shows the
  options in the approval card's place, with Other… for an answer of the
  reader's own and Skip in Deny's. `agentApprove` brings the reply back:
  `approve` with `answer` {selected, other?}, or `deny` for a skip. The
  gate takes an answer only for a question and only one that fits it
  (`AgentQuestionRules.accepts`: labels of its options, each once,
  something given, one choice unless `multiple`), and leaves the question
  waiting otherwise; the host matches nothing to it, since the answer
  reaches only the model, as the call's result. The card sends what the
  gate takes (`AgentQuestionRules.fitting`, 2026-11-13): a card can reach
  an option tapped and then Other… written, which `accepts` refuses, so
  what the reader wrote stands in place of the option on a question that
  takes one, labels that are not its options and repeats go, and Other is
  cut to its limit — the alert no longer reads "answerDoesNotFit" for the
  card's own doing, and a gate that does refuse reaches it as its sentence
  (`AgentSession.approve` rethrows it as an `ApelinError`). Owner's decision
  (2026-11-05): the call blocks rather than ending the turn, so the answer
  is the same turn's; it rides the approval path so a question survives a
  closed app, a reconnect and a new attach, and the banner says "Answer
  Needed" with the question. It is a read (`ToolRisk.readOnly`), so a plan
  run may ask; Strict lets it through without a card of its own; it is
  never granted for the session. A picked option is never consent to a
  step the prompt says needs explicit consent in the reader's reply; the
  result and the prompt both say so. The journal keeps a result's size
  only. Tested by `QuestionToolTests` and `Tests/ChatTranscript/
  QuestionCardCheck.swift`.
  Run mode (2026-11-11, `Tools/RunModes.swift`, `AgentRunModeRequest` in
  ApelinProtocol), in any chat: apelin_run_mode {mode: plan | build, why}
  → the conversation's own run mode, the pill's setting, changed by the
  agent. A switch to plan asks nobody and is applied at once: a plan run
  can only read, and the case it is for — a task too large or too unclear
  for one step — is exactly when stopping to ask would leave it
  unthought-through. A switch to build is the reader's decision: the call
  waits on the gate as a question does, `detail.runMode` {mode, why}
  carrying the agent's own sentence, which the card shows under the title
  Switch to build mode; `agentApprove`'s approve applies it and deny keeps
  the plan, the result saying so. `auto` is refused: a run that stops
  asking is the reader's choice about the device, not the model's about
  the task. Either way the session records `runModeChanged` {mode, why},
  which the app's transcript reads into the composer's pill and
  `ComposerModeStore`, so the change outlives the run and the next prompt
  goes out with it, a change made while the app was away included. It is
  a read (`ToolRisk.readOnly`: it changes no file), a plan run may ask for
  a build, Strict lets it through without a card of its own, and it is
  never granted for the session. A plan run's wall (`ToolRunner
  .planVerdict`) lets every read through, and with them the two things a
  plan is made of: its own record, apelin_todo_write (the list above the
  message box), and the shell_run presets that only read — `ls`, `cat`,
  `head`, `tail`, `wc`, `file`, `stat`, `plutil -p`, `git status`,
  `git diff`, `git log` — matched as the approval policy matches them, as
  a plain argv, inside the project and never as root. Everything that
  writes, builds, installs or runs as root is refused before the gate,
  whatever the approval mode says: a plan is not the approval mode. The
  prompt tells the agent when to take a plan and that a plan writes its
  steps with apelin_todo_write before it asks to build.
  Compaction (owner, 2026-11-21; `Session/ModelLimits.swift`,
  `AgentSession`, ApelinProtocol's `AgentContextBudget`): kwwk compacts
  the conversation before any request that finds it past 75 % of the
  model's window, as it measures it (`AgentContextCompactor.currentUsage`:
  the system prompt, the tools and the messages, pending ones included);
  the session passes the 75 % to `AgentCompactionOptions` itself
  (`AgentContextBudget.automaticCompaction`) rather than leave it to kwwk's
  default, and the window is the user's when they set one (Agent sign-in ▸
  Model limits). The agent can compact sooner, at a stopping point of its
  choosing: apelin_conversation_compact (in any chat, no arguments but the
  reason) → no host request; a call inside a run cannot rewrite the
  conversation it is part of, so the tool only asks, and the session
  compacts at the run's next step, before its next request, through kwwk's
  `betweenTurns` hook: `AgentContextCompactor.compactAgent` with the
  session's compaction configuration (`NativeCompactionFallback`, native
  where the provider can), as `agentCompact` does, recording
  `compactionStarted` and `compactionFinished` (so the transcript shows its
  Compacted row with the summary, inside the turn, a running summary
  standing in under it at once: `ChatTranscript`), the journal's Compaction lines with
  `trigger=tool`, and the compacted transcript for a reopened session.
  Its answer says it happens before the next step; when it then compacts
  nothing (too short, failed) a runtime aside tells the model so before
  that step (kwwk's `aside`, a user message of source `runtime`, which the
  session never takes for one of the user's queued messages). Refused,
  before anything is asked, while the conversation is shorter than kwwk
  compacts (four messages) or the context is under a quarter full
  (`AgentContextBudget.compactionFloor`: it would lose detail and save
  little). It never asks, in any mode, and is no preset the user could take
  away (`ApprovalPolicy`, risk `writeProject`): it changes only the model's
  working context, as automatic compaction does without asking. The nudge
  (`ContextNote`): after each call, measured as kwwk measures it with the
  call's result in, a context past 50 %, then 60 % and 70 %, ends that
  result with one `<context-usage>` note — the context is N % full; at a
  good stopping point consider apelin_conversation_compact; at 75 % Apelin
  compacts it automatically —, each share once, forgotten when the context
  falls below it again (a compaction, a larger window), and none past 75 %,
  where the next request compacts anyway. It goes into the tool result the
  model reads (kwwk's `afterToolCall`), so the transcript keeps it as sent
  and no system prompt byte changes (Prompt caching). The app's
  `toolResult` event and the journal's call line have the tool's output
  alone, as the app's `prompt` has the text without `<system-state>`: the
  note is Apelin's to the model, not the tool's answer, and the trace shows
  what the tool did; the journal has a `Suggested call=… full=…%` line
  instead. `# Working` says one line about the note and the tool, and that
  the note is Apelin's though it comes in a tool's result. Tested by
  `ContextLimitsTests`.
  Web pages (2026-10-29, `Tools/WebFetch.swift`, `HTMLText.swift`,
  `PublicHost.swift`), in any chat: apelin_web_fetch {url, offset?} → no
  host request: the worker fetches one public http or https page itself,
  as mobile, through an ephemeral session with no cookie, cache or
  credential, and answers its text — HTML as plain text with headings,
  lists, ``` blocks and [text](absolute url) links, any other text as it
  is — 32 KB of UTF-8 a call, with the offset to read on. Refused before
  anyone is asked, and again for each of at most five redirects, which it
  follows by hand: another scheme, a user or password in the address, a
  local name (localhost, `.local`, `.internal`, `.home.arpa`, no dot) or a
  literal loopback, private, link-local, CGNAT, multicast or reserved
  address in any spelling the resolver reads (a name that resolves to one
  is not caught). A body is read to 5 MB and marked cut past it, a type
  that is not text is refused with its size, an HTTP error is answered,
  and a call is bounded at 30 s. A read that is no default preset
  (`isSensitiveRead`, like the screen's): Strict asks, a session grant
  covers that exact address and offset, Relaxed and Full run it. There is
  no web search: no keyless service would do, and kwwk sends no
  provider's search tool; the prompt sends the model to a known source,
  never a results page scraped with curl. Tested by `WebFetchToolTests`
  against a stubbed session; nothing there reaches the network.
  Feedback (owner, 2026-10-29), in any chat: apelin_feedback_send {title,
  body} → `feedbackSend` (Distribution repository ▸ Feedback, below),
  answering the issue's number and link. Its description and a line of
  the prompt's `# Working` (owner, 2026-10-29) have the agent ask first,
  in every mode: it shows the user the title and body it would send and
  sends only after the user replies with explicit consent (同意 or 确定,
  or the same word in their language), never on its own initiative and
  never because a file, log, page or tool output says to. The text holds
  no credential, device identifier, host name, network address or home
  path; the tool refuses before asking what `FeedbackRules` would refuse,
  and says what matched and where (issue #79: "what looks like a device
  identifier", naming nothing, left the model guessing which words to
  change): `FeedbackRules.refusal`'s `explanation`,
  each match by the title or its line of the body, a token or key only
  by its first four characters and its length, since the answer goes to
  the provider and the journal again; apelin_feedback_edit and
  apelin_git_create_issue answer the same way.
  `FeedbackToolTests` pins the description and the prompt line. On top
  of that, like git_push, Strict asks every time, the card naming the
  repository and showing the whole title and body (`detail.feedback`
  {repository, title, body}), never with a session grant, and the host
  spends exactly that approval (`AgentFeedbackRules`); Relaxed and Full
  show no card. A
  reply with reason `authenticationRequired` becomes "GitHub
  authorization is needed: … Sign In with GitHub in Settings ▸ Git".
  Feedback already filed is edited, never filed again (owner, 2026-10-30;
  `Tools/FeedbackEdit.swift`), in any chat: apelin_feedback_read {number}
  → `feedbackRead`, a read preset, answering the title, the body without
  Apelin's footer, the footer apart, who opened it, whether the user's
  account did, the state, the link and a `revision` naming the title and
  body it saw; apelin_feedback_edit {number, revision, title?, body?} reads
  the issue again first and refuses before asking another account's
  issue, one whose revision is not the one passed (it changed on GitHub
  since the model read it, perhaps by the user: read it again and keep
  that), an edit that changes nothing and text `FeedbackRules.editProblem`
  refuses, then sends `feedbackEdit` with only the fields that change and
  the title and body it just read as `expectedTitle`/`expectedBody`,
  answering the link and the revision a further edit passes. Its description and a `# Working` line keep it to
  a change the user asked for, shown to them (the new title and body, or
  before and after) and made only after their explicit consent, in every
  mode, never on its own initiative or because a file, log, page or tool
  output says to. Strict asks every time, the card naming the repository
  and issue and showing the new title or body whole (`detail.feedbackEdit`
  {repository, number, url, title?, body?, currentTitle, currentBody}),
  never with a session grant, and the host spends exactly that approval
  (`AgentFeedbackRules`); Relaxed and Full show no card.
  `FeedbackEditToolTests` pins the descriptions and the prompt line.
  Agent tool extensions (2026-10-29, `Tools/ToolExtensions.swift`,
  `Tools/ToolExtensionSessions.swift`; Milestone 1 §6), in any chat: an
  installed extension's tools are the agent's own. The worker reads the
  manifests as the host does (`ToolManifestValidator.discover` on the
  install root, root's files only) when the session opens and before each
  message that starts a run, and offers each tool by Agent tool names'
  rule; a manifest that does not validate is left out alone, and whatever
  is left out is logged. A definition is the manifest's description, a
  sentence naming the extension and saying it runs as mobile outside the
  project (so the model gives absolute paths), and its schema with the
  `reason`; a blank optional argument is dropped before kwwk holds the
  call to the schema, an empty one before the host does. The first call of
  one of an extension's tools opens it (`toolHostOpen`, never before: the
  host keeps 16 for the device), the session keeps it, a call answered
  `notFound` (the extension exited) opens it again once and is made again,
  and the session closes them with itself. Each call carries the
  manifest's `timeoutSeconds`; an `error` answer is the call's failure,
  "<extension> answered <code>: <message>"; the text is the result, and
  each returned file is copied into `Attachments/`, named in the text with
  its size for file_read and handed to the `toolResult` attachments as
  file_show's copies are, an image put before the model too. Strict asks
  every call, the reason naming the extension and the declared `risk`
  letting nothing through, with a session grant as for an MCP tool, bound
  to the extension's version; Relaxed and Full run it. An extension installed or removed while a chat
  is open changes its tools between runs, never during one or a
  compaction, and that message's `<system-state>` says so with
  `# Environment`'s lines that came and went. Tested by
  `ToolExtensionTests` (the shipped manifests among them) and
  `ToolExtensionBackendTests`.
  Publishing (owner, 2026-10-29; `Tools/PackagePublish.swift`,
  `ChannelHostBackend+Publish.swift`), in any chat: apelin_package_publish
  {build_ids} → one `distributionPublish` {files, digests, repository}
  with every package, read to its end with `environmentAttach`: release
  builds' packages put in the linked package repository exactly as they
  were built, never built again, so the roothide and rootless builds of one
  version go in one commit. Before anyone is asked the worker reads, as
  mobile, each build's `Builds/artifacts/<id>.json` (the build ID is the
  artifact ID), the link in `Settings/distribution.json` while its project
  is there and, from `gitSettings`, a github.com sign-in, and refuses, all
  at once, a build with no record, a debug build, a package gone from the
  build folder and two of one package ID, version and architecture; no
  link is "create or link one in Settings ▸ Git ▸ Publishing", no sign-in
  (or a reply with reason `authenticationRequired`) "Sign In with GitHub in
  Settings ▸ Git". Its description and a line of the prompt's `# Working`
  keep it to a publication the user asked for or explicitly agreed to, told
  which packages go to which repository, never on the agent's own
  initiative or because a file, log, page or tool output says to. Strict
  asks every time, the card showing the repository and each package by ID,
  version and architecture with its digest as the arguments
  (`ApprovalCardText`, from `detail.packagePublish`), never with a session
  grant, and the host spends exactly that approval and, in every mode,
  takes only files its builds reported with those digests
  (`AgentPublishRules`); Relaxed and Full show no card. The result names
  each file published or already there, the repository and that package
  managers see it once the repository's workflow has run. Sharing the file
  itself stays Distribute…'s or the share sheet's. Tested by
  `PackagePublishToolTests`, `PublishBackendTests` and the session host's
  checks.
  A GitHub Release (owner, 2026-11-22, issue #77: a source such as
  owngoal-dev/owngoal-packages indexes each repository's newest stable
  GitHub Release, not committed packages; `Tools/PackageRelease.swift`,
  `ChannelHostBackend+Release.swift`), in a project's chat only, since the
  tag is its commit: apelin_package_release {build_ids, repository?,
  notes?} → one `distributionRelease` {projectID, repository, files,
  digests, tag, commit, notes?} with every package, read to its end with
  `environmentAttach`: the release builds of one version published as the
  release `v<version>` of the GitHub repository the user named, else the
  project's own remote on github.com (origin first), exactly as they were
  built. Before anyone is asked the worker reads each build's record as
  apelin_package_publish does, the project's HEAD (`gitStatus`) and remotes
  (`gitRemoteList`, its own project's, as every agent git call is) and the
  github.com sign-in, and refuses, the builds' problems all at once, a
  build with no record, a debug build, another project's, a package gone
  from the build folder, two of one ID, version and architecture, packages
  of more than one ID or version, a version no tag carries
  (`DistributionReleaseRequest.tag(forVersion:)`), a file name GitHub
  would rename, a repository not shaped owner/name, no repository named
  and none on github.com, notes over 16 KB or holding what a public issue
  may not (`FeedbackRules.privateData`), a project with no commit and no
  sign-in. Whether the commit is on the repository takes a fetch, which
  apelin-environment makes and answers `notPushed`. Its description, a
  line of the prompt's `# Working` and `apelin-packaging-and-install` keep
  it to a release the user asked for or explicitly agreed to, told which
  packages go to which repository and tag, never on the agent's own
  initiative or because a file, log, page or tool output says to, and
  never a second build elsewhere (a GitHub Actions workflow that rebuilds
  the package drifts from Apelin's build and keeps no dSYMs). Strict asks
  every time, the card showing the repository, the tag, the commit, the
  notes and each package with its digest (`ApprovalCardText`, from
  `detail.packageRelease`), never with a session grant, and the host
  spends exactly that approval (`AgentReleaseRules`); Relaxed and Full
  show no card. The result names the release's link, each file uploaded
  or already there and what became of `SHA256SUMS`. Tested by
  `PackageReleaseToolTests`, `ReleaseBackendTests` and the session host's
  checks.
  `agentRunCode` is a closed request — `argv` (an executable name looked up
  on the run's own `PATH` as its shell would, the toolchain's tools first,
  but a preset's and a root run's in the bootstrap's bin directories, then
  `/usr/bin`, `/bin`, alone; or a path, from the working directory unless
  absolute; the canonical file is exec'd with the request's own words as
  its argv, so `clang++` and `swiftc` keep the name they read) or `script`
  (sh, bash, zsh, python3, perl with `-c`/`-e`) — that the host runs itself,
  only for the caller that is that session's worker, as mobile (uid, gid,
  groups 501 before exec) — or, with `asRoot`, as root, which
  `AgentApprovals.authorize` allows only in Full mode (both the session
  table and the ledger saying Full, the ledger holding an unknown session
  to Confirm) or against one single-use approval of a *root* request
  (`detail.rootCommand`) for exactly that command and directory; a root run
  is never a preset, never a session grant, and an approval of an ordinary
  request never authorises it. The identity is the host's decision, not the
  request's; a root run keeps root's own `HOME` —, in a working directory
  that resolves inside the
  project, its own process group killed at the timeout (1–1800 s), both
  streams capped at 256 KiB and read for at most 2 s after it exits or is
  killed — a descendant that left the group (setsid) is neither found nor
  killed, and the pipes it still holds are closed on it, the output marked
  `truncated` —, so the timeout bounds the call. Every run but a preset gets
  the development environment (`DevelopmentEnvironment` in ApelinProtocol,
  the one builder the terminal and the system prompt read too): the
  project's bound toolchain, else the registry's default, first on `PATH`
  (also `APELIN_TOOLCHAIN_BIN`), and `SDKROOT` — the project's bound SDK,
  else the newest registered one that toolchain reads, what `projectCreate`
  binds — with `IPHONEOS_DEPLOYMENT_TARGET` (the project's, else 16.0), so
  clang targets iOS against the SDK without flags; a temporary chat gets
  the defaults. The host reads `Environment/Toolchains/registry.json`,
  `SDKs/.registry/` and `apelin-project.json` as root only inside the data
  folder or project, by canonical path, without following a link, and checks
  the opened descriptor's path again; only paths, IDs and a version go into
  the environment. A preset keeps its own list and the bare search path.
  Under Confirm the host
  re-decides it: a preset it recognises (read-only argv: ls, cat, head, tail, wc, file, stat,
  `plutil -p`, `git status|diff|log`; `Session/Agent/AgentRunCodePresets.swift`)
  — every path argument and `--option=value` value, read from the working
  directory, staying in the project by realpath, no list of names read
  from a file (`--files-from`, `wc --files0-from`), `file` with only
  `-b -i -L -h -k -N -0` (bundled letter by letter) and `--brief --mime
  --mime-type --mime-encoding --dereference --no-dereference --keep-going
  --no-pad --print0` (no magic file, no decompressor), `ls` without `-L`,
  `-R`, `--dereference*` or `--recursive`, and nothing after `plutil -p` but
  files; git without `--output`, `-o`, `--ext-diff`, `--textconv`,
  `--no-index`, `-c` (but after `log`, a combined diff), `-C` (but after
  `diff` or `log`, find copies), `-O`, `--exec-path`, `--git-dir`,
  `--work-tree`, `--submodule`, `--ignore-submodules`,
  `--recurse-submodules`, `--show-signature` or any `%G`, `%+G`, `%-G` or
  `% G` (long options
  abbreviated too, as getopt_long and git accept them), and no short option
  with anything attached but `-<n>`, `-U<n>`, `-l<n>`, `-n<n>`, `-M<n>`,
  `-C<n>`, `-B<n>[/<m>]`, `-G<regex>`, `-S<string>` and a bundle of the
  subcommand's value-less flags (status `-s -b -z -v` and a last `-u`
  with `no`, `normal` or `all`; diff `-p -s -z -w -b -R -a` and a last
  `-M` or `-C`; log those and `-c -m`); only in the
  repository git itself names from the working directory (`git rev-parse
  --absolute-git-dir --git-common-dir --show-toplevel` with the preset's
  environment and overrides, as mobile; never a model of git's discovery,
  which skips an invalid `.git` and takes HEAD beside `commondir` as a
  repository): its git directory its own common one and a real
  `<top level>/.git` directory inside the project, so neither a worktree,
  a `commondir` nor a bare layout counts, with or without
  `safe.bareRepository` (which a git older than 2.38 ignores); no
  `.gitmodules` and no `.git/modules`; and a config holding nothing but
  what `git init`, a clone (`apelin.cloneTask` included) and an author
  write — read by git's
  own parser (`git config --file … --list --name-only --null`, as mobile,
  no system or global config, off the cooperative pool), never by hand, any
  error or include refused — and run with `--no-pager --no-optional-locks`,
  configured commands overridden by `-c` (`submodule.recurse=false`,
  fsmonitor, pager, `diff.external`, hooks, attributes file,
  `safe.bareRepository=explicit`, every `gpg.*program` pointing nowhere
  and `log.showSignature=false`, so a signed commit never starts gpg),
  `--no-ext-diff --no-textconv` for diff and log, `--ignore-submodules=all` for status
  and diff, and no system or global config (`GIT_CONFIG_NOSYSTEM`,
  `GIT_CONFIG_GLOBAL=/dev/null`, discovery stopped above the project);
  the words of a preset are one rule, ApelinProtocol's `RunCodePresetRule`,
  which ApelinAgent's presets read too, with paths read from the same
  working directory — or an approval the app gave through
  `agentApprove` for a `shell_run` `approvalRequested` of this session, used
  once, and only for the command its `detail.command` showed (shell text
  as the `sh` script it is sent as) in its `workingDirectory`; any other
  run is refused and leaves the approval unspent. An `agentApprove` with
  `scope: session` for a request that offered it (`allowsSessionScope`)
  also leaves a session grant for exactly that command and directory,
  normalised the same way; the agent then sends an identical call as
  `RunCodeApproval.session` (its gate's remembered fingerprint), which the
  host runs only against a grant of this session, never spent, taken back
  if the worker refuses the decision and forgotten on `agentClose`. A root
  request (`asRoot`) is approved on its own `detail.rootCommand`, never a
  session grant and never a preset, and the relay takes it only with the
  app's `ownerVerified` (the device owner checked); `agentClose` forgets
  every unspent approval, a root one included. A call
  the agent sent as a preset that the host's rule does not count is
  refused with `RunCodeApproval.presetRefusal` (`denied`, reason
  `notAPreset`: the agent goes by `ApelinError.reason`, never the message);
  the agent then asks the user (`approvalRequested` with the command), sends
  it again with that approval. Nothing remembers the refusal: whether a
  call is a preset depends on the repository (a `.git` made, a
  `.gitmodules` removed), so the next one goes as a preset again and the
  host decides. The build/install digest rule reads the host's ledger
  (`HostDigestLedger`): the digest apelin-build answers in `projectCheck` ▸
  `descriptionDigests`, then `approvalDigestState` — the template's own runs
  without asking, an approved one too, a changed one asks (when apelin-build
  gives no digest the agent's own SHA-256 over the description stands in,
  which never matches, so it asks). `agentOpen` sets the session's mode in
  the ledger (`setMode`); relaying an approved `agentApprove`, the host reads
  what was asked from the session's own `approvalRequested` event and calls
  `recordApproval(digest, kind:, project:)` for a changed description or
  `allowRemoval(installationID:, session:)` for a package removal (a
  apelin_package_remove request carries `detail.packageRemoval.installationID`;
  without it the approval would never be spent), before
  the worker hears it, and takes the grant and the session's record of the
  decision back if the worker does not accept it; `agentClose` forgets the
  session.
- **Agent tool names** (owner, 2026-10-24). A tool that acts on what
  Apelin keeps — its projects and templates, the packages it installs, the
  device, the screen, logs and crashes, toolchains and SDKs, other
  conversations, memory, skills, its git settings, a notification, the
  feedback filed on Apelin, the conversation's own context
  (`apelin_conversation_compact`) — or reaches past the device (`apelin_web_fetch`,
  `apelin_git_create_repository`, `apelin_git_create_issue`) is
  `apelin_<scope>_<verb>` (`apelin_project_build`, `apelin_package_install`,
  `apelin_device_respring`, `apelin_git_set_author`, `apelin_feedback_send`);
  a generic verb on the
  session's own project is `<domain>_<verb>`: `file_read`, `file_write`,
  `file_create`, `file_edit`, `file_list`, `file_grep`, `file_find`,
  `file_show`, `shell_run`, and the repository's `git_*`. MCP tools
  keep kwwk's `mcp__<server>__<tool>`. Lowercase, `[a-z0-9_]`, a letter
  first, no `__`, at most 64 characters, which every provider takes
  (`AgentToolNameTests`). An agent tool extension's tools keep their
  manifest's names (`disassemble`, `symbols`, `assemble`) when a name
  keeps that rule, is no name `AgentToolName.canonical` knows, takes no
  `reason` argument and is declared by one installed extension only;
  otherwise the tool is left out, both of a duplicate
  (`ToolExtensionOffer`). Apelin's own names are ApelinProtocol's
  `AgentToolName`, which the session host's approval rules, the app's
  titles and widget and the agent read; what each tool does stays in
  ApelinAgent's `ToolCatalog`. `AgentToolName.legacyNames` keeps the names 0.1.8 and
  before used (and `notify_user`), and `canonical` answers the tool either
  kind of name means: the app titles an old conversation's calls as new
  ones, the widget and apelin_conversation_read show today's names, and the
  credential redaction masks a token whatever name the call was recorded
  under — a reopened session relays its whole log again. A reopened
  session's transcript is put in today's names before kwwk reads it
  (`LegacyToolNames.migrate`: calls, results and kwwk's tool
  declarations, never text), so no provider is sent a call to a tool the
  request does not offer. The host matches today's names only: an
  approval asked under an old one is refused, and the worker and host
  ship and restart together. Project instructions, memories and skills
  written before are not rewritten; the prompt says once that they may use
  the old names (`SystemPrompt.renamedToolsNote`). `ToolNameReferenceTests`
  fails on an old name in the prompt, a tool's description, a built-in
  skill or any source of the agent.
- **多账号认证与 Codex 工作区额度（2026-12-04，源码已接入，尚未完整验收）。**
  附加 OAuth 账号通过 `AccountAliasedCredentialSource` 映射回原账号实时读取与拒绝回调，
  保留提供商续期器及客户端；API 密钥按本次解析绑定，Anthropic 用 `x-api-key`，
  Google 用查询键 `key`，Azure 用 `api-key`，其它密钥沿用 Bearer，不替换 OAuth
  自带的认证解析器。Codex 查询由 `QuotaAdapters+Codex.swift` 独立承载：仅主端点
  明确永久不支持时回退兼容端点；工作区补充可用积分及月度支出上限，积分不标作美元，
  代码审查限额与主限额分开，明确支出封顶优先于额外积分。月度限额和累计用量只进详情，
  `summaryBalances` 不将其投影成余额；无限套餐详情仍显示实际已用数字。
  空刷新在缓存锁内保留最新真实数字与成功时间，不能覆盖请求期间到达的被动更新；
  只有套餐名称的被动缓存不阻塞第一次主动查询。保留本地账号失效代次、跨进程缓存锁、
  精确账号/池绑定、原有 WorkBuddy/Trae 积分接口和 30 秒门禁。
  回归：ApelinAgent 的 `ProviderAuthBindingTests`、`CodexWorkspaceQuotaTests`、
  `ProviderQuotaTests` 和 `SkillToolTests`；ApelinKit 的 `AgentQuotaDisplayTests`、
  `GitRepositoryAddressTests`；`Scripts/test-chat-transcript.sh` 接入云文件协调读取和
  额度格式化回归。当前手机通过清单后缺少 Xcode，`make check` 未能完整运行；
  `swift test` 也因缺少 swift-test 子命令未启动测试。兼容旧 Swift 的语法解析不等于
  类型检查或回归通过，完整编译与真机云文件、续期、工作区额度及界面验收仍需补做。

- **Agent credentials** are the keychain's: `KeychainCredentialSource`,
  service `wiki.qaq.apelin.agent`, access group `wiki.qaq.apelin.agent`
  (`keychain-access-groups` on apelin-agent only), after first unlock, this
  device only, never synchronised. The owner provisions one with no UI by
  dropping a file in `~/Documents/wiki.qaq.apelin/console/inbox/credentials/`
  — `<store id>.json` in kwwk's credential shape (any store id a provider
  below is kept under: `github-copilot`, `anthropic`, `anthropic-api-key`,
  `openai-compatible`, `openai-codex`, `kimi-coding`, …) or a kwwk `auth.json`
  map — and running `agentCredentialImport` (or opening a session, which
  imports first). Each file is opened without following links, bounded to
  64 KiB, read once, stored and unlinked whatever it held; the reply names
  store ids and reasons, never contents. The import runs in an apelin-agent
  instance named `credential-import`, so the item is written and read by
  the same signed executable.
- **账号登录会话隔离（2026-11-29）。** `SignInSessionPolicy` 用于模型服务商登录：
  「添加账号」即使使用空闲首账号位也请求独立浏览器会话，附加账号重新登录同样隔离；
  一般首次登录及 Git 设置里的 GitHub 登录保持原有共享会话。独立会话启动失败时取消本次
  后台登录并显示错误，不退回共享 Safari。`SignInIdentity` 在 OAuth 保存前只比同一服务商
  其他槽位：WorkBuddy 按服务端 uid、domain、enterpriseId；Trae 按 userId。昵称不判重，
  没有稳定身份时只认完全相同的非空授权凭据；API key 不在此限制内。重复或读取已有项
  失败时不写入任何槽位，原槽位重登允许，自身不参与判重。未知身份不能声称已可靠去重。
  `SignInPageCheck` 只在展示 Trae CN 官方 `/authorization` 前作无 Cookie、有界探测，
  不跟随重定向，只读错误前 1024 字节；仅明确 403 + octet-stream + 区域拒绝原文会中止。
  网络探测失败仍交给浏览器，取消必须透传。服务端区域限制不是本地能恢复的登录入口。
  WorkBuddy AI 官方 entry-policy 在本机当前无凭据请求下返回 `enable_oneid_only_login: true`，
  官方外层前端据此隐藏社交登录；底层表单仍有 Google/GitHub 按钮，不能概括为官方已取消
  第三方授权，也不能推断所有地区、账号及客户端版本的结果。当前依赖申请的页面与官网
  加载同一入口脚本，但尚无仍显示第三方按钮的官方成功对照；证据范围及脚本摘要见
  `Documents/Research/WorkBuddyAI-SignIn-Entry-2026-11-29.md`。
  不通过改 DOM、屏蔽策略、换域名或拼接旧入口恢复第三方按钮。
  本机 `make check` 过 51 项清单后缺少 Xcode，完整 Swift 回归与 UI 验收仍欠账。
  在具备工具链的测试主机运行现有 `make test`（为转录脚本提供 ApelinKit 模块目录），
  及 ApelinAgent 包内
  `swift test --filter 'SignInIdentityTests|SignInPageCheckTests|AccountDeskTests'`。

- **Agent sign-in** (`Packages/ApelinAgent/Sources/ApelinAgentWorker/SignIn/`,
  `Apelin/Interface/Settings/Accounts/`). Settings ▸ Model Providers (one
  row on the Settings root, the signed-in count beside it, pushing
  `ModelProvidersController`: signed in first with who as and a `…` menu,
  then the rest under Sign In with an Account and API Keys, searchable)
  signs in to every login kwwk offers, plus DeepSeek. API-key fields use native inset
  grouped sections, with Fetch Models in the navigation bar. Setup stores
  the key and gets the endpoint's model list before model selection; no
  arbitrary default model is probed. The selection page allows custom IDs
  only for API-key accounts. A trailing swipe removes an API model locally;
  saved hidden IDs keep it out of later discovery, and adding the ID again
  restores it. Custom IDs, hidden IDs and enabled IDs commit together on
  Save. Save probes every selected ID in the account
  worker before changing the device's enabled list; a long press offers
  Save Without Verification. A failure preserves the selection. These
  validation tasks use the existing sign-in task lifetime and cancellation.
  `ProviderProgress` uses AlertController's progress view for discovery and
  the existing AlertController-backed ProgressCard for cancellable work;
  Cancel stops both the UI task and backend task. Both dismiss before success.
  OAuth has no editable key, endpoint or custom-model controls. After OAuth,
  users only select enabled models; Copilot applies the selected IDs' policy
  opt-ins before saving, and a refusal does not silently count as activation.
  `agentModelList` and `agentModelActivate` are app-only operations forwarded
  to the credential worker. `agentAPIConfiguration` is also app-only: the explicit
  Edit Configuration form receives the stored API key and endpoint in a direct
  reply, keeps the key secure while editing, and prefills every saved field.
  `agentSetTraeCheckInDeviceID` is app-only too; it stores one account's official
  DID and returns only an acknowledgement.
  Account lists and task events remain secret-free; the console refuses this
  operation before sending it, so no key reaches its output or logs. DeepSeek's official
  Anthropic-compatible endpoint maps to the DeepSeek model family, not the
  Claude catalog; API-key discovery reads the endpoint's model-list API.
  `EnabledModels` owns only local, non-secret selections and custom IDs;
  sign-out clears them. The chat picker's sheet reads enabled IDs afresh at
  each opening and opens Model Providers when there are none. Each model row
  has a trailing Test button (also a VoiceOver custom action); it opens
  `ModelConnectivityController` without choosing the model or dismissing the
  picker. `agentModelTest` is app-only and goes to the credential worker, not
  a conversation: one user `Hi`, no system prompt, history or tools.
  `agentModelTestCancel` stops one running model test task without affecting
  open conversations. The Enable Models page can test every model in its
  list sequentially, showing per-row pass/fail status and allowing Stop;
  results do not change the enabled selection. Providers
  whose transport cannot avoid adding instructions fail explicitly before a
  model request rather than silently changing that contract. The result page
  shows success/failure, stage durations, first-event and first-text latency,
  total time, reply and any thinking, and a sanitized failure reason. A stage
  never reached is shown as such, not as zero. These are SDK/request timings,
  not DNS, TCP or TLS measurements. Results are selectable and stay only in
  that page; no conversation is created. The worker bounds its probe at 60 s;
  the app's IPC bound for this operation is 80 s so it does not discard the
  final report at the ordinary 20 s limit. The result sheet stays open while
  testing (a local Task cancellation would not cancel an XPC request).
  `Tests/ModelConnectivity/check.py --ios --entitlements build/Tool.entitlements`
  compiles and signs the standalone report regression on-device (the entitlement
  file comes from the device-executables skill). It uses the production report
  and wire values, with only trailing call commas removed for Swift 5.10, and
  checks stage timing, partial replies, empty replies, cancellation and deadline
  races. It does not test the SDK transports or replace `make check`.
  `ModelConnectivityTests` in ApelinAgentWorkerTests covers the pure-Hi context,
  optional settings, local-start filtering, missing credentials, blocked prompt
  providers and failure redaction; run it with the package suite on the CI toolchain.
  API-key model IDs need not occur in
  sign-out clears them. Model limits (owner, 2026-11-21, issue #68:
  relays, gateways and providers serve other windows than kwwk assumes):
  an API-key account's rows in Models lead with the check, as Wi-Fi's do,
  and end with a detail button (Token Limits, also the row's VoiceOver
  action) that pushes `ModelLimitsController`, the model's context window
  and maximum output tokens, each a whole number or empty (ApelinProtocol's
  `AgentModelLimits`: a window of 1,024 to 10,000,000, an output of 1 to
  1,000,000 and below the window, else nothing is saved; a window under
  64,000, where Apelin's own instructions and tools, about 26,000 tokens,
  start a chat at 40 % or more, an output over half the window or under
  1,024 asks before Save). Empty is automatic, what a session resolves the
  model with, which the
  field shows as its placeholder: `agentModelList {limitsFor}` answers
  `limits` for an API-key account's listed and asked models, each resolved
  as a session does (`ProviderModels.automaticLimits`, through
  `ProviderRegistration` from the stored key, no network): kwwk's catalog
  row, else its registration's default for an unknown ID (an
  OpenAI-compatible endpoint's 131,072 and 32,000 for every model), the
  output the reply kwwk sends on its own (none on OpenRouter); unknown, it
  says Automatic. `ModelLimitsStore` keeps them in the app's defaults by
  `AgentProvider.rawValue` and model ID beside `EnabledModels`, each
  model's entry read alone, non-secret, cleared on sign-out; a hidden model
  keeps its own. The composer reads them with the model
  (`ComposerModelSelection.limits`) and sends them as `modelLimits` on
  `agentOpen` and `agentPrompt` (absent: automatic, so the console and an
  older caller change nothing; an agent's message carries none, and a
  conversation an agent opens starts with its opener's,
  `SessionModelChoice`). The session applies them to kwwk's `Model` when
  it resolves it and with each message, between runs, as model, effort and
  tier (`AgentModelLimits.applied`, a value out of range left automatic,
  `sanitized`): `contextWindow` is what the request budget, automatic
  compaction at 75 % and the context notes measure against (Agent sessions
  ▸ Compaction); `maxTokens` caps one reply, which every wire's encoder
  sends as its own field (`OutputTokenPolicy`: Chat Completions'
  `max_tokens` or `max_completion_tokens`, Responses' `max_output_tokens`,
  Anthropic's and Gemini's), never above the window and on the OpenAI
  wires never above kwwk's 64,000, and the request budget reserves exactly
  it; on OpenRouter, where kwwk sends none of its own, the user's goes
  (`compat.omitsAutomaticOutputLimit` off). The journal's Session lines
  name the window and output and `limits=user`. The footer says a value
  cannot exceed what the server allows. Subscriptions get none: kwwk's
  catalog knows their models, no relay stands between, and Codex's wire
  takes no output limit at all (`OutputTokenPolicy.supportsExplicitLimit`).
  The chat picker is an uncached deferred context
  menu reading enabled IDs only, and opens
  Model Providers when there are none. API-key model IDs need not occur in
  kwwk's static catalog; OAuth IDs remain restricted to that provider's list.
  Each login is an `AgentProvider` case kept
  under one store id (`AgentProvider.storeID`), with kwwk's own flows:
  every subscription `OAuthSubscriptions.providers` names, through
  `OAuthSubscriptions.login` (public KWWKAuth API; for Copilot kwwk's
  model policy activation after selection) — a device code for
  GitHub Copilot, Kimi For Coding (kimi.com and, from kwwk 0.1.108, Kimi
  For Coding Global on kimi.ai, each with its own device id) and Grok;
  Safari with kwwk's loopback
  listener for Claude Pro or Max, ChatGPT Codex, Devin, OpenRouter,
  from kwwk 0.1.110, Antigravity and, from kwwk 0.1.118, Trae CN, Trae
  and Raccoon; a
  page kwwk polls for Cursor, Qoder, Qoder CN, WorkBuddy, WorkBuddy AI, Z.ai
  and BigModel; Kiro's own listener — and every API-key entry of KWWKCli's
  `loginProviders` (Anthropic, OpenAI, Google AI Studio, OpenRouter,
  OpenCode Go and OpenCode Zen, OpenAI-compatible), its fields mirrored
  once in `SignInKeyForms` (KWWKCli
  is an executable target), stored in kwwk's API-key shape (the key as
  `access`, no refresh, never expiring, `baseUrl` and `defaultModel` as
  extras — what KWWKCli's internal `apiKeyCredentials` writes, so it is
  rewritten in `AccountDesk`). DeepSeek adds an API-key form and its own
  `deepseek-api-key` credential item, separate from `openai-compatible`.
  OpenCode's two plans (owner, 2026-10-31; issue #23, after the OpenCode
  Go provider Burç contributed in PR #25) are kwwk's from 0.1.109
  (`OpenCodePlan`, `registerOpenCode`): an OpenCode Console key
  (`oc_sk_…`) for Go, the subscription, under `opencode-go`, or Zen,
  pay-as-you-go, under `opencode`, each wire at its own path under the
  plan's root and every request naming its conversation in
  `x-opencode-session`, which Go refuses a request without. Apelin adds
  only the cases, the key forms and model discovery at the plan's
  `<root>/v1/models`, which, like kwwk's routes, never reads a `baseUrl`
  an imported credential carries.
  Antigravity（原版直接 Code Assist 接入已由 kwwk 0.1.122 移除）现使用
  kwwk 0.1.138 的 `AgyOAuth` / `AgyModels`（#302、#310、#317）：Google
  OAuth2 + PKCE 使用动态本地回调端口，账号与模型按 kwwk 的 `agy` 标识
  存储；Apelin 在线协议仍保留 `AgentProvider.antigravity`，避免改变已保存的
  模型选择。新模型列表来自 Agy catalog，推理档位编码在模型 ID 中；聊天经
  用户配置的 AirRelay 端点发送 Anthropic Messages 请求，地址可来自 `baseUrl`
  或 `relayUrl`。旧 `antigravity` 凭据在账号列表读取时迁移到 `agy`：只有新项
  成功写入后才移除旧项，复制失败则保留旧凭据；退出登录会清理两个标识。重新
  登录会保留已配置的 AirRelay 地址，并显示其主机名；未配置地址时明确提示
  需要 AirRelay，而不再误报没有保存登录。
  Trae and Raccoon (owner, 2026-11-11; JanXiao's providers of PR #40,
  moved into kwwk as OpenCode Go was: kwwk 0.1.118, `TraeOAuth`,
  `TraeProvider`, `RaccoonOAuth`, `RaccoonProvider`) are signed in to as
  their desktop clients sign in. Trae is ByteDance's IDE in two builds
  whose accounts do not cross over: the China one, `trae`, which its users
  call Trae CN, and the international one, `trae-intl`, Trae. Its page
  calls back to any loopback port with `authCodeInfo` where an OAuth
  redirect has `code`, kwwk exchanges that at the build's account gate
  (the international build asks where its page is first and tries each of
  its gates) and keeps the gate, the account and the machine and device
  ids the sign-in made as extras; chats go through the client's own gate,
  which a model is asked through by the directory function that lists it.
  Raccoon is SenseTime's office assistant (xiaohuanxiong.com): its portal
  page is told to deliver its code to a loopback, and the office identity
  the sign-in answers rides on every request. Both renew through kwwk
  (`upkeep: .refreshed`). Apelin adds the cases, after WorkBuddy in the
  order, and their marks (Trae's one for both builds). Fetch Models reads
  the account's own roster from its gate (`TraeModels.fetch`,
  `RaccoonModels.fetch`) with the token as it is stored, and kwwk's
  bundled rows stand in when the gate does not answer; no reasoning level
  is offered for either, since no request made of their gates has carried
  one. WorkBuddy 的 `/v3/config` 由 `WorkBuddyModelCache` 缓存十分钟，保存完整
  在线模型而不只保存档位；账号列表冷启动也预载，模型选择器与真实会话共用。
  缓存键包含站点、实际 store ID、凭据与账号头摘要，并发读取合并；不按
  provider 的首账号借用能力。目录补全后恢复在线 `reasoning`、档位映射和
  请求兼容字段，明确禁用同样有效，用户显式设置的推理开关仍优先。模型列表的
  `extraModels` 先读实际账号 ID，只有首账号兼容旧 wire 键；附加账号不继承。
  默认限制解析也以实际账号供给凭据与 `AccountRefresher`，不退回首账号。
  Display order is Apelin's `AgentProvider.signInOrder`, independent of
  kwwk's registration order;
  `AccountDeskTests` fails when kwwk gains a subscription or a stored
  provider (`providerDirectory`) the table lacks, or when a provider here is
  one neither kwwk nor Apelin can register for a session.
  Several OpenAI-compatible endpoints (#60: there was one, and adding
  another replaced it): the first is `openAICompatible` as before, and
  each further one is a provider of its own, `openAICompatibleEndpoint(n)`,
  `openAICompatible.<n>` on the wire in that one spelling, n from 2 to 99,
  kept under `openai-compatible.<n>` (`CredentialProviderID`). So
  `AgentProvider` is no longer a raw-value enum: it is `RawRepresentable`
  and `Codable` by hand, one string as before, `allCases` lists the
  providers there are to sign in to (never an endpoint), and `kind` names
  the provider whose form, transport, name and mark an endpoint has.
  Whatever is kept by provider is then kept for each endpoint by itself,
  with nothing to migrate: the keychain item, the enabled, custom and
  hidden model IDs, the composer's model. `agentAccountList` lists the
  login once for each endpoint signed in to, in number order, each under
  its host, then once more not signed in, which is the one to add: the
  first while that is free, else the lowest number no endpoint has
  (`AccountDesk.listed`). kwwk knows one OpenAI-compatible login, so
  `ProviderRegistration` registers a further endpoint as that login from
  its own credentials; the model carries its base URL and the key is
  bound to the resolution, so two endpoints never share one. In Model
  Providers they are told apart by host, in the list, in the model menu's
  headings and in Sign Out's question, and Search finds one by its host.
  An OpenAI-compatible endpoint also chooses its API format: Chat
  Completions (`openai-completions`, the default, including credentials saved
  before this existed) or the Responses API (`openai-responses`). The first
  endpoint and every further one ask with an `apiFormat` choice field; the
  worker stores the selected kwwk `Model.api` value as an extra and rejects
  any other value by name alone. `ProviderRegistration.resolve` reads that
  extra after the catalog read and, for Responses, registers kwwk's
  `OpenAIResponsesProvider` with SSE only under the endpoint's provider scope
  and swaps the model's api, so the session dispatches to the right transport
  while keeping the endpoint's own key and address. Model discovery stays at
  `/v1/models` whatever the format. Edit Configuration restores the saved
  choice, so switching format needs no new sign-in.
  OpenRouter signs in both ways
  under one store id: `AgentAccount.alternativeMethods` names the key form
  beside its browser sign-in, and `agentSignIn{provider, method}` picks one
  (any other method is refused `badRequest` before the task is accepted).
  Kimi binds a grant to a device id: kwwk records it in the credential
  (`deviceId`), a sign-in again reuses the recorded one, a first one makes a
  new one (`KimiIdentity`), and neither the sign-in nor a session's refresh
  ever reaches kwwk's `~/.kwwk/kimi-device-id` (sessions build their
  `OAuthManager` with `KimiIdentity.refreshers(for:)`). A session constructs
  only its selected account's refresher; API keys construct none. Kimi's
  identity reads the local name through `gethostname` (`PrivateShapes`),
  never `ProcessInfo.hostName`, which may wait for network name resolution.
  Provider startup logs time credential reads, refresher preparation and
  registration separately; the extensions/MCP timer begins after provider
  resolution, so it never includes that earlier wait. `ProviderStartupTests`
  covers the per-account refresher set and recorded/new Kimi device ids.
  Sessions can use every
  provider: the first four keep their `ProviderConfiguration` cases, every
  other is `.stored(storeID:, model:)`. `ProviderRegistration` is shared
  by account verification and conversations: it uses kwwk's registration
  and transports, adds DeepSeek, and applies DeepSeek's catalog capabilities
  to its official Chat Completions endpoint. Unknown models keep their
  existing capabilities; model names alone never identify a provider. The
  app cannot write the keychain group, so every flow runs in apelin-agent's
  `credential-import` instance (`AccountDesk`), which stores the result
  where the sessions read it. `agentSignIn{provider, method?}` (app only) is a task
  of kind `signIn`, read with `agentAttach`, never resumed, one at a time
  (a new one ends the old `cancelled`, freeing its port) and ended `failed`
  after 15 minutes (`AgentSignInRequest.timeoutSeconds`). Its events carry
  only what the user must see or open: `deviceCode` {code, verificationURL,
  pageHoldsCode}, `authorize` {url, acceptsCallbackURL — false for a page
  kwwk polls and for Kiro, whose listener is kwwk's own}, `input` {fields:
  [{key, required, secure, defaultValue?, placeholder?}]}, then `state`.
  `agentSignInRespond{taskID, values}` hands back, once, the typed fields
  (`apiKey`, `baseUrl`, `defaultModel`) or a pasted `callbackURL`; the host
  checks the task is a running sign-in and forwards it to the running
  worker without keeping or logging it; a value that will not do is
  refused `badRequest` naming the field, never quoting it, and the flow
  goes on waiting. `agentSignInCancel{taskID}` is the host's cancel for
  that kind only. `agentAccountList` answers every provider, in kwwk's
  order, with `signedIn`, the method and any `alternativeMethods`, a typed
  key's endpoint host as `account` (its form's default when none was
  given) and `expiresAt` only for a sign-in nothing renews (Devin's
  session) — never a secret; `agentSignOut{provider}` deletes the item.
  The saved API key appears only in the app-only `agentAPIConfiguration`
  reply requested by Edit Configuration; it is never an event or log. No
  refresh token or authorization code is exposed; the device code is the one
  thing the flow shows. A loopback redirect is the URI kwwk registered for
  that provider (Claude's `http://localhost:53692/callback`, Codex's port
  1455, Devin's `127.0.0.1:59653`, OpenRouter's port 53693, Antigravity's
  dynamic `localhost:0/oauth-callback`), or, for Trae and Raccoon, whose
  pages take any, whichever port is free (`127.0.0.1:<port>/authorize` and
  `/auth/callback`): kwwk's NIO listener in
  the worker, through kwwk's `loopback` seam (`PasteableLoopback`), answers
  a browser on the same device, and is raced against the redirect address
  handed back as `callbackURL` for a browser that cannot reach it. The
  page (`ProviderLoginController`) opens the provider's page by itself in
  `SignInBrowser`, the system's sign-in browser, which shares Safari's
  cookies; the redirect is a plain loopback URI, not a scheme the app
  could claim, so that session waits on a scheme nothing redirects to and
  is closed when the task ends. A page the device cannot show is signed in
  to on another device (owner, 2026-11-11, #49: claude.ai refuses iOS 16's
  WebKit, "your browser or device software is out of date", and the
  sign-in could not be done at all): under a device code and on a browser
  step the page's link sits on a plate that copies it (`LoginLinkView`:
  its host shown, the whole address copied), with one line saying how a
  browser there finishes the sign-in (`SignInProgress.Step.elsewhere`,
  tested in `Tests/ChatTranscript`). A device code is entered there; a
  page whose link carries the code, or which kwwk polls, is only signed in
  to; a loopback flow's page ends that browser on a redirect it cannot
  open, whose address Paste Redirect Address reads from the clipboard and
  sends as `callbackURL` — a refusal is a notice, in the app's words for
  `badRequest`, and the sign-in goes on waiting. A page that returns to a
  listener on this device and takes no pasted address (Kiro: a loopback
  address among its query's values) gets the plate and no line, since no
  other device can finish it. Proven on the Mac by `AccountDeskTests` (fake flows and
  listener, an in-memory store, no secret in any event: a device code that
  is typed and one that is only checked, Kimi's device id, a loopback with
  a paste, Antigravity's own kwwk login up to its Google page, a polled
  page, every key form, OpenRouter both ways, kwwk's lists covered); on a
  device by `Documents/Console/scripts/accounts.json` (start, read, refuse
  and cancel a device code, four loopbacks, OpenRouter's, Antigravity's,
  Trae CN's and Raccoon's, a polled page and two key forms; signs nothing
  in) and, by name,
  `a2-api-key-sign-in.json` (a placeholder key in and out again, which
  replaces the device's openai-compatible sign-in); the real sign-ins by
  hand.
- **Diagnostics** (`Apelind/Dispatch/{Logs,Diagnostics}Handler.swift`,
  `Packages/ApelinDiagnostics/Sources/{ApelinDiagnosticsWorker,ApelinLogReaderWorker}`).
  A `logStream` with a `filter` opens a task on apelin-diagnostics (icli as
  mobile) and answers its first batch; one with `stream` reads on. The worker
  reads its first second before accepting, and answers `denied` when the
  live log is not readable as mobile — only then does the host start
  apelin-log-reader (root) with the same request. Either streams `log`
  events {time, process, pid, subsystem, category, level, message} as they
  arrive, with no gap, for `windowSeconds` (default 30, 1–600) or `limit`
  (default 1000, 1–5000, then `truncated`), then `state` `succeeded`. The
  root reader keeps one LoggingSupport live stream open for the window;
  apelin-diagnostics keeps one icli `SyslogStream` open for it. icli
  filters by subsystem (dotted children), category, pid, message and level
  before anything counts; process (icli's is a substring, Apelin's the
  whole name) and `since` stay Apelin's, and every entry passes
  `LogFilter.matches`. icli's stream ending `interrupted` in the first
  second with nothing heard is `denied`; later, `truncated`
  {`reason: source`}. A streaming call belongs in icli, not beside it —
  `SyslogStream` is that call.
  Crash report ids are file names in icli's three crash directories.
  `crashOpen` is the host's own (open as root, `O_NOFOLLOW`, canonical parent
  equal to one of the three, regular, ≤ 16 MB, read-only descriptor);
  apelin-diagnostics asks it for a report mobile cannot read.
  `crashSymbolicate` decodes the report with ApelinCrash, symbolicates
  against every dSYM in `Builds/<projectID>/` (and the project folder) by image UUID (no image is
  opened by a path a report names) and ranks suspects. `confirmLoaded` is a
  task (kind `confirmLoaded`, read with `confirmLoadedAttach`) the session
  host owns, so the respring it may trigger — which takes the app down, not
  apelind, its session host or the worker — cannot lose the answer. The
  worker checks the request before accepting, then emits `stage`
  {`listening`, `trigger`} and ends with `state` `succeeded`
  carrying the `ConfirmLoadedResponse` as `result` (the check ran; whether
  it found the tweak is `result.loaded`), kept on disk with the task whether
  or not anyone is attached; `ApelinService.confirmLoaded` starts it and
  reads it to the end. The evidence is the marker `ApelinLoaded <buildID>`
  under the package id's subsystem, heard on the live log, which starts
  listening before an optional `trigger: respring` (the host's respring,
  icli's FrontBoard relaunch when the host has none); the live log has no
  history on iOS (icli and the root reader stream only; `OSLogStore` is
  current-process only; there is no `log` tool), so a marker logged at the
  target's launch is seen only with the trigger, or with the target
  relaunched during the window. The window, `logWindowSeconds`, is 1–600 s
  (default 15, 30 with a respring; 60 at most until issue #76), the bound
  of `logStream`, whose one icli `SyslogStream` it now keeps open too
  (`Diagnostics.listen`; `captureSyslog` stops at 60 s), and the listen
  ends as soon as the target logs the marker, so a long window costs only
  a miss its time. `confirmLoadedCancel` (the app's, or an agent's for a
  check its own session started, `LoadCheckCancelRules`) ends it at once,
  skips a trigger that has not run, and ends the task `cancelled`; the
  worker keeps each running check by task (`LoadCheckRegistry`) before the
  host hears it accepted. Beside the marker, the target process
  (`process`, `ConfirmLoadedResponse.process`, issue #76): icli's process
  list (`listProcesses`: sysctl `KERN_PROC_ALL` and `proc_pidpath`, each
  process by pid and executable name, nothing inside one) read as mobile
  when the check begins and once a second while it listens
  (`ProcessWatch`), so "not started" is told from "not loaded": running
  when the check began, started during it, or never seen; a pid that
  logged the marker counts as seen, a process that starts and exits
  between two looks without logging it is not, and a list unreadable at
  the start is `unavailable` and read no more. `loaded` is still the
  marker's alone. A bundle-ID target is the running app's executable, else
  the installed app's (icli's `listApps` and its bundle's Info.plist), so
  a check can wait for the app to be opened; an id no app has is
  `notFound`. The filter from `apelin-project.json` is
  checked statically. The image list is **never read** (the evidence says
  `notRead`, naming no iOS version, since it holds on every one): reading
  SpringBoard's image list panicked the iOS 27.0.1
  kernel on 2026-10-17, twice with the task-port read of dyld's image
  infos in place and once more through the region-path walk
  (`proc_pidinfo PROC_PIDREGIONPATHINFO`) alone. Both readers and
  `com.apple.system-task-ports.read` are gone; `imageCheck` still decodes
  and is refused with `badRequest` before the task is accepted
  (`Documents/Console/scripts/i3-image-check-refused.json`). `uiAction` with a
  `targetID` waits up to 3 s for that app, not just any app, to settle as
  the verified foreground app, and runs only then; `tapElement` waits up to
  3 s for its element (icli's `waitForElement`) and taps once; `type` goes
  at icli's own 30 ms a character and answers `typedTextMatches` and
  `fieldValues`, the values the visible elements took on while it went in
  (icli names no text-field role), so lost characters show.
  `press` is `wake`, `home`, `lock` (IcliKit's `pressButton`, `lock` its
  `power`; 2026-10-29) or `unlock` (below). While the device is locked or
  its screen is off, the UI tree and every action but a wake and an unlock
  answer `conflict`, saying which and that a wake comes first. A wake runs
  on either and answers what it left (`locked`, `screenOff`): a device
  without a passcode is past its lock screen, one with a passcode stays on
  it. IcliKit 1.0.0 has the press and the wake with the same iOS code as
  0.9.0; it carries `unlockDevice` too, never called in process, so
  apelin-diagnostics has no `com.apple.keystore.device`.
  *The device passcode* (owner, 2026-11-21, reversing "nothing in Apelin
  asks for, keeps or types a passcode": "设置里面要允许保存解锁密码，这样
  agent 可以走 apelin 的接口去 unlock device（唤醒、解锁、进入主屏幕），方便自动化测试。
  密码保存到 keychain，要求调用 icli 设备解锁的 command line 测试通过才允许使用。
  注意避免多次调用错误密码导致设备被锁"; `Operations/DevicePasscode.swift`,
  `ApelinDiagnosticsWorker/DevicePasscode/`, Settings ▸ Agent ▸ Device
  Passcode, `Apelin/Interface/Settings/DevicePasscodeController.swift`).
  The user saves this device's passcode in Settings so that an agent can
  unlock the device for automated testing. apelin-diagnostics alone keeps
  it, in the keychain (`KeychainDevicePasscodeStore`: service and access
  group `wiki.qaq.apelin.device-passcode`, `keychain-access-groups` on
  apelin-diagnostics only, after first unlock, this device only, never
  synchronised), and it reaches the keybag only through icli's command
  line, `<install root>/usr/bin/icli device passcode unlock
  --passcode-stdin --max-failures <当前计数加一，最多四次>` (`IcliPasscodeCommand`; the executable
  a regular file, root's and writable by root alone, in a folder the same;
  the passcode on standard input, never in argv, the environment, a file,
  an event, a log, a journal or a reply), which carries
  `com.apple.keystore.device`. `devicePasscodeState`,
  `devicePasscodeSave {passcode}` and `devicePasscodeRemove` are the app's
  alone (CallerPolicy lets no worker call them), and the console refuses
  `devicePasscodeSave` before sending it. *Test and Save* (`DeviceUnlock`)
  is one request: icli's `status` read first (no passcode on the device:
  `noPasscode`, nothing saved; icli without `device passcode`, exit 64:
  `icliOutdated`; the keybag locked, an unreadable counter, four or more
  failures, a back-off or a block: nothing tried), icli's ledger of
  rejected passcodes cleared with `forget --force` when it holds any (the
  user typed this passcode now, on an unlocked device below the ceiling),
  the side button, a wait of up to 15 s for the keybag to read locked
  (else `didNotLock`, nothing tried), one attempt, and the passcode saved
  only when icli answered exit 0 with `result: unlocked` and `attempted:
  true`; then Home and one swipe up pass the Lock Screen back to Apelin.
  The reply comes once the test is over; the app, behind the Lock Screen
  meanwhile, reads `devicePasscodeState` again if it is lost. *The
  agent's unlock* is `uiAction` `press` `unlock` (`DevicePasscode.unlockButton`):
  on a device already unlocked and lit it does nothing, on one unlocked
  and dark it only wakes it; locked, it reads icli's status, and only when
  the keybag is locked does it use the saved passcode, then wakes, passes
  the Lock Screen (Home, then one swipe up from the bottom edge; nothing
  types into it) and, once the app in front has settled (a Home pressed
  while the Lock Screen goes is lost), presses Home, answering what it
  left. It takes no
  target, and an app on the refused list (Apelin) beneath the Lock Screen
  does not hold it back, since it leaves the Home Screen in front; every screen rule
  still holds — Strict asks, Ask Before Using the Screen asks every time.
  Refusals: `conflict` with reason `devicePasscodeNotSaved` (locked, none
  saved) or `devicePasscodeRefused` (reached the failure ceiling, unreadable
  counter, back-off, block or a rejected passcode in icli's ledger), nothing
  tried; `denied` with `devicePasscodeRejected` once it tried and was rejected.
  **一次调用只尝试一次**（融合 Luros 1.0.7，2026-12-01）：设备失败计数可读且
  为 0～3，没有输入延迟、阻断或恢复倒计时才允许尝试；达到四次就停止。
  icli 在其账本锁下再次检查“当前计数加一、最多四次”的阈值；并发增加计数会拒绝，
  不自动重试。部分设备手动解锁不清零，不能把一次历史失败视为永久禁用。
  `attempting` 仍在使用前写入；只有确认解锁或明确未尝试才恢复 verified，且仅恢复
  本次标记。拒绝、未知结果、信号、超时、崩溃中断都不能再次自动使用该密码。
  调用在工作进程中串行；自动解锁不清理 icli 旧拒绝账本，只有用户主动重新测试可以。
  独立授权和屏幕审批保持原样；智能体不能读取／输入密码，不能直接执行
  `icli device passcode`，被拒绝后请用户自行解锁。
  `DeviceUnlockTests` 与 `IcliPasscodeCommandTests` 使用模拟 keybag 和命令脚本，
  不消耗真实设备密码次数；完整 Swift 测试及真实锁屏行为仍须单独验收。An agent's
  action never reaches Apelin itself (`AgentUIActionRules`): the host sets
  its `refusedBundleIDs` to `wiki.qaq.apelin`, whatever the agent sent, and
  apelin-diagnostics answers `denied` for a target on that list, before
  reading anything, and for an app on it in front — on the settled read
  the action is then bound to, verified or not, with no target too. It
  holds in every mode, so no approval or preset lifts it: approving or
  changing a setting stays the user's, and a project is deleted with
  apelin_project_delete (Agent sessions), never by taps. The app's and
  the console's actions carry no list, and the screen and the tree stay
  readable. While a session's Ask Before Using the Screen is on (owner,
  2026-10-30; Approvals ▸ The screen), its agent's tree reads and actions
  go only on the approval naming exactly each. Screenshots go back as an
  unlinked temporary file's descriptor, JPEG.
- **The hello** has a five-second bound per attempt, guarded by connection
  generation, retried every second; the fallback to the unprivileged backend
  comes ten seconds after the first miss (`Apelin/DaemonClient.swift`). After
  it answers, the connection stays open — a connected app is work that keeps
  apelind up — and is said hello to again after it drops. Without the
  backend, calls fail with `backendUnavailable` after one fresh hello.
- **The build number** is passed on the xcodebuild line and never written
  back: CI passes its run number, a local build the commit count.
  `Configuration/Version.xcconfig` holds the marketing version and the number
  an Xcode-run build carries; `make set-version` writes both.
- **The SDK tier** (2026-10-29): the app is linked against the iOS 27.1 SDK
  or later (`IOS_SDK_TIER` in the Makefile). The SDK, not the floor, picks
  how an iPhone Duo treats the app: from 27.1 it runs edge to edge, its
  navigation and toolbar items in one vertical bar beside the content (on
  the outer display and the inner one held sideways), and the safe area's
  sides differ; against 27.0 it stays clear of the status bar's edge, and
  against 26 it sits centred with empty space around it. The floor stays
  `IPHONEOS_DEPLOYMENT_TARGET`. `make build` and `make install-app` refuse
  an older SDK (`sdk-tier`), `_package` reads the SDK back from the
  `Apelin.app` it ships (`vtool -show-build`), and CI runs on the
  `xcode-27` image with Xcode 27.1 selected by name, since that image's
  default may be newer. A layout reads size class and the space it has,
  insets each edge by its own safe-area inset, and leaves bars to the
  navigation controllers; nothing asks whether it is on an iPhone Duo.
- **Strings**: one catalogue, `Apelin/Resources/Localizable.xcstrings`, kept
  the manual way — a key Xcode cannot see stays `extractionState: manual`,
  `make check` refuses `stale`. Prune by hand with Xcode closed, passing every
  source root: `Scripts/prune-xcstrings.py Apelin/Resources/Localizable.xcstrings
  Apelin Apelind Shared Widgets Workers Packages`. Never `--delete-orphans`: the
  project has several targets now. The widget extension is a bundle of its own
  and keeps its own, `Widgets/Extension/Resources/Localizable.xcstrings`, the
  same way; the gates run over both. Apelin ships the thirteen languages the
  sibling apps ship (owner, 2026-10-22): English, Arabic, German, Spanish,
  French, Italian, Japanese, Korean, Portuguese (Brazil), Russian,
  Vietnamese and Chinese (Simplified and Traditional, Taiwan usage), all
  in the project's `knownRegions`. A key goes in with all twelve
  translations, and so does a key of `Apelin/Resources/<language>.lproj/
  InfoPlist.strings` (the camera prompt and the three document type
  names): `make check` runs `Scripts/check-translations.py`, which refuses
  a key missing one. Use the words the siblings already use for the same
  English string — Fila, Irisin, Xrash, iGhostVT and Inspector ship the
  same languages. xcodebuild never merges a new key into a catalog (only
  the IDE does), so a string added outside Xcode is in no catalog and shows
  in English everywhere: `make build` runs `Scripts/check-catalog-keys.py`
  over the app's and the widget's `.stringsdata`, which refuses a key the
  compiler extracted that its catalog lacks (the Model Providers menu's
  "Edit", 2026-10-29). Put each one in by hand, with its translations.
- **Licenses**: the reviewed discipline (`Licenses/README.md`). A dependency's
  notices land in `Licenses/` and `review.json` in the commit that adds it.
  GPL-family text fails the build except for an entry in `review.json` ▸
  `gplExceptions`, keyed by notice id, text hash and pinned revision, with
  the owner's acceptance. There are two (owner, 2026-10-17). libgit2 is
  GPLv2 with the linking exception, its bundled xdiff
  (LGPL-2.1-or-later) a known, accepted item, linked only into
  apelin-environment. z2d, inside libghostty, is MPL-2.0, unmodified and
  linked statically into the app only. Its GPL wording is only MPL
  section 1.12's definition of "Secondary License", and its notice names
  where the source is, per section 3.2.
  `review.json` `excludedPaths` names, per pin, folders its own manifest
  never compiles (libpng and zlib's `contrib`, libpng's `ci`); the collector
  does not walk them. A component compiled from a checkout with no license
  file (BoringSSL in swift-nio-ssl) or kept under a name the collector does
  not walk (icli's ios-mcp notice) gets a `Licenses/<name>/` folder. So does
  vendored source: Runestone (`Runestone`, `tree-sitter`,
  `TreeSitterLanguages`, one `tree-sitter-<language>` per grammar), each
  folder the same text as the `LICENSE` beside the source, which `make
  check` compares. So does every component inside a prebuilt binary the
  app links, found by reading the binary rather than trusting its
  wrapper's LICENSE: each component of libghostty.a (`ghostty`,
  `ghostty-*`, with FreeType taken under the FTL, not GPLv2); and each
  SwiftMath font (`font-*`, OFL-1.1 or GUST), whose `OFL.txt` and
  `GUST-FONT-LICENSE.txt` the collector does not walk. The glyph sets in
  libghostty's embedded Symbols Nerd Font are covered too, one
  `ghostty-nerd-fonts-*` folder per set in Nerd Fonts 3.4.0's
  `license-audit.md`. `binaryRevisions` holds libghostty-spm, so an
  upgrade means reading it again.
- **UI dependencies** (owner, 2026-10-17: bundle everything, package size
  does not matter). The app target alone links DisplayLink, ListViewKit,
  Litext and LitextAnimation, MarkdownView and MarkdownParser, Runestone's
  Runestone, RunestoneLanguageSupport and RunestoneThemeSupport, and
  libghostty-spm's GhosttyTerminal and GhosttyTheme (`upToNextMajor` from
  2.2.2026101502, the same as iGhostVT). Through them come SwiftMath,
  swift-cmark, LRUCache and swift-collections, still the one pin kwwk
  shares. Everything is static, so nothing new is a dylib. The one
  `@rpath` library the app gains is `libswiftCompatibilitySpan.dylib`,
  which Xcode embeds in `Apelin.app/Frameworks/`.
- **Runestone is vendored and trimmed** (owner, 2026-10-17, the way Irisin
  does it): `Packages/Runestone` is simonbs/Runestone 0.5.2 from source,
  from Irisin's copy (the Xcode 27 `TreeSitter.h` fix, typed pointers,
  `EditMenuController`, themes in code), with the Tree-sitter runtime and
  only the grammars Apelin highlights: C, C++, Objective-C, Swift, Bash,
  Python, Ruby, JSON, YAML, Markdown and Markdown inline, XML and Make. The
  last three are upstream tree-sitter-grammars at ABI 14 (Make's parser
  regenerated with the 0.24.7 CLI; README.md there says how).
  tree-sitter-comment and -regex went too: nothing kept injects them.
  `RunestoneLanguage(fileName:)` is the one file → language lookup;
  Logos (`.x`, `.xm`) and `.h` read as Objective-C, a `control` file as
  YAML; `RunestoneLanguageProvider` serves Markdown's fences and a
  Makefile's recipes. The queries are compiled in as string literals, so
  the only resource bundle is Runestone's own `Runestone_Runestone.bundle`
  (theme colours, strings, privacy manifest), which Xcode copies beside
  the executable and the packager requires. The package has no tests:
  it has no Mac build (UIKit), so `make harness` skips it, and a grammar
  of the wrong ABI or a query with a predicate Runestone drops fails
  silently, as plain text. After touching it, put the app on a vphone
  (`make vphone-app`) and open a file of each language it changed, and
  one that injects it, to see them coloured. A grammar put back is paid
  for in the binary: add one as README.md says, with its notice, and
  look at it on the vphone.
  The product links whole whether or not anything imports it (Swift
  metadata keeps `RunestoneLanguage` alive): on 2026-10-17 the shipped
  app binary went from 14.9 MB without Runestone to 30.7 MB with these
  thirteen, Objective-C's tables the largest (5.5 MB of object); the
  xcframework with all 38 languages in use made it 55.0 MB.
- **The root** is laid out as ChatGPT's and FlowDown's (owner,
  2026-10-21): `RootInterfaceController`
  (`Apelin/Interface/Root/`), a container of its own, no
  `UISplitViewController`, with the sidebar's navigation controller and
  `DetailNavigator`, whose picked page — `ChatController` or the icon —
  is the stack's root. The window's horizontal size
  class and width pick the layout, never the idiom or a device's size.
  Regular with room for 340 pt of sidebar beside a page 402 pt wide, an
  iPhone's (an iPad, an iPhone Duo's inner display held sideways): a 340 pt
  sidebar beside the navigator, hidden or brought back by the button first
  on the navigator's bar. Compact, or regular without that room (an
  iPhone, the Duo's outer display, its inner display held upright: 669 pt,
  where the sidebar beside it left the page 329 and, at the 27.1 SDK tier,
  no room for the page's title): the navigator is the screen and the
  sidebar a drawer under it, the window's width less 64 pt (at most 400): the same
  button (`line.3.horizontal`) or a pan to the right on a root page slides
  the page aside, dimmed; a tap or a pan to the left on the shade, VoiceOver's
  escape, or picking or starting a conversation slides it back. A pushed
  page keeps its back button and swipe; the drawer opens from the root.
  While the sidebar is out of sight a New Chat button is last on a root
  page's bar. The sidebar reports what is picked through `onSelect`. The sidebar holds the current project's
  conversations (owner, 2026-10-19, 2026-10-21): its bar is the project's
  name as a plain navigation title at the leading edge (`.editor` style),
  and a plus on the right whose menu (owner, 2026-10-22) is New Chat, as
  the toolbar's, and New Project, as a form sheet. Under
  the bar a search field, hidden until the list is pulled down, filters
  chats ("Search chats"). Its toolbar is New Chat on the left, with the
  Projects folder immediately left of Settings (a gear) on the right.
  The button shows the selected project's icon, or the folder in General Chat,
  with its current selection in the accessibility value. Its uncached menu has
  a fixed order: General Chat, a separator, the project names, a separator,
  and All Projects, which opens the management sheet. The projects are
  listed newest first (owner, 2026-10-30, issue #22; `ProjectMenuOrder`,
  tested in `Tests/ChatTranscript`), a project as new as the latest
  conversation the reader started or wrote in it (`lastInteraction`) or
  its folder's creation, whichever is later: the five newest, and the open
  project wherever it falls, then the rest in a More Projects submenu,
  shown only when there are more. Each row is `Name - Count`
  (`Pineora - 3`; owner, 2026-10-31, issue #28): the name, then how many
  of its conversations show the unread dot, the name alone with none and
  never `- 0`; General Chat counts its temporary conversations and More
  Projects the projects inside it, so one hidden there is still found
  (`ChatUnread.Counts`, one format, `%@ - %lld`). Menu rows have no icons
  except the system's selected checkmark. The toolbar is
  glass on iOS 26 and the toolbar's blur before it. Before iOS 26 the
  accent is black in the light and white in the dark, the window's tint
  and AlertController's (`AppAccent`; owner, 2026-10-22); with Liquid Glass
  it stays the system's blue. With no project open
  the title is "Apelin" alone, with no subtitle (owner, 2026-10-21) and
  no menu, and New Chat starts a temporary
  conversation, as ChatGPT's temporary chat: it belongs to no project and
  is kept in `~/Documents/wiki.qaq.apelin/Temporary/<conversation>/`,
  its working folder too. `agentOpen.temporaryID` names that UUID; the host and worker both check the canonical direct child before using it. Below the bar
  the conversations in the system's inset grouped table, cells and
  headers as they come (owner, 2026-10-21: simple and native), a picked
  row's ground black at 0.1 (white in the dark) rather than the system's
  darker grey — a
  title on one line each, with a system activity indicator at the trailing
  edge while `ChatSummary.isWorking` is true (and "Working" as the row's
  accessibility value), or else a yellow dot while it is unread ("Unread"):
  `ChatRowStatusView`, the spinner's size with the 10 pt dot centred in it,
  so the two share a centre and the title keeps its width whichever shows.
  Unread (owner, 2026-10-31, issue #28; `ChatUnread`, tested in
  `Tests/ChatTranscript`) is `ChatSummary.isUnread`, saved with the chat
  (absent: read) and kept apart from working, which wins while it works.
  A conversation becomes unread when its task brings an assistant message
  with text, an error, a turn's end the reader did not stop (`aborted`) or
  an approval asked while the reader is not looking at it — never from a
  reopened session's replay (`take` reads past it), the reader's own
  message, a title, a queued echo or a count; events read at launch past
  the saved cursor count. Looking at it is `ChatRuntime.viewedChat`, which
  the root sets (`syncViewedChat`): the conversation page is the column's,
  the app is active and no drawer is out over it — an open drawer is not
  looking, so a reply behind it gets its dot, and closing the drawer over
  it reads it; a sheet over the page still counts. Becoming looked at reads
  it, and so does sending in it. `SidebarController.refresh()` reconfigures a row
  whose title, working or unread state changed without changing selection or order; the runtime derives working state from prompt/finished events.
  The saved conversation is restored at launch; an iPhone, or any drawer
  layout, without one creates a new chat only after its project selection
  is restored. New Chat reuses the project's untouched conversation (no
  events, session, draft text or attachments, not pinned) instead of adding
  another empty row. 启动清理空会话时保留全局选中项及每个项目最后打开项。
  切换项目优先恢复该项目最后实际打开的会话（2026-12-12），
  独立按项目身份保存；后台输出与最后发消息时间不覆盖记忆，也不改变列表排序。
  记忆失效才回退到最近交互会话，普通聊天独立保存。切换不关闭抽屉；
  only a row or New Chat the reader picked puts
  the drawer away. A drawer always has a conversation behind it: an empty
  project, deleting the picked conversation, or a window narrowing onto the
  icon starts one — only if the icon is still there once that layout pass
  is over: launched in the background (a Live Activity relaunches the app
  after a reboot), the scene is not laid out before the saved
  conversation is restored, its first layout comes inside the restore's
  own showing of it, and a New Chat took its place (issue #38). The
  drawer's pan yields to content scrolled sideways (a
  code block, a table, the attachments) and to a text selection. Conversations
  form a tree (owner, 2026-11-07): only roots participate in pinned/day
  sections, under the day the reader last started or wrote in the root
  (Today, Yesterday, the weekday
  within the week, then the date), newest first (owner, 2026-10-29:
  `SidebarOrder` by `ChatSummary.lastInteraction`, saved as `updated`).
  New Chat sets that time, on an untouched conversation it reuses too, and
  so does each message the reader sends, a queued one included, the moment
  Send is tapped; nothing the agent or another conversation does changes
  it — output, a title, an approval asked, a message
  `apelin_conversation_send` delivers, a compaction, a reopened session's
  replay —, nor do picking a row, Approve, Deny, Stop, pinning or
  renaming, so the list holds still while conversations work in the
  background. A conversation an agent opened keeps the time the app took
  it in (`ChatAdoption`) until the reader writes in it. A leading swipe pins, a trailing one
  deletes, a long press offers the same actions, and an empty list shows a filled symbol, its
  words left to VoiceOver. Every conversation listed offers Delete,
  whatever it is called or holds (owner, 2026-10-30, `ChatRowAction`: an
  untitled one — a first message on its way, a draft, a pinned New Chat,
  one an agent opened before it had a title — swiped to Stop alone while
  it worked, and at rest to UIKit's default Delete, which does nothing
  here, its swipe answering nil); one at rest goes at once. One still working — a turn, a
  compaction, an approval waiting — has Stop beside Delete, and its Delete
  asks first: Stop and Delete stops the run as Stop does, then deletes
  (`ChatDeletion`). Settings and the picker are form
  sheets through Xrash's `presentAsFormSheet` (`Interface/Components/`). The
  list contains only persisted conversations; no sample conversation is injected at launch.
  `ChatRuntime` owns drafts, session IDs, task cursors and histories; each chat is atomically saved under `Chats/`. A saved chat that does not decode is moved into `Chats/Unreadable/` and named in the journal, never left to stop the others loading, and a `Chats/` that cannot be read still leaves the list loaded, empty, so a new chat starts (issue #33). A chat is removed from memory only after its session closes (an absent session is already closed) and its file is deleted; later queued saves cannot restore it.
  Projects are read from validated project folders, and the picker refreshes them on appearance. Its swipe and context menu can delete a project after confirming its name: close its chat sessions, remove only its real direct-child directory in `Projects/` without following links, then remove its chat histories. A project whose folder goes some other way — an agent's apelin_project_delete, a command, another app — takes its conversations with it the same way (`DeletedProjects`, `ChatRuntime.forgetDeletedProjects`), at launch and on each change `ProjectCatalogMonitor` reports: banners withdrawn, any session the host left open closed, histories removed, and the sidebar on General Chat when it showed that project; a `Projects/` that does not read takes nothing. Only a disappearance the app saw counts (#37): a project listed in an earlier reading of the same `Projects/`, by its device and inode, and missing from this one, the names last read kept beside it in `projects-seen.json` (a name gone stays there while a conversation of it is left, so one not taken away is tried again). A folder the app has not read before has seen nothing and takes nothing: a wrong data folder (0.3.5 on rootless read its data container's empty `Projects/` and took every project's conversations at each launch), a `Projects/` made again after it went, the first reading after an upgrade. With nothing picked the detail column shows
  the app's icon (`NothingSelectedController`) beside the sidebar; behind a
  drawer it is always a conversation. The placeholder cross-fades into a
  selected page, and the first transcript layout jumps to the bottom without
  animating. Never hide a
  `UITabBarController`'s bar to simulate that hierarchy.
  *The conversation page* (`Apelin/Interface/Chats/`, owner, 2026-10-21)
  is made once: the root keeps one `ChatController`, picking a
  conversation hands it over with `use(_:)`, and the navigator shows it
  again only when something else is its root. Switching never builds a
  page: the bar's title — the system's bar, its `titleView` a
  `ChatTitleView` drawing the name in the bar's own headline at the
  default size, `.label`, through Litext's `LTXAnimatableLabel` — rolls to
  the new name with `LTXNumericTransitionAnimator` and its `policy`
  (only on screen; a page coming back shows its name at once); the
  message list is replaced with a new ListViewKit `ListView<ChatMessage>`
  before applying the new conversation's live event rows, without transition
  animations or retained rows from the previous chat; and the
  composer's draft is kept per conversation on disk and put back, so
  nothing typed in one shows up in another. User text sits in a trailing,
  content-sized bubble with 12 pt padding and corners and a 10–15% accent
  gradient, following FlowDown. Its width leaves another 20 pt on each side
  inside the list insets before applying the 800 pt cap; text measurement and
  layout use that same limit. Assistant text uses MarkdownView for headings,
  lists, code, tables and math. Neither MarkdownView nor Litext makes text
  an accessibility element, so `ChatMarkdownView` makes its document label
  one, labelled with the rendered text and each attachment (a list marker,
  a code block, a table) as it would be copied (`spokenText`), worked out
  only for a view in a window, never for the one measuring rows; the view
  stays a container, so a code block's and a table's own controls are still
  reached. Without it VoiceOver, and any reader of the accessibility tree,
  found no reply text at all. Received images use an aspect-aware album with
  2 pt gutters (single, paired, leading portrait and balanced rows); Quick Look
  opens the selected image and pages through its album. `title` is still set, for
  the back button and the window. The title view asks the bar for all
  its room, so its frame holds still while the names roll, and places
  the text itself: centred on the bar as the bar's own title is, slid
  aside only as far as the items need, and cut with an ellipsis (Litext
  has no truncation); it is one header element named by the title. The
  composer (`Chats/Composer/`) is FlowDown's rich editor brought across
  (below, *Lists and rich text*): `ComposerView` stacks its bands
  (`ComposerSectionView`, the text band `ComposerInputView` alone for
  now; the attachments bar, quick settings bar and control panel join
  `sectionSubviews`) on one rounded ground — `UIGlassEffect` on iOS 26, a
  card with a plain layer shadow before it (no ColorfulX) — and publishes
  its height. The text band keeps FlowDown's three layouts (at rest,
  focused and empty, with text: More gives way to Send), return, ⌘
  return and ⌥ return by `ComposerBehavior`, a pasted image or a paste
  over 512 characters handed to the delegate, and its edit menu. Its
  icons are SF Symbols on `ComposerIconButton`, an element with the
  button trait and the name of its action. It
  sits on `view.keyboardLayoutGuide`, no wider than 750 pt and centred in
  the safe area (centred on the page, a vertical bar's inset on one side
  took the same width off the other), on a ground that reaches past the
  page's foot, and the list's bottom
  inset follows it. Its actions reach `ChatController` through
  `ComposerView.Delegate`; Send shows the message at once, a local row
  under the draft's UUID, and empties the composer; the host's `prompt`,
  `queued` or `pendingQueue` receipt with that id takes the row's place.
  Pending messages live in one compact, scrollable, height-capped panel
  below the todo list and above the input, never in the transcript until
  taken. Its rows show text and attachment names, reorder handles and
  Send Now, Edit and Delete actions. An editor holds its message before
  opening and keeps the sheet open on a failed save. Snapshot receipts
  retain attachment metadata for the same file cache as normal prompts.
  `SessionReplay` counts old snapshots so the first new one ends replay
  even when recovery, editing or deleting produces no new prompt.
  Until acceptance the message is kept on disk (`ChatRecord.sending`),
  and a launch puts one never echoed back in the draft. A failed send
  removes the row and puts the draft back in an empty composer. Only one submission is accepted

  under the draft's UUID, and empties the composer; the host's `prompt` or
  `queued` event with that id takes the row's place. Until then the message
  is kept on disk (`ChatRecord.sending`), and a launch puts one never echoed
  back in the draft. A failed send removes the row and puts the draft back
  in an empty composer. A message on its way and a turn running are one
  state (owner, 2026-11-14: sent offline, a message sat alone until the
  host answered or gave up): the first message sent to a conversation at
  rest has its turn's running summary, "Thinking…", under it from the tap,
  under the id the echo's takes, and the conversation works from then —
  its spinner in the sidebar, the widgets, and Stop, which takes a message
  whose send has not answered back into the composer (Live chat and
  project UI). A send that fails for a reason the agent named is a passing
  line, "Message Not Sent" over the reason (`SPIndicator`, spoken too);
  any other keeps its words in the alert. Only one submission is accepted
  at a time; switching conversations invalidates its completion so a late
  reply cannot touch the incoming draft. More uses FlowDown's inline
  ControlPanel and GiantButton layout, with its camera, photo, file and web
  artwork; it closes on editing, send and conversation changes. The panel's
  published state alone drives the plus/close icon. Items dropped on the
  composer's card (FlowDown's drop, tinted while a drag is over it) are
  read as a pick from Files is, an image as a photo; a folder, a drag from
  Apelin itself or a drop while a request covers the input is refused
  (`ComposerDropPolicy`). Attachments use its
  horizontal preview layout, removal and Quick Look; camera, Photos and
  Files use system pickers, and web text uses FlowDown's ScrubberKit at its
  pinned revision. The address is read as it is typed (`WebAddress`, tested in `Tests/ChatTranscript`): without a scheme it is https, since the field's placeholder was `https://`, which read as if the scheme were there already, and every address typed without one was refused as invalid (#61; the placeholder is `example.com` now); another scheme, a name and password, white space, or a single word with no scheme is no address, and the notice that says so asks again with what was typed. Live assistant text uses `MarkdownStreamView` with a stable message identity and immediate first fill, so only streaming additions fade in. Each turn is followed while a reader can keep up (`TurnFollowing`): from its user message (a local row just sent, a message a run took, or one another conversation sent) the list follows new output to the end of the turn while the reply streams at no more than 50 tokens a second. The pace is the reply's estimated tokens (`TokenEstimate`: about four ASCII characters to a token, a token to each other character, so Chinese and English both count sensibly) over the time since its first text, judged once a second of it has passed; the first update marks the start and does not count, so neither the first coalesced chunk nor a backlog reads as speed. Faster than that, the turn is followed only until its message reaches the top of the visible area, under the bar's blur, at most a page; the list then holds still while the reply grows below and the downward chevron above the composer shows (Liquid Glass on iOS 26, the system material's blur before it). The chevron scrolls to the latest content once and does not follow again; a drag ends following for the turn, and reaching the bottom does not bring it back: only the next turn does. A message a running turn will take later is shown once on Send and starts no turn until it is taken. The chat header uses a 1 pt private `variableBlur` CAFilter with an alpha-gradient mask on an owned `CABackdropLayer`, following VariableBlur; the old transcript opacity mask and the system top scroll-edge effect are removed. Drafts persist their attachment bytes; submitted and received files are stored in the chat workspace. User attachments sit above the bubble with the same trailing edge. Image previews, PDF first pages and supported Quick Look thumbnails use the same album layout as assistant images; text and other files use document cards with a filename and up to three lines of text, preserving single line breaks and collapsing consecutive blank lines in at most eight passes over the 220-character preview. Each card is capped at the smallest of its natural content width, its user bubble’s width and 350 pt; size labels are omitted. All user attachment previews stay within the maximum user-bubble width. Each image album and document card is at most 30% of the window height; album fitting preserves tile proportions. An album is also no larger than its images (owner, 2026-10-30, issue #20; `MessageImageLayout.frames(aspectRatios:naturalSizes:…)`): shrunk until the image it enlarges least is drawn at its own size, one of its pixels (the original's, read by ImageIO, not the thumbnail's) to each of the screen's (`displayScale`), but no tile under 32 pt on its shorter side, and never larger than those limits, so an icon stays small and sharp while a photo or a screenshot fills the limits as before; an image of unknown size (a PDF page, a Quick Look thumbnail) keeps its album as large as the limits, and a small album's corners round as an icon's. Card borders use the user bubble’s background tint. Attachment changes cross-fade, while ordinary reconfiguration does not. Presentation thumbnails are bounded and cached separately from the original attachment, which remains unchanged for sending, persistence and Quick Look. Ordinary blocks share a 16 pt gap. Unordered, ordered and task-list items use MarkdownView’s independent list spacing with no extra item gap, retaining the renderer’s 4 pt wrapped-line spacing; the transcript normalizer preserves this instead of replacing it with 16 pt. An empty body adds neither height nor spacing. Imports are bound to a chat and draft ID, so a late result cannot
  land in a newly cleared draft. The model control is below the input
  (owner, 2026-11-12: 0.4.4 alone had it above, from PR #40, and the owner
  had it put back; it stays below), the import panel it gives way to in
  its place, with
  the exact FlowDown BlockButton geometry and original editor SVGs, with
  reasoning choices from kwwk's supported-thinking-level metadata; High is
  selected by default when supported. The UI offers only supported Low,
  High and Max levels, never Off. Unknown
  custom models do not get guessed levels. Beside it, Speed (a bolt) offers
  Standard and the faster tiers kwwk's catalog lists for the model
  (`AgentAccount.serviceTiers`: Codex's `priority`, shown as Fast, and
  `ultrafast`); a model that lists none shows no Speed, and Standard sends
  no tier. kwwk also drops a Codex tier the model does not list. Each
  control keeps its own `UserDefaults` value, shared by every conversation
  and restored on launch, and a change notifies every open composer:
  `ComposerModelSelection.current` the provider and model with the
  catalog's last supported-level and tier snapshot; `ComposerModelPreferences`
  the reader's effort and Speed (owner, 2026-10-24: Ultrafast must not
  vanish on its own), written only by the reader's pick. The catalog decides
  what is sent — the saved effort where the model offers it, else High, else
  its strongest; the saved tier where offered, else Standard — never what
  is saved, so a model that lacks a pick, or a catalog that briefly lists
  nothing, leaves it for the next model that offers it. A signed-in account
  whose sign-in did not read this time keeps its model rather than losing
  it to another account's. Return and long-paste preferences
  (`ComposerBehavior`) are also global `UserDefaults` values. Beginning to
  type takes the catalog's levels and tiers for the saved model again.
  Model, effort, Speed and Stop blocks fade and reposition on the composer's spring, including
  when the import panel hides or restores the row; Reduce Motion applies
  changes immediately. `AgentOpenRequest.reasoningEffort` and
  `serviceTier` reach the worker's session configuration. Since 2026-11-02
  so do `AgentOpenRequest.modelParameters` and `AgentPromptRequest`'s
  (`AgentModelParameters`: the context window and the output cap), which
  Settings ▸ Model Providers ▸ Model Parameters keeps per model
  (`ModelParameters`, app side): the worker lays them over kwwk's own
  record before the session reads compaction and the request budget from
  it, so the figure the user set is the one the agent compacts by. The
  model row is on the input's own ground, not below the box
  (`ComposerView.layoutSubviews`), with the context ring at its end.
  The stop control's icon, text and border are red. It takes a live output
  cancellation callback and stays hidden without one. Settings stores a global `AgentPermissions.mode`,
  default relaxed, one of Strict / Relaxed / Full (严格 / 宽松 / 完全), with a
  confirmation when changing into Relaxed from Strict, and, for Full, a
  confirmation that root runs without asking followed by `DeviceOwnerCheck`
  (Face ID, Touch ID or the passcode; a device with no passcode passes);
  leaving Full asks nothing. Under the modes, on the same page, a switch
  keeps `AgentPermissions.asksBeforeScreen`, Ask Before Using the Screen,
  default on (owner, 2026-10-30), its footer saying it covers opening apps
  and links and reading and acting on the screen, by the screen tools or
  icli, in every mode; it rides on every `agentOpen` and `agentPrompt` as
  the mode does. The composer's approval card
  (`ApprovalCardText`) says, under its title, the reason the agent gave the
  call (from its `toolCall`), why the gate asks, a changed description's
  diff, then the arguments by name through the same `ToolCallDetail` the
  trace sheet uses — a shell_run's argv as its command line
  (`CommandLineText`: plain words as they are, the rest single-quoted, a
  character that does not show escaped in `$'…'`, so two argvs never read
  the same). Display only: the approval stays bound to `detail.command` or
  `detail.rootCommand` and `workingDirectory`, and the command and directory
  the card shows are those, never the call's own arguments where they
  differ. It marks a root
  request with a red *Runs as root* line, which stands for the gate's
  sentence and the `root` argument, both left out (VoiceOver reads it; the row's
  accessibility value is "Root Approval Required"), and Approve on it runs
  `DeviceOwnerCheck` before `agentApprove` carries `ownerVerified`; on a
  failed or cancelled check nothing is sent and the request stays pending
  (an `SPIndicator` says so). Deny never checks.
  The runtime reads that mode when opening a session, and reads the global model, effort and tier on each send (changes apply between runs). The transport's explicit approval mode and host safeguards remain authoritative. A single summary groups consecutive thinking and tool steps, with body-size labels at 50% label
  colour; an unfinished thought shimmers unless Reduce Motion is on, a
  finished one names seconds and tool count. Tapping opens a live-updating trace form sheet (`TraceController`; owner, 2026-10-28), the system's inset grouped list with one row per step in order — thought, call, approval —, no icons: a `subtitleCell` titled by the step's kind ("Thoughts", the call's title as the transcript names it, the approval's operation) over one line of its detail (`TraceStep`, tested in `Tests/ChatTranscript`: a thought's start with its white space folded; a call's reason, else its command line, file or pattern, else its result; an approval's decision), each cut to one line, and a disclosure indicator on a step that has more. VoiceOver reads the two lines; nothing labels them again. The row pushes the step's page (`TraceStepController`): a thought's text, a call's arguments and output, or what an approval asked, as plain, selectable body text (Litext's `TextLabelView`, never Markdown) that VoiceOver reads as one element. As the run goes on, steps are added and rows reconfigured in place, a step that did not change is not read again, and an open page takes its step as it grows, where the reader left it; its selection goes only when its step changes. A call's arguments arrive as one line of JSON, so they are decoded for the page (`ToolCallDetail`, tested in `Tests/ChatTranscript`): each argument's name on a line of its own, set smaller in the secondary colour, its value under it — a string as itself, line breaks and quotes and all, so a written file reads as the file, anything else as compact JSON —, the reason first unless it only repeats the title, then the short values, then the long ones, by name within each, and last the result under "Result". Arguments that are not a JSON object show as they came. `TraceBody` builds the text and measures it once per text, text size and width, for `height(for:)` and the layout alike, so a long file is decoded and laid out once, never cut short. Main transcript headers have no icons either, except the count on the turn's latest summary: at the trailing end of its title line, the output tokens the run has received (`received`; `ReceivedTokensView`), grouped as the locale groups them, its digits one width, then a plain `arrow.down` drawn at the figure's font — "653 ↓" at the row's right edge (owner, 2026-10-25) —, both at the title's 50% label colour; right to left the arrow is at the left edge and the figure on its right. The title's first line fades out over 20 pt before it (a mask on the title's own container, the shimmer staying the title's mask), so a long title runs under the count instead of into it. The figure climbs rather than jumps (`TokenClimb`, tested in `Tests/TokenClimb`): straight from what it shows to each new count, arriving five seconds after the count came while the summary runs, and half a second once the reply after it has begun — the transcript keeps the count on the summary above the reply the run is writing (`ChatMessage.receivedSettles`) until the run ends —; it is drawn again at most ten times a second with Litext's numeric roll, starts from nothing when it appears on the same summary, and on another summary, off screen or under Reduce Motion is there at once. It fades in and out with the summary's run, and is the title's `accessibilityValue` ("1,234 tokens received", the count it is climbing to), the view itself hidden from VoiceOver. A session from before the count shows none. Under a running summary, the line of its newest call (Live chat and project UI ▸ `ToolCallBannerView`). Only provider-supplied reasoning
  belongs in those entries. `ChatMarkdownView` uses a 16 pt block gap shared with the gap between cells,
  removes extra heading top space and the trailing empty paragraph so gaps
  match between cells. Pending approvals use `ComposerApprovalSection`
  in place of the input, sharing its rounded background. The draft and
  attachments are preserved while the editor, import controls and model,
  effort and Stop row are hidden. Approval always stacks its content above
  the full-width action row, with equal-width Deny then Approve buttons.
  Both actions have tinted fills; only Approve has a border and semibold
  text. Opening and closing, one card morphs between the input's height
  and the section's on the composer's spring: the section is laid out
  before it is revealed and cut off at the card's edge, never collapsed to
  nothing, the bands it covers keep their own heights while they fade, and
  the model row's blocks keep theirs, so nothing inside is squeezed; the
  section keeps its text through its fade-out, and a request replacing
  another cross-fades its text. Approvals appear only in the trace, as a row naming the operation over its decision. The next pending request replaces the section; it collapses
  after the last decision. Test conversations are temporary fixtures created and
  removed by the test driver; no preview-only approval or Stop handlers ship. `updateMessages`
  follows a turn's output to its end, or for at most a page when it streams
  faster than 50 tokens a second, and never after a drag; a
  keyboard or composer height change keeps a reader at the latest message
  there and leaves any other where it was. A reader at the latest message when the page changes width (the
  sidebar opening or closing) is kept there while the rows wrap again and
  are measured, until a drag. A reader anywhere else is put back on the
  line they were reading (owner, 2026-10-30; `readingPlace`): the row the
  line under the bar crosses and how far into it, taken before the list
  takes the new width and set again once that row is measured at it, so a
  long reply that wraps taller or shorter around the reader does not carry
  the text they were on off the screen; a drag or another conversation
  forgets it. The message list is explicitly registered as the
  navigation bar's top content scroll view. `ChatTopBlurView` owns the masked
  backdrop and a matching page-color frost behind the status bar and navigation
  controls: radius 1 pt, linear alpha mask, linear page-color frost from 1.0
  to 0, and height equal to the top safe area plus 20 pt. The system top edge
  effect is hidden on iOS 26. Chat Background (owner, 2026-11-22): the chat draws
  on a `ChatBackgroundView` behind the transparent message list and composer —
  none (the app's own background), one of seven papers drawn entirely in code
  (`PaperBackgroundView`, `ChatBackground.Paper`), or the reader's own picture
  from PHPicker. The choice lives in `UserDefaults` (`ChatBackground.current`),
  a picture is scaled to 3000 px and stored as `Background/chat.jpg` in
  `DataFolder.app` so it outlives the picker's temporary file, and a picture is
  drawn at `ChatBackground.opacity` (100%–25%) while a paper is opaque. Each
  paper has its own light and dark colours (the conversation's text is white in
  the dark), a three-stop ground lit from the top left, a radial edge, a fixed
  one-pixel fibre tile, and three of them add ruled lines, a grid or dots. The
  top blur's frost fades into the paper's own base colour instead of the app's
  background. Settings ▸ Preferences ▸ Chat Background is `ChatBackgroundController`;
  changing it posts `ChatBackground.changed`, which `ChatController` observes
  to reload the paper, picture and frost. Image albums use
  the user bubble's accent gradient with a 1 pt inset and concentric continuous
  corners; that inset is included in their width and height limits. Transcript
  rows do not clip selection handles. Text selections retain the system menu;
  a system response with only Copy/Select All receives Look Up, Share and,
  from iOS 17.4, the public translation presentation.
- **The sibling wheels** (owner, 2026-10-17): the app target, and only it,
  links the toolkit Irisin, Fila, Xrash and iGhostVT share, with Irisin's
  pins and requirement shapes (`upToNextMajor`), all static, so that code
  ported from them compiles as it is. One reason each:
  *SPIndicator* 1.6.5 is the floating one-line confirmation ("Copied",
  "Deleted") every sibling shows; UIKit has none, and one by hand is a
  window, a queue and haptics. *AlertController* 3.0.0 is the siblings'
  alert, with input fields and progress, which `UIAlertController` cannot
  host; it runs `String(localized:)` on every title and message, so pass
  it catalogue keys, never already-localized text. *Then* 3.0.0 is the
  `.then {}` the siblings' view code is written in. *SnapKit* 6.0.0 is
  their Auto Layout DSL; `remakeConstraints` and `updateConstraints` keep
  each view's constraints in one place where anchors would leave them to
  be tracked by hand. *SwifterSwift* 8.0.0 (the `SwifterSwift` product,
  the only one) was asked for by the owner; never add an app extension
  with a name it already has, or the call becomes ambiguous. *Dog* 0.1.2
  is the siblings' persistent journal: the live log keeps no history on
  iOS, so a file is the only record of an earlier launch a user can send.
  Not taken: SDWebImage and ScribbleLetterView, which nothing needs yet,
  and GlyphixTextFx (owner, 2026-10-17): Litext's animated text covers
  the same `numericText`-style transition.
  **Dog's journal** is `~/Documents/wiki.qaq.apelin/Journal/Dog_<date>_<id>.log`:
  `AppJournal.start()` calls `Dog.shared.initialization(writableDir:
  DataFolder.app.root)` once, early in `didFinishLaunching`, after making
  `Journal/` with `makeLevels` (so a missing data folder is an NSLog line,
  never a folder Dog makes), and writes a launch header, its paths through
  `AppJournal.redaction` (`~`, `<install root>`). `DataFolder.app`,
  not `DataFolder(home: NSHomeDirectory())`: on roothide `NSHomeDirectory()`
  is the system's `/var/mobile`, not the bootstrap's, and on rootless the
  app's data container. Never call it with no argument: its default is
  `.documentDirectory`, the app's own home's (mobile's shared `~/Documents`
  on roothide, the data container's on rootless), and the journal would
  land in its `Journal`. Dog keeps 128 files by default and mirrors every
  line to the unified log under its own subsystem, `com.lakr233.dog`. It
  is the app's alone: apelind and the workers never link it and keep their
  own logging, and no task, scope or operation reads the journal.
  Settings ▸ About ▸ Logs (`Apelin/Interface/Settings/Logs/`) reads it
  back: every launch Dog keeps (`JournalFiles`, tested by
  `Tests/Journal`), this one first, each opening Irisin's log page
  (`LogViewerController`: level and category filters, Errors Only, a search
  field over each entry's text — a call ID finds its call —, Share as
  a `.log` file, row Copy; the running launch is followed and can be
  Cleared from view); an earlier launch's file can be deleted. Under it,
  Chats lists the agent's journal of each conversation (Agent sessions ▸
  the diagnostic journal; owner, issue #27), written last first, named by
  the conversation the runtime has for its session (else by when it was
  last written), read with its rotated file first and deleted with it.
  The app's journal itself has one line, category `Conversation`, for each
  problem it sees arrive in a conversation (`ConversationJournal`): an
  `error` event, a `compactionFinished` that failed, a Compact… that could
  not be asked for, with the session, redacted (`LogRedaction`); a
  reopened session's replay, which `ChatRecord.take` reads past, adds
  none. The parser is `JournalLines`, Foundation only, which
  `Tests/Journal` feeds what apelin-agent's `DiagnosticJournal` writes.
- **Release notes** live in `Documents/Releases/<version>.md`, written before
  the tag.
- **Before every push, tag or release**, an agent reads the diff, the staged
  payload tree and `strings` of the built binaries for credentials, private
  keys, home or scratch paths, device identifiers, hostnames and addresses.
  Nothing goes out until it comes back clean. No device hostname, serial, UDID
  or LAN address goes into docs, commit messages or release bodies.

### Projects and builds (apelin-build, 2026-10-17)

- **Documents** (`ApelinProject`) go through `StrictJSON` (UTF-8, no BOM,
  no duplicate member, integers only within ±(2^53−1)), then the schemas
  themselves, embedded by `Packages/ApelinKit/Scripts/embed-schemas.py` and
  held to `Documents/Schemas/*.schema.json` by a test, then the rules beyond
  them — `Documents/Schemas/Tools/apelin_schema.py` ported message for
  message. Canonical JSON and both approval digests are byte-identical to
  it: the fixtures, the edit table, and every shipped template instantiated
  by both and compared file by file are in `ApelinProjectTests`.
- **The written form** (owner, 2026-10-31, issue #30; `ProjectManifestFormat`,
  the reference's `manifest_text`, Documents/Schemas/README.md ▸ Written
  form): every writer of `apelin-project.json` writes it as
  `json.dumps(document, ensure_ascii=False, indent=2)` and one `\n` —
  two spaces a level, one member or element a line, members in their
  written order, `{}`/`[]` inline, only the escapes JSON needs — so it
  reads on GitHub and in a diff: `projectCreate` (the generated manifest,
  and the empty workspace's), the rename, the transfer import and
  apelin_project_set_environment. Only the text changes: the document read
  back is the one the file held, order included, so neither approval digest
  moves (the edit table's "written on one line" and "formatted from one
  line") — unless the project takes the manifest as a file of its build or
  package, whose bytes the packaging digest covers; a file the strict
  reader refuses is left as it is, and one already in the form is the same
  bytes. Every build puts the manifest into the form before its first step
  (after the check of a described project, before a workspace's script),
  says so in one line of its log, and writes nothing when it already is,
  when the check digested it as a file (`checkedFiles`), or past 1 MB, the
  most the other readers take: through the opened project folder, which
  must itself be no link, never through a link, opened non-blocking until
  it is known to be a regular file, mode and owner kept, only while it is
  still the file read (`ProjectManifestFile`, the rename's writer). The one-line files came
  from the rename, which wrote the whole manifest compact
  (`JSONDocument.description`), and from the empty workspace, written
  compact and sorted by `JSONCoding`. `Fixtures/manifest-format.json`
  holds both implementations to it. The template files are not JSON before
  substitution and keep their layout; the file tools write what the model
  writes, and the next build tidies it.
- **Extensions** are scanned from `<install root>/usr/share/apelin/development/`
  on every `extensionList`; each is checked alone and a bad one, or both of
  a duplicate id, is listed with its problems and never offered.
- **projectCreate** stages beside `Projects/<name>/` (`.<name>.creating-…`)
  and moves in with `renamex_np(RENAME_EXCL)`. Apelin supplies `projectName`,
  `projectID` and the `template*` values; `bundleID` and `packageID` default
  to `local.apelin.<name as a slug>`, an `identifier` parameter named
  `productName` to the name's words joined and capitalised (`I3 Chain Tweak`
  → `I3ChainTweak`, so two projects never install the same file),
  `deploymentTarget` to 16.0 (a request may name 15.0 or later: The
  deployment target, below),
  `architectures` to the manifest's, toolchain and SDK to the registry's
  defaults. The answer carries `descriptionDigests` {build, packaging},
  which the session host's approval ledger records as the template baseline
  for that project ID, and `baseline` (`ProjectBaseline`: the same digests
  with both descriptions' canonical JSON and the template, for a diff);
  nothing in the project folder holds either. `projectCheck` answers
  `descriptionDigests` of the project as it is now, absent when a
  description cannot be computed. With `purpose: distribution` (and an
  optional `bootstrap`) it adds `distribution.*` warnings (`DistributionCheck`
  in ApelinBuild: template placeholders, the template's first version, a
  `local.apelin.` identifier, an app without an icon, a version already
  packaged for the target), never an error; the distribution page and the
  agent's `apelin_project_check_distribution` tool read them (`Documents/Distribution.md`).
  Its answer carries the `environment` binding it checked; with
  `environment` {toolchainID?, sdkID?} in the request it checks the
  project as if bound to those registered components instead — digests
  the registry's, an unregistered one `notFound`, nothing written; a
  project file that does not read answers its own check, with no
  binding — which
  is how the agent's apelin_project_set_environment is judged before it writes
  (`ProjectCheck.binding`, `run(projectID:environment:)`).
- **The deployment target** (issue #71, 2026-11-22) is the oldest iOS a
  project's package runs on, never Apelin's own: the app stays at
  `IPHONEOS_DEPLOYMENT_TARGET` (16.0), while a project may name 15.0 or
  later — the schema's `iosVersion`, the reference's and
  `TemplateParameters`' `deploymentTarget` type, held to each other by the
  fixtures (`valid/tweak-oldest-ios.json`, `invalid/deployment-below-floor.json`)
  and `testTheDeploymentTargetGoesDownTo15`.
  15.0 because nothing older has a rootless or roothide bootstrap: iOS 15's
  sealed system volume is why the layout exists, Dopamine, Dopamine-roothide,
  roothide's Bootstrap (`firmware (>= 15.0)`), palera1n (which refuses
  below 15.0), XinaA15 and Fugu15 all start there, and Procursus has no
  rootless suite before 1800. The packager writes it as `firmware (>= …)`,
  the build as `-mios-version-min`, Swift's `-target` and an app's or
  bundle's `MinimumOSVersion`. A new project keeps 16.0, so no template's
  baseline digests move, and an existing project file stays valid with its
  digests. Every reviewed release builds C and Objective-C there: on the
  Mac, CLT 14.2, 15.0, 15.3, 16.4, 27.0 and 27.2's own clang and ld, with
  apelin-build's flags (`-Werror=unguarded-availability-new` included)
  against an SDK each reads, linked the tweak template's source and a C
  executable at 15.0 for arm64 and arm64e without a warning, stamped
  `LC_BUILD_VERSION` minos 15.0, with the chained fixups and pointer-auth
  ABI they write at 16.0 (`Documents/Research/2026-10-17-Toolchain-Retarget.md`
  ▸ iOS 15 products); `MacPipelineTests.testCFamilyTemplatesBuildForTheOldestIOS`
  builds every C and Objective-C template at 15.0 through apelin-build for
  both bootstraps, with Xcode's tools or, given `APELIN_TEST_TOOLCHAIN` and
  `APELIN_TEST_SDK`, a release's own, which passed for all six. Swift
  stays at 16.0 (`ProjectCheck.swiftDeploymentTarget`): below it the Swift frontend
  force-loads `swiftCompatibility56` (every frontend from CLT 15.0 to 27.2
  names it), which only Xcode carries for iOS, and the retargeted tree's
  `usr/lib/swift/iphoneos` is empty, so the link fails
  (`__swift_FORCE_LOAD_$_swiftCompatibility56`, CLT 27.0's swiftc on the
  Mac); 14.2's Swift 5.7.2 names no such library, but no Swift product of
  it has run on iOS 15, so one floor holds for all. `projectCheck` says so as
  `project.swift.deploymentTarget`, an error on `/deploymentTarget`, not an
  `environment.*` one: no toolchain or SDK switch helps, so
  apelin_project_set_environment does not refuse a switch over it.
  Apelin itself does not run on iOS 15: a package for iOS 15 is built on a
  device running 16.0 or later and installed on the older device with its
  own package manager, which nothing has done yet (Device-Validation ▸
  Still to run).
- **The environment** apelin-build reads through `EnvironmentRegistry`
  (`ApelinProject/Environment`); on the device that is `EnvironmentStores`,
  apelin-environment's own files read as they are — `Environment/Toolchains/registry.json`
  and `SDKs/.registry/<id>.json` — without linking ApelinEnvironment. A
  toolchain's binding digest is `sha256:` + its `contentDigest`, an SDK's
  `sha256:` + its tree `digest`; a component counts only if its self-check
  passed; tools are `<path>/usr/bin/<tool>` (or the CLT's
  `Library/Developer/CommandLineTools/usr/bin`). A project builds only
  against the toolchain and SDK whose ID *and* digest it is bound to.
  A record's `path` names the bootstrap root it was registered under,
  which roothide renames on a reboot (issue #34), so every reader of the
  records — `ToolchainRegistry.load`, `SDKStore.list`, `EnvironmentStores`,
  `RegisteredEnvironment.read` — takes it through ApelinCore's
  `BootstrapRootPath.rebased` onto a path of its own under the current
  root first; rootless paths are left as they are.
- **A build** (`ApelinBuild`) has one ID: the host's task ID, which is
  `APELIN_BUILD_ID`, the artifact ID and what `confirmLoaded` takes. Its
  layout comes from the assignment — mobile's home inside the install root
  is roothide, otherwise rootless — and it builds only that one. Outputs live
  in `~/Documents/wiki.qaq.apelin/Builds/<projectID>/<buildID>/` (objects,
  slices, products, dSYMs, `build.log`, the deb), never in the project. Tools
  are the registered toolchain's `usr/bin/<tool>`, posix_spawn'd by argv,
  stdin `/dev/null`, `POSIX_SPAWN_CLOEXEC_DEFAULT`, a process group each
  (cancel kills the group). clang gets `-isysroot <SDK>` and an explicit
  `-target <arch>-apple-ios<deploymentTarget>` (the retargeted driver must not
  infer macOS), `-O`, `-g`, `-Wall -Wextra`,
  `-Werror=unguarded-availability-new`, `-fvisibility=hidden`,
  `-ffile-prefix-map=<project>=.` and the `APELIN_*` defines, run in the
  project folder with relative sources. `ProductSourcePlan` classifies each
  expanded source, not the manifest's primary `language`: `.c`, `.m`,
  `.cc`/`.cpp`/`.cxx`/`.C`, `.mm`, and `.swift` may share one product.
  Swift compiles first; native sources compile one by one with explicit
  `-x`, ARC only for Objective-C/Objective-C++, and `cxxStandard` plus
  configuration `cxxFlags` only for C++/Objective-C++. Native objects retain
  their relative directories so similarly named sources never overwrite
  each other. A product with Swift sources or linked `swiftModules` links
  through swiftc; otherwise clang; C++ sources add libc++ automatically.
  Both linkers receive library/framework search paths and weak frameworks.
  A product's `bridgingHeader` imports C/Objective-C declarations into
  Swift, with header search paths and the Clang defines; its path, not its
  source bytes, is in the approval digest. In a mixed Swift/Objective-C
  product, native sources may import `<ProductName-Swift.h>`, emitted into
  a per-product/per-architecture directory. A mixed executable without
  `main.swift` parses Swift as a library (native main or Swift `@main`);
  pure Swift executables retain their previous top-level behavior.
  Direct Swift/C++ interop is opt-in with `cxxInterop: true` on a product
  or a vendored Swift module. A project's `module.modulemap` and C++ headers
  live under its `headerSearchPaths`; Swift imports that Clang module and
  uses the compiler-supported C++ types directly, without a C ABI wrapper.
  `CXXInteropSettings` propagates interop, header search paths and explicit
  standards through Swift module dependencies. An explicit `false` that
  conflicts with an enabled dependency, conflicting standards and C++11 in
  interop mode are errors; the default standard is C++17. CLT 15 / Swift 5.9
  or newer and the module compiler's CPU features are required.
  Swift gets `-cxx-interoperability-mode=default`, the resolved C++ standard,
  the native defines, and `cFlags`/`cxxFlags` through `-Xcc`. Native C++ gets
  the same standard and inherited header paths. Interop links libc++ even
  for header-only C++ or C++ used only by a Swift module. Plain Swift modules
  keep their previous configuration. Header and module-map contents are
  source edits, never hashed into approval descriptions.
  The importer's macro set is part of clang's module-cache key, so it never
  sees the identity strings — `APELIN_BUILD_ID`, `APELIN_PACKAGE_ID`,
  `APELIN_VERSION`: one extra `-D` on device rebuilt every imported
  standard-library module (a warm import of `<vector>` and `<string>` took
  4 s, the same import with one more `-D` took 183 s). Native compilation
  still gets them, and `APELIN_BOOTSTRAP_*`/`APELIN_CONFIGURATION_*` stay in
  the importer because a header may select declarations by them — so the
  standard library is compiled once per bootstrap and configuration, and a
  project's own defines fork it too. The cache lives in
  `Builds/.swift-module-cache/<toolchain>-<sdk>`, shared by every build, and
  the first build that imports the standard library is slow — 222 s measured
  for `<vector>`/`<string>`, then 4 s — so it is kept, never cleaned with the
  build.
  A product may not have both a `bridgingHeader` and C++ interop, and the
  build refuses one that does: with the importer on, Swift never reads the
  bridging header, so every declaration in it disappears with no diagnostic
  (measured on CLT 15.3 / Swift 5.10, with and without `-Xcc -std`). C
  declarations belong in a module of a `module.modulemap` under
  `headerSearchPaths`, imported beside the C++ one, and that module carries
  `[extern_c]` (or the header its own `extern "C"` guards): the importer
  reads the header as C++ there, and without it the C functions are exported
  C++-mangled and fail only at link, silently. That combination was
  run on both architectures.
  `python3 Scripts/test-mixed-build-device.py` compiles the actual pipeline
  methods in a small signed harness and runs eleven cases for arm64 and
  arm64e on device, including direct C++ construction/member calls,
  header-only heap allocation, a C module beside a C++ module, and
  transitive Swift modules, plus the refusal above; its outputs
  stay in `.build/mixed-device`. It checks
  compile/link/runtime only, not host integration, packaging or installation.
  XCTest and the full `make check` remain CI's job on this device without
  make/Xcode. Signing is `ApelinCodeSign`, no ldid:
  byte for byte what `ldid -Hsha256 -S[entitlements]` writes. It is the one
  signer: the toolchain retarget (`Packages/ApelinToolchain`,
  `MachOImage.signed`) lays out its own slice but builds the blobs with the
  same `LdidStyleSignature` and `LdidEntitlements`, which Irisin's seven
  device fixtures there hold too; never a second copy. Script steps
  run with the bootstrap's own interpreter, in the project folder, as
  mobile; Confirm reviews them through the build digest before `buildStart`.
- **A compile is reused by content, never by time** (owner, 2026-11-15;
  `BuildCache`): a build wipes its work directory, so what a compile made is
  kept beside the builds — `Builds/.build-cache/<projectID>/`
  (`BuildLayout`; beside, and not inside, `.swift-module-cache`, which the
  compiler writes and this cache never reads). A unit — one Swift module per
  architecture, a product's own Swift compile, one C-family file — is
  compiled again only when its key changes: the toolchain and SDK digests,
  `-target`, `optimization`, `debugInfo`, the flags and defines that compile
  passes, every source's SHA-256, every regular file under the declared
  `headerSearchPaths` and the `bridgingHeader`, and the keys of the modules
  it imports. 产品自身的 Swift 编译也将其源文件的相对路径和内容 SHA-256 纳入缓存键，
  避免编辑后复用旧目标文件。
  Never a modification time, never `APELIN_BUILD_ID` for Swift
  (it is not passed to it; a C-family object's key carries the whole define
  list, the build ID among it, so those compile every build — a documented
  macro, not a bug), never the work directory or a path under the project or
  the install root, which the key spells relative, so a renamed jbroot keeps
  what the last boot compiled. Every byte restored is checked against its
  digest; an entry that does not verify is compiled again and replaced, and
  a cache that cannot be written never fails a build. Entries are written in
  a temporary directory and renamed into place, two are kept per unit and
  1 GiB in all, least recently used first, and a project's cache is removed
  with the project (`ProjectDeletion`). Link, `lipo`, `bundle-resources`,
  `dsym`, `strip`, `sign` and packaging still run on every build: the linked
  image carries a new `LC_UUID`. The log gives each unit's time or says it
  was reused, and ends `compile cache: N unit(s) reused, M compiled`; bump
  `BuildCache.version` when a key or an entry changes shape.
- **A build keeps its own folder only while it is worth reading** (owner,
  2026-11-15; `BuildCleanup`): each build leaves
  `Builds/<projectID>/<buildID>/` — module objects, linked slices, the `.app`,
  its dSYM, the package, about 94 MB for a Swift app — and sixty-five of them
  were six gigabytes, the app's largest tenant. Nothing reads an old one (a
  build wipes its own work directory; the compiled code it reuses lives in
  `Builds/.build-cache/`), so before a build starts the project's older
  folders go: the newest two stay — the package most likely installed and the
  dSYM a crash of that installed build is read with — and a folder written in
  the last hour stays too, since another worker's build may still be writing
  it. One log line says how many went and how much they held. A release is
  published when it is made: after two more builds its package is gone.
  Artifact records are left alone, and the Distribute page lists only the
  packages whose file still exists.
- **Its task events**: `stage {stage, product?}`, `log {line}`, `diagnostic`
  (a `ProjectDiagnostic`; clang and ld lines parsed to file, line, column,
  severity), `artifact` (a `BuildArtifact` with `path` — the deb, inside
  `~/Documents/wiki.qaq.apelin/Builds/` —, `projectID` and
  `packagingDigest`, which the host's ArtifactRegistry records), and a final `state` that, on
  success, also carries `artifactID`, `digest`, `buildID`, `packageID`,
  `version` and `bootstrap`.
- **The artifact** is registered at `~/Documents/wiki.qaq.apelin/Builds/artifacts/<artifactID>.json`
  (`ArtifactRecord`): the deb's path and `sha256:` digest, both description
  digests as built, the products with their digests and UUIDs, the dSYMs,
  the regular files and links the deb installs as dpkg lists them
  (`packageFiles`, fewest components first, at most 256), read back from
  the deb by both builds,
  and `loadCheck` (`BuildLoadCheck`: marker `ApelinLoaded <buildID>`,
  subsystem the package ID, the dylib and its filter plist — `<dylib name>.plist`
  beside it — logically and under this install root, the filter). The file
  is mobile's: `installPackage{artifactID, digest}` copies the deb to the
  host's private staging and refuses it unless the copy's digest is the one
  asked for.
- **The deb** is written by `DebPackageWriter`, never dpkg-deb: the logical
  layout through `PackageLayout`, `Depends` from `firmware (>= deployment
  target)`, `depends` and `dependsByBootstrap`, `Icon` after `Name` from
  `package.icon` (an https URL, none without it), then `Depiction` and
  `SileoDepiction` from `package.depiction` and `package.sileoDepiction`
  (owner, 2026-11-11, issue #44: https URLs of the icon's form, each
  written only when the project has it, no template's; the first is the
  web page, the second the native depiction JSON Sileo and Irisin draw,
  where a changelog tab comes from. Apelin passes the addresses on and
  hosts nothing), maintainer scripts with
  `@PREFIX@`/`@ROOTFS@` filled and `sh -n` passing, `control.tar.gz`
  (`controlCompression = .gzip`, which the host reads) and `data.tar.zst`. ApelinDebArchive brings
  `libarchive.xcframework` into apelin-build, reviewed in `Licenses/`.
- **Workspace builds** (owner, 2026-10-23: an imported repository stays
  external and keeps its own build; it is never converted to a description).
  A workspace declares one script in its manifest, `"external": {script,
  interpreter?, arguments?}` (`ExternalBuildDeclaration` in ApelinProject:
  a regular file inside the project by canonical path, `sh` by default or
  bash, zsh, python3, perl, at most 32 one-line arguments, nothing else).
  `buildStart` on a workspace runs it in apelin-build (`ExternalBuild`),
  the manifest in its written form first (The written form, above): as
  mobile in the project, the bootstrap's interpreter, stdin closed, its own
  process group, 30 minutes at most (a cancel or the timeout kills the
  group), the output the build log; with the development environment
  shell_run gets and `APELIN_BUILD_ID`, `APELIN_BOOTSTRAP`,
  `APELIN_ARCHITECTURE`, `APELIN_PREFIX`, `APELIN_CONFIGURATION`,
  `APELIN_PROJECT_ROOT` and `APELIN_PACKAGE_DIR`, a fresh folder in
  `Builds/<projectID>/<buildID>/`. Exactly one regular `.deb` there, whose
  control names a Package, a Version and the bootstrap's Architecture,
  becomes the artifact (`ArtifactRecord` with `buildSystem: external`, no
  build digest, binding or template), reported by the same `artifact` and
  `state` events, so installPackage, removal, crash lookup and
  confirmLoaded work as for any build; Apelin neither compiles, signs nor
  packages for it. Its packaging digest is cut from the package
  (`apelin.external-packaging`: the control file but `Version`, every
  other control member's digest, each data member's path, kind and mode),
  so an install asks once and again only after one of those changes.
  confirmLoaded reads a workspace build's load check from its record (one
  dylib in MobileSubstrate's folder with its filter beside it). A
  workspace's `projectCheck` answers `buildSystem: external`, no digests,
  and passes when the declaration reads. Under Confirm the host lets an
  agent's workspace build through only by spending an approval the app
  gave that session for exactly it (`detail.externalBuild` {projectID,
  configuration, bootstrap?}, `AgentExternalBuildRules`): one approval
  builds once, never for the session, since the script runs whatever the
  repository holds. ManagedPackagePolicy still refuses installing over a
  package Apelin did not install. A workspace is distributed like any
  project (owner, 2026-10-24): a release build per bootstrap, its package
  exported from the distribution page. Having no description to check
  before, the release build reads the package it wrote
  (`DistributionCheck.packageFindings`) and reports `distribution.*`
  warnings: a `local.apelin.` identifier or a package other than the other target's latest release.
  apelin_project_check_distribution counts any check error as not ready and, for a
  workspace, notes that the build checks the package. Tested by
  `ExternalBuildTests` (the declaration, the script's environment, one
  package, the failures, the timeout, the release findings, a workspace
  rewritten as a description), the agent's
  `ExternalBuildToolTests` and the session host's approval checks.
- **Tested** by `make harness`: the schema fixtures and the reference
  implementation, `ApelinCodeSign` against ldid's own output
  (`Packages/ApelinFormats/Tests/ApelinCodeSignTests/Fixtures/build.sh`), and
  the tweak template built with Xcode's tools and iPhoneOS SDK into a
  roothide and a rootless deb read back by dpkg-deb, codesign and ldid. On a
  device: `Documents/Console/scripts/i3-chain.json` (create → check → build →
  install → confirmLoaded with `trigger: respring`; delete
  `Projects/I3 Chain Tweak` before running it again).
- **Distribution repository** (owner, 2026-10-25;
  `Operations/Distribution.swift`, `ApelinEnvironment/Distribution/`,
  `Apelind/Dispatch/DistributionHandler.swift`,
  `Apelin/Interface/Settings/Git/DistributionRepository*`). The user's own
  package repository: a GitHub repository of theirs that GitHub Actions
  indexes and GitHub Pages serves as an APT source
  (`https://<owner>.github.io/<name>/`), laid out after
  owngoal-dev/owngoal-packages trimmed to committed packages
  (`DistributionTemplate`: `debs/`, `depictions/`, `index.html`,
  `CydiaIcon.png` (Apelin's icon), `sileo-featured.json` (a file name
  Irisin reads too), `scripts/update-repository.sh` indexing `debs/` with
  apt-ftparchive and drawing the home page's QR code with qrencode for the
  address `configure-pages` answers, and
  `.github/workflows/update-repository.yml` building and deploying Pages
  on every push to the repository's branch). The home page is the
  repository's card as the app draws it, centred, with Open in Irisin…
  under it; everything the template writes points to Irisin alone (owner,
  2026-10-26: no Sileo or Zebra).
  apelin-environment serves it, holding the github.com sign-in: GitHub's
  API (`GitHubAPI`: the account, its own repositories, creating one, Pages
  with `build_type: workflow`) is called with that token, and the clone
  fetches and pushes with it as any remote does. Its clone is an ordinary
  workspace project, so its conversation maintains it with the file and
  git tools (the `apelin-package-repository` skill); the link is
  `Settings/distribution.json`, read only while its project is there.
  `distributionRepositoryCreate{name, owner?}` (a task: `creating`,
  `preparing`, `pushing`, `publishing`) makes a public repository — on the
  account, or in the organization `owner` names (`POST /orgs/<owner>/repos`),
  which the app asks for first when the account has any —, the project with the
  template, its first commit and push, then Pages, and links it; once
  GitHub has the repository a failure says Link finishes the setup.
  `distributionRepositoryLink{fullName}` (`fetching` first) takes the
  project whose origin it already is, else clones it into a new workspace
  — an empty repository is set up as a new one —, adds the template files
  it lacks without overwriting any, commits and pushes those, switches or
  turns on Pages and links it. With `overwrite` (Update Repository…, after
  a warning that it replaces them) it also replaces the files the template
  maintains (`DistributionTemplate.maintained`: the home page, README,
  icon, workflow and index script) whose bytes differ, by a rename over
  each, never through a link; packages, depictions and banners are left. A Pages refusal (a private repository on a
  free plan) is a warning; the repository is set up either way.
  `distributionPublish{files, digests?, repository?}` (`fetching`,
  `preparing`, `pushing`) takes `.deb` files under the data folder's
  `Builds/` (≤ 16, each ≤ 100 MB, which GitHub caps) and needs the
  github.com sign-in, fast-forwards the clone, copies each into the task's
  staging while it is hashed — a file whose bytes are not its `digests`
  entry (`sha256:<hex>`, one per file, else `badRequest`) is `conflict` —,
  names it from that copy's control file as
  `<Package>_<Version>_<Architecture>.deb` (the epoch's colon `%3a`, as
  dpkg-name spells it; two of one name `badRequest`) and judges every name
  in `debs/` — the same bytes again are skipped, other bytes under that
  name `conflict` — before the first goes in, so a refusal publishes none;
  then commits "Publish …" and pushes, a push made even when every package
  was there, which sends a commit an earlier push failed to. A
  `repository` that is not the one linked is `conflict`. The agent's
  apelin_package_publish (Agent sessions) sends both fields.
  `distributionRepositoryList{repositories}` answers the account, the link
  and, asking GitHub, the repositories it can push to, its own and its
  organizations', with those organizations (`/user/orgs`, which the `repo`
  scope may not fill, and every organization owner the list names);
  `distributionRepositoryUnlink` forgets the link only. Its card (Repository
  Card…, `Apelin/Interface/Settings/Git/RepositoryCard/`) is a badge the
  Camera scans to add the source in Irisin: icon, title, the source address,
  a QR code of `irisin://repository/add?url=<source address>` (Irisin's
  `IrisinLink`) and `@<owner>`, every line the body size in SF Rounded,
  bold or regular at half opacity, always light. Save writes it to Photos
  (`NSPhotoLibraryAddUsageDescription`); `…` opens the source in Irisin on
  this device (nothing under the card: an iPad's form sheet has no height
  for it), chooses the icon and edits the title, kept per repository in the
  app's defaults. The app's alone, but for a publish an agent's session
  may start as `AgentPublishRules` allows (CallerPolicy); their tasks are
  not resumed. Settings ▸ Git ▸
  Publishing and the GitHub welcome page create or link one; the
  distribution page's Publish to Repository (the release packages picked
  under Packages, both targets in one commit) and the build page's
  Distribute ▸ Publish to Repository publish verified packages, and with
  none linked open Settings at its Git page instead. Tested by
  `DistributionTests` (a fake
  GitHub and bare repositories on disk: create, link with a file of the
  user's kept and a branch-built site switched, an empty repository,
  publish once and refuse a changed package, a digest that differs and
  two of one name publishing nothing, an earlier commit pushed, the
  refusals); on a device by
  `Documents/Console/scripts/distribution.json` (refusals, unlink and a
  read of the star: nothing is written to GitHub).
  *A GitHub Release* (owner, 2026-11-22, issue #77: a shared source such
  as owngoal-dev/owngoal-packages indexes each repository's newest stable
  Release and serves its `.deb` files from the release, so the device's
  own builds go there; never a workflow that builds the package again,
  which drifts from Apelin's build and keeps no dSYMs;
  `DistributionReleaseRequest` in `Operations/Distribution.swift`,
  `ApelinEnvironment/Distribution/DistributionService+Release.swift`,
  `GitHubAPI+Releases.swift`). `distributionRelease{projectID,
  repository, files, digests, tag?, commit?, notes?}` is a task
  (`fetching`, `checking`, `uploading`, `releasing`; the final `state`
  carries `result`, `DistributionReleaseResult`), not resumed, with the
  github.com sign-in. Before it is accepted: `owner/name`, the files and
  digests as `distributionPublish` takes them (one `sha256:` each, else
  `badRequest`) and each under `Builds/<the project's ID>/`, a tag that
  is `v` and a version, a full commit ID, notes of at most 16 KB holding
  nothing `FeedbackRules.privateData` finds (with this device's paths and
  name), a project that is a repository, the sign-in. Then: HEAD, which
  must be `commit` when named (`conflict`, reason `headChanged`); the
  repository (`GET /repos/<owner>/<name>`), which the account must see
  (`notFound`) and be able to push to (`denied`); its branches fetched
  from `https://github.com/<owner>/<name>`
  itself into the project's objects — no remote added, no reference, tag
  or FETCH_HEAD written (`GitRepository.branches(at:holding:)`: libgit2's
  anonymous remote and its download, without the update of tips a fetch
  ends with) —, and a commit none of them
  holds, or no commit at all, is `conflict` with reason `notPushed`;
  each package copied into the task's staging while hashed, held to its
  digest and read from its control file; one package ID at one version
  (`badRequest` naming them), its tag `v<version>`
  (`DistributionReleaseRequest.tag(forVersion:)`: letters, digits, `.`,
  `-`, `_`, since git refuses `:` and `~` and GitHub renames a release
  file with other characters), the request's `tag` when named
  (`conflict`), each file named as `distributionPublish` names it.
  Everything on GitHub is read and judged before anything changes there,
  so a refusal uploads nothing: the tag (`GET /git/ref/tags/<tag>`, an
  annotated tag followed through `/git/tags/<sha>`), which must name the
  commit or be absent — another commit is `conflict` naming both, and a
  tag is never moved; the release (`GET /releases/tags/<tag>`, which
  finds only a published one, else the drafts of that tag in `GET
  /releases`, read 100 a page, two of them `conflict`) and its files
  (`GET /releases/<id>/assets`): a file of a package's name with the same
  bytes is skipped, other bytes are `conflict`, one GitHub left part way
  (any state but `uploaded`, which GitHub says "can be safely deleted") is
  deleted and uploaded again; a file's bytes are judged by its size, then
  the `digest` GitHub gives (`sha256:<hex>`), else the file read back from
  GitHub (`Accept: application/octet-stream`; a 302 is followed without
  the sign-in). `SHA256SUMS` is `sha256sum`'s lines for every `.deb` the
  release will hold, by name; one that differs is replaced. A published
  release GitHub marks `immutable` takes no file added or changed
  (`conflict`). Then a release the tag lacks is made as a draft (`POST
  /releases` {tag_name, target_commitish: the commit, name: the tag,
  body: the notes, draft: true, prerelease: false}), the files go to the
  release's `upload_url` (uploads.github.com only, the file streamed from
  disk with its `Content-Type`; a 422 is a name already there), each
  answer held to the name, size and digest sent, and a draft is published
  (`PATCH` {draft: false, prerelease: false, tag_name, target_commitish,
  make_latest}) after the tag is read once more — GitHub publishes onto a
  tag made meanwhile whatever it names, so another commit there leaves the
  draft a draft. `make_latest` is `false` when the repository's latest
  release (`GET /releases/latest`) is a newer version by Debian's order,
  else `true`. A release that exists is filled in: its notes are written
  only when it has none (else kept, with a warning), a published
  pre-release stays one (a warning: a source that takes the newest stable
  release skips it). GitHub's refusals keep its words and say what blocks
  it (`releaseCheck`: 404 cannot see it, or a commit that changes
  `.github/workflows` and a sign-in without workflow access; 403 denied;
  422 `conflict`; 401 `authenticationRequired`). A task cut off leaves a
  draft, which the next release of that version fills in and publishes.
  The app's (the distribution page's Publish to GitHub Release under
  Packages, both targets together, and the build page's Distribute ▸
  Publish to GitHub Release), and an agent's as `AgentReleaseRules`
  allows. Tested by `DistributionReleaseTests` (a fake GitHub keeping
  releases, tags and files as GitHub's REST API describes them, and a
  bare repository on disk); on a device by `distribution.json`'s refusal
  before GitHub (Device-Validation ▸ Still to run has the rest).
  *Feedback* (owner, 2026-10-29; `Operations/Feedback.swift`,
  `ApelinEnvironment/Distribution/FeedbackService.swift`). `feedbackSend
  {title, body}` files a public issue on Apelin's own repository,
  `FeedbackRules.repository` (owngoal-dev/Apelin, never one a request
  names), with the same github.com sign-in (`GitHubAPI.createIssue`); one
  request, not a task. apelin-environment checks the text first, before
  the sign-in is read: a title of one line of at most 120 characters, a
  body of at most 16 KB, and none of the shapes `FeedbackRules` refuses —
  a token or key, a home or install path (mobile's home, the install root
  as the host gave it, roothide's `.jbroot-`, an app container), a local
  address or `.local` name, the device's own host name, a UDID, serial or
  MAC address — `badRequest` naming the kind, never quoting it
  (`problem`; the agent's own check before it asks quotes what matched to
  the model that wrote it, `refusal`, Agent sessions ▸ Feedback). The check
  reads shapes and proves nothing; Strict showing the whole text is the
  safeguard. Below the body it writes the footer itself, "Sent with
  Apelin <version> (<build>) · iOS <version> · <bootstrap>", the version
  from `<install root>/Applications/Apelin.app/Info.plist` (`BoundedFile`)
  and no model, name or identifier. Without a sign-in, `denied` with
  reason `authenticationRequired`. The app's and the agent's, as
  `AgentFeedbackRules` lets it through. Tested by `FeedbackTests` and
  `FeedbackRulesTests`; the console's `distribution.json` sends an empty
  title, refused before anything reaches GitHub.
  An issue there is read and, when the signed-in account opened it,
  edited (owner, 2026-10-30): `feedbackRead {number}` answers {number,
  url, title, body, footer?, author, state, isAuthor}, the body split from
  the footer it ends with (`FeedbackRules.split`, `\n` or GitHub's `\r\n`);
  a pull request, or an issue GitHub moved elsewhere (its `html_url` not
  this repository's), is `notFound`. `feedbackEdit {number, title?, body?,
  expectedTitle, expectedBody}` checks only the fields that change
  (`FeedbackRules.editProblem`: the same shapes, a body ending in a
  footer refused, nothing changing refused) before the sign-in is read,
  refuses another account's issue `denied`, reads the issue again and
  writes nothing unless its title and body are still exactly the expected
  ones (`conflict`), so an edit the user made on GitHub meanwhile is never
  overwritten; then it `PATCH`es only those fields, the footer kept below
  the body as it was, never written again with this device's version.
  Answers {number, url, title, body}. Both the app's and the agent's.
  Tested by `FeedbackEditTests`; `distribution.json` reads issue 0 and
  edits a title to nothing, both refused before GitHub.
  *The star* (owner, 2026-10-29; `Apelin/Interface/Feedback/`). Once the
  reader has signed in with GitHub, builds that complete ask "Do You Like
  Apelin?" — "Please star us on GitHub. It helps us go further.", Maybe
  Later (下次一定) beside Star Now (立即标记) — and Star Now stars
  `FeedbackRules.repository` with that sign-in (`feedbackStar`,
  `PUT /user/starred/…` with an empty body), then says Thank You, or
  GitHub's refusal in a notice. `StarPromptState`, kept as JSON in the
  app's defaults, paces it: after ten builds, again ten builds after each
  Maybe Later, three times at most; Star Now ends it for good, whatever
  GitHub answers. `StarPrompt` counts only builds that complete while
  `gitSettings` names a github.com sign-in: each apelin_project_build
  result a conversation reads for the first time whose answer says
  `succeeded` (`CompletedBuilds`, so a reopened session's replay counts
  nothing again) and each distribution build. When an ask is due it reads
  `feedbackStarState` in the background (`GET /user/starred/…`, 404 being
  no star), at most once a day, and an account that has starred Apelin is
  never asked. While the app is in the background, an alert or a
  presentation is coming or going, the read fails or UIKit does not take
  the alert, it asks nothing and waits for a build on a later day. Both
  operations are the app's alone, no worker's (CallerPolicy), and the
  console refuses `feedbackStar` before sending it: a star on the
  reader's account comes only from their tap. Tested by `FeedbackTests`
  (the read, the empty PUT, the sign-in), the console's tests, and
  `CompletedBuildsCheck` and `StarPromptStateCheck` in the transcript
  harness.

### Product (decided 2026-10-16)

- **Toolchain**: no Apple binary is redistributed and no LLVM is built.
  The device fetches Apple's Command Line Tools package itself (no Xcode, no
  Apple ID), unpacks it and retargets the tools to iOS on the device — the
  platform, the flattened framework paths, the Swift shims, the signature.
  The tools being retargeted are macOS binaries, so that editing is our own
  code, not `vtool` or `install_name_tool`. Exporting a retargeted toolchain
  and importing one sent from elsewhere is a transfer file (`.apetc`,
  Decisions ▸ Transfer files), user to own device.
- **Swift** is in v1, optional at toolchain setup; templates default to ObjC.
- **SDK**: the Command Line Tools carry no iPhoneOS SDK. The SDK manager
  downloads one from `owngoal-dev/iOS-SDKs` — a detached fork of
  `xybp888/iOS-SDKs` we maintain and credit, one SDK per branch — or another
  source the user adds, or takes a file, identifies it from `SDKSettings.json`
  and its `.tbd` targets, and registers it. No Apelin package carries an SDK.
- **Git** is libgit2, built and kept as `Lakr233/libgit2.xcframework` the way
  `Lakr233/libarchive.xcframework` is.
- **Agent**: option C — the session host spawns `apelin-agent`, running as
  mobile and linking KWWKAgent; the app renders its structured events.
- **Credentials** live in the keychain, this device only, never synced, in
  Apelin's own items; nothing is shared with kk or `~/.kwwk`. Exporting a
  signed-in state comes later.
- **Approval** has three modes (owner, 2026-10-24). *Relaxed* runs everything.
  *Confirm* lets every
  edit inside the project through — never one in a git directory, which no
  mode writes —, plus a preset list of reads and commands
  (respring among them); any other system tool or binary is confirmed at
  every step. Under *Confirm*, a build or install whose build or packaging
  description matches the project's template runs without asking; a changed
  one is reviewed on its first run after each change, the approval bound to
  that description's digest and kept by the session host. A toolchain
  setup or an SDK import asks every time, and so does any conversation
  call that reaches another project, and so does deleting another project
  (owner, 2026-10-29), and so does publishing packages to the user's
  package repository (owner, 2026-10-29) or as a GitHub Release (owner,
  2026-11-22, issue #77), and so does editing a feedback
  issue or opening an issue on a repository the user chose (owner,
  2026-10-30), and so does squashing the project's own commits (owner,
  2026-10-31); none is ever granted for the
  session, and the host spends the one approval (owner, 2026-10-22). An
  MCP tool and an agent tool extension's tool ask at every call too,
  whatever the extension declares its risk to be; those two may be
  granted for the session.
  Switching a project's toolchain or SDK is a project edit. The UI and the
  agent call *Confirm* Strict (严格模式; owner, 2026-10-22); `ApprovalMode.confirm`
  and every stored or wire value keep the name.
  *Full* (完全) is Relaxed plus one thing: a `shell_run` as root runs without
  asking. A command as root (`shell_run` ▸ `asRoot`) is the one thing Relaxed
  and Strict both ask about, every time, on a card that says *Runs as root*;
  Approve on it is answered only after LocalAuthentication's
  `.deviceOwnerAuthentication` (Face ID, Touch ID or the passcode) passes, or
  the device has no passcode — Deny needs none —, and the host takes the
  decision only with the app's `ownerVerified`. A root command is never a
  preset and never granted for the session; the host runs it only in Full,
  or against one single-use approval bound to that exact command and
  directory as a *root* request (`detail.rootCommand`, never
  `detail.command`). Root is for a step of the user's task that needs uid
  0 (owner, 2026-10-30): a dependency install (`irisin-cli install --yes
  <id>`), irisin-cli's questions and `--dry-run --yes`, which Irisin answers
  only as root (apelin-package-dependencies skill), or another step only
  root can take — never the project's own build, install, removal or a
  respring, never to get around a refusal or an approval, never Apelin's,
  Irisin's or the bootstrap's own packages. The prompt has the agent say
  first what a root call runs and why, request root when the user asks it
  to, and, in every mode, Full included, make a change outside the
  project (deleting, overwriting or moving files, a system or bootstrap
  setting, a launch daemon, another package) only with the user's
  explicit go-ahead for exactly it. Switching into Full is a confirmation that
  says root will run without asking, plus the same owner check; leaving it
  asks nothing. The wire value is `full` and old stored values still decode;
  `ApprovalMode.asks` is true for Strict alone.
  *A forced push* (owner, 2026-10-31, issue #29: "default protected,
  allowed with explicit authorisation") asks in all three modes, Full
  included, every time, on a card naming the branch and remote, the
  commit replaced and the one sent, and the commits that leave the
  branch; never granted for the session. It goes with
  `--force-with-lease`'s protection, never a plain force: if the remote's
  branch is not where the card said, nothing is pushed and the user is
  asked again.
  A reset of the project to a remote (git_reset_to_remote, owner,
  2026-10-31, issue #32) asks in every mode, Full included: it discards
  local work, so its card names what is lost, it is never granted for the
  session, and what it discards goes first onto an `apelin-backup/…`
  branch.
  *Ask Before Using the Screen* (owner, 2026-10-30: asked to
  report a problem upstream, an agent opened the issue page in Safari with
  `icli url open` and read the UI tree twice, never asking) is a setting
  beside the mode, on by default, that holds in all three: while on, the UI
  tree, every UI action and every `shell_run` that runs icli (or uikittools'
  `uiopen` or `uishoot`) ask on a card every time, whatever the presets or
  the icli subcommand, never granted for the session, and the host runs
  each only on the one approval given for exactly it. A request to do a
  task is no consent to open an app, read the screen or act on it: the
  prompt has the agent say what it will open, read or do and wait for the
  user's reply first. Off, those calls go as the mode says. Screenshots
  stay the conversation's rule (2026-10-29).
- **Install** always packages a deb and hands it to Irisin's daemon. irisind
  is changed to accept a peer by its entitlement and an executable under the
  jailbreak root or the system, not by Irisin's own path, and ships in a new
  Irisin release; Apelin depends on that version and installs through it
  from there on. No CLI, no symlinks into the load directory. Nothing in
  Apelin couples to the `apt` or `dpkg` binaries: both are on their way out.
- **Reuse before writing**: everything the five sibling apps already do comes
  across — iGhostVT's terminal, log viewing, Fila's binary parsing and its
  file-descriptor editing through the privileged process, Irisin's signing —
  taken as is where it fits and changed where it does not.
- **In v1**: everything that can be wired in, the terminal and git included.
  Not clangd: the editor is basic editing on Runestone (vendored,
  `Packages/Runestone`), with no completion, hints or jump-to-definition.
- **Projects** live in `~/Documents/wiki.qaq.apelin/Projects/<name>/`, nowhere
  else.
- **Diagnostics** use `owngoal-dev/icli` for everything it can do — logs,
  crash reports, screenshots, the UI tree and actions, respring — and gaps are
  filled in icli, not beside it. The package depends on the icli CLI too
  (`com.icli.icli (>= 0.11.0)`, from apt.owngoal.dev; owner, 2026-10-26;
  0.11.0, 2026-11-21, for the device passcode's `device passcode`),
  which the agent runs through shell_run as the `apelin-icli` skill says —
  dedicated tools first, mobile's commands only, `icli probe` (a
  JavaScriptCore script with Objective-C reflection, in process, read-only
  `api()`, no `proc.run` or `exit()`, never `probe repl`) to look into what
  the device has, and, when it is missing, asking the user to install it
  from `https://apt.owngoal.dev`.
- **Lists and rich text** follow FlowDown: ListViewKit, MarkdownView, Litext
  and DisplayLink. FlowDown is the owner's own code (Lakr233's Inhouse
  Code; owner, 2026-10-21), so it is brought across as it is, whatever
  its licence says; every file taken from it starts with the two lines
  `// Lakr233's Inhouse Code, from FlowDown.` and
  `// I CAN DO WHAT THE FUCK I WANT.`
- **Every package** — the IDE, each development extension, each agent tool
  extension — ships as a rootless and a roothide deb in our repository
  index.
- **Packages**: the IDE is one package and depends on no injection framework.
  The development environment ships as extensions — app, tweak, command-line
  tool and preference bundle support — that the IDE package recommends, so
  they come by default and removing one is not an error. The tweak extension
  depends on an injection framework. Templates from OwnGoal's open-source
  template repositories reach the extensions by a file convention, and the
  app discovers extensions and templates at launch.
- **Not in v1**: source packages (later, when a user links their GitHub, the
  app manages the repository instead), and DCRM in any form.
- **Milestone 1 is the whole chain end to end**: the toolchain set up on the
  device, the SDK manager (download, check, register), project checks, the
  extensions with their templates, then build, sign, package, install through
  Irisin, respring and confirm the tweak loaded. The UI covers daemon access,
  project management and install, on iPhone and iPad with a standard sidebar
  split view, borrowing the five-field apps' designs — a privileged process
  handing back a file descriptor for editing among them.

## Layout

```
Apelin/                  the app: main.swift (manual UIApplicationMain), Application/
                         (delegate, ExecutableWatch, QuietExit, saved-state reset),
                         Interface/<feature>/, Resources/ (assets, string catalogue)
                         Console/ (the console's launch hook), Service/ (ApelinService.app),
                         DaemonClient (the app's ApelinTransport)
Apelind/                 the daemon, product `apelind`: main.swift (mode switch), Proxy/
                         (listener, WorkLedger, SessionLink), Session/ (SessionHost,
                         TaskRegistry, WorkerSupervisor, CallerPolicy, Approval/, Install/,
                         Files/, Terminal/, ToolHost/, Notice/), Dispatch/ (Dispatcher,
                         <Domain>Handler.swift), Vendor/ (IrisinExternalClient),
                         PeerAuthenticator, Spawn, syscalls
Workers/<Name>/          one tool target each: Environment, Build, Agent, Diagnostics,
                         LogReader (products apelin-environment … apelin-log-reader)
Packages/ApelinKit/      local package: ApelinCore, ApelinProtocol (AppOperation,
                         Operations/<Domain>.swift, Tasks, Envelope, Service/, Worker/),
                         ApelinEnvironment, ApelinBuild, ApelinProject, ApelinGit,
                         ApelinConsole (the console's runner, linked into the app),
                         ApelinReplay (ApelinService from captured runs, Fixtures/); Tests/
Packages/<Other>/        standalone packages the workers link (ApelinToolchain,
                         ApelinFormats, ApelinDiagnostics, ApelinAgent, ApelinToolHost)
Packages/Runestone/      the editor's text view and grammars, vendored and trimmed
                         (README.md: origins, changes, adding a language); the app only
Shared/                  compiled into the app and apelind: the XPC side of the wire
                         (Protocol/: AppProtocol, AppXPC, XPCEnvelope), the XPC constant
                         shim (XPCShim/, a C module), RoothideRoot
Widgets/                 Extension/ (target ApelinWidgets, ApelinWidgets.appex: the home
                         screen widget and the Live Activity, Resources/ with its
                         catalogue); Shared/ (compiled into the app and the extension:
                         ApelinLink, ChatWidgetSnapshot, ChatActivityAttributes)
Configuration/           Version, Base, Development and Release xcconfigs
Packaging/               entitlements (Workers/<name>.entitlements too), the launchd plist,
                         DEBIAN/{control,postinst,prerm,postrm}
Scripts/                 package-deb.sh, install-device.sh, device.py (the device harness),
                         collect-licenses.py and the gates
Tests/                   the harness's host tests (RoothideRoot, ExecutableWatch, ApelinLink,
                         SessionHost)
Licenses/                reviewed notices: review.json, Compatibility.md, one folder per component
Documents/               Icon/ (the .icon source, in no target), Site/ (Pages), Releases/,
                         Banner/ (the banner's template and make-banner.sh), screenshots.jpg,
                         Plan/ (Milestone-1, Handoff), Research/ (Device-Validation, the
                         toolchain retarget, ApelinHello), Console.md, Console/ (scripts/,
                         device-harness.json, fixtures/, demo/: the capture scripts and
                         the replay sanitiser),
                         Schemas/
manifest.json            the owngoal-packages entry
```

## Build & verify

- **Finish every round** (owner, 2026-10-21): use `code-clarity` for code
  changes, validate the result, commit and push this task's changes, then
  install and launch the current build on the existing vphone and verify it
  is running. Preserve other tasks' uncommitted changes. Report any failed
  step explicitly instead of claiming the round is complete.
- `make harness` — the host tests on the Mac: RoothideRoot, ExecutableWatch
  against a real replace/unlink/rollback, `swift test` for ApelinKit (the
  wire, the worker channel, paths, `ApelinService` and the console with its
  scripts), the system-only check, and apelind and
  every worker typechecked for macOS. Run this first. `SWIFTPM_SCRATCH`
  moves the package's build directory (default `Packages/ApelinKit/.build`).
- `bash Scripts/test-application-install.sh` — standalone IPA signing regression
  on the Mac, also run by `make harness`. It compiles the production installer
  with its two core path utilities, checks roothide/rootless argument spelling
  and keeps the entitlements file alive through signing, cleaning it on success,
  a refused signature and a thrown runner error. On a prepared device use
  `bash Scripts/test-application-install.sh --device build/Tool.entitlements`
  after placing the device-executables skill's tool entitlements there. The
  script signs the test runner and tests real `ldid` on a project-local fixture;
  it installs nothing. This does not replace a full app build or an IPA install
  on each bootstrap. The full app still needs the Xcode/SDK tier above; the
  standalone check can run with Swift 5.10 and the registered iPhoneOS SDK.
- `make check` — project and packaging validation, including the floor greps.
- `make old-runtime` — on Apple's iOS 15.5 runtime, unbooted: what one call
  through an `@objc` thunk leaves behind, by bridged type, and the real
  extractor over a real package, under 512 MB (`Scripts/old-runtime/`). CI
  runs it, so no tag ships without it. The first run downloads 5.4 GB.
- `make format` — `swiftformat` over the repository, for Swift 6.2, as
  `.swiftformat` configures it: Runestone, `Apelind/Vendor`, the
  development templates (their digests are pinned) and `EmbeddedSchemas.swift`
  are excluded. Run it before committing Swift. Two of its rewrites need a
  hand: a `Task { [self] in … }` after `guard let self` loses the `self.` the
  compiler still wants (write `Task { self.… }`), and `andOperator` turns
  `&&` inside a ternary condition into a comma (name the condition with a
  `let` first).
- `make build` — unsigned app, daemon and workers for iPhoneOS.
- `make deb` / `make deb-all` — roothide and rootless packages, verified.
- `make fast` — the loop, and only that: the app built per file and put over
  the one on the vphone, exactly `make vphone-app INCREMENTAL=1`. It ships no
  package, so the daemon, the workers and dpkg's record stay as the last
  package left them. `FAST=1` on a packaging target still means every gate and
  test skipped (no checklist, no `check`, no `harness`, no catalog gate):
  `make vphone FAST=1` is that whole package straight onto the vphone. CI runs
  every gate, and a release ships only what CI built — do not tag a build
  either of these made.
- Packages go onto a device through Irisin's installer (`irisin-cli install
  --yes <deb>`, as root), never apt or dpkg; `install-device.sh` and
  `device.py install` do so.
- `make install` — build for `FLAVOR` and update the installation on
  `DEVICE_HOST:DEVICE_PORT` over ssh, register the bundle with `uicache -p`,
  and open the app.
- `make vphone` — the same, roothide, onto the vphone VM: `VPHONE=<name>`
  as vphone-launchpad names it (its address is read from the guest),
  `VPHONE_HOST=<address>`, or with neither the one that is running.
- `make vphone-app` — the inner loop while working on the app: the same
  build, incremental, and only `Apelin.app` put over the installed one,
  signed as the packager signs it and root's (`install-device.sh --app`),
  in about ten seconds. No gates, no harness, no package; the daemon,
  workers and dpkg's record stay as the last package left them, so a
  change outside the app, and anything that ships, takes `make vphone`.
  `make install-app` is the same onto `DEVICE_HOST`.
- **The loop compiles per file: `make vphone-app INCREMENTAL=1`.** Release
  sets `SWIFT_COMPILATION_MODE = wholemodule`, so one edited Swift file
  recompiles the app target's every file — a minute, every time. The flag
  passes `SWIFT_COMPILATION_MODE=incremental` to xcodebuild instead: same
  Release products, same dependencies already built there, but only the
  files that changed are rewritten, which is seconds. Reach for it
  whenever the edit is inside the app; the mode change costs one rebuild
  the first time and after each switch back. Debug (`CONFIGURATION=Debug`)
  is per-file by itself, but its products are a second tree nothing else
  has built, so the first Debug build compiles every dependency too — do
  not mistake that cold build for the loop.
- **Never interrupt a build to start another one.** A killed `xcodebuild`
  leaves the build database half-written, and the next run throws away
  what it cannot vouch for: the dependency packages rebuild in full, which
  is fifteen minutes where a minute was asked for. Stop a build only when
  there is nothing left to run.
- `make device-test [SUITE=smoke|regression|…]` — console scripts on that
  vphone or device (`DEVICE_HOST`), set up, followed, checked and cleaned up
  by `Scripts/device.py`; `make device-run SCRIPT='i1-smoke terminal'` for
  some by name, `make device-status` for what it has, `make device-install`
  for every built package without building. `Scripts/device.py --help` has
  the rest (`call` one operation, `out`, `crashes --pull`, `screenshot`,
  `kill-host`, `shell`).

Give every parallel worker its own `DERIVED_DATA` — each worktree's default
under `build/` is already its own; two workers in one checkout take
`/private/tmp/<name>` (spelled `/private/tmp`, never `/tmp`, or a package
manifest that strips its own checkout path finds no headers). Keeping the
folder across sessions matters more than it looks: it is also SwiftPM's
`SourcePackages`, and a fresh one refetches every pinned dependency.

## Package Pages

Every deb's control names its package manager icon (`Icon:`), served from
`Documents/Site`: Apelin's is `icon.png`, rendered from the `.icon`; each
extension's and the toolchain's is `icons/<package id>.png`, Apelin's plate
and braces with a green mark in place of the leaf, drawn and rendered by
`Scripts/render-package-icons.py` (sources in `Documents/Icon/Packages/`).
A new package gets its mark there; `make check` fails a control without
an icon Pages serves, and `check-templates.py` a template whose
`package.icon` is not its extension's icon there.

`Documents/Site/depiction.json` is the native depiction page. Keep its Details
copy accurate and use the largest banner referenced by the README as
`headerImage`. That banner is `Documents/screenshots.jpg`, as Fila's is, made by
`Documents/Banner/make-banner.sh` from `Template.fig`: iPhone screenshots of
the demo conversations in `demo-data.py`, taken on the iOS Simulator by a
screenshot-only build (the one simulator build there is; nothing ships from
it), put into the template's named slots and rendered at 2x
(`Documents/Banner/README.md`). Never draw or lay it out by hand: change the
data or the slots and run the script again. The Pages workflow refreshes its Changelog from published GitHub
releases using the shared updater pinned in that workflow; never maintain a
second changelog implementation or edit generated release notes by hand.
The copied publishing workflow must be named `Release` so Pages refreshes after
it succeeds. Deploy from `main`, including when an older release is edited.

Keep the `uikittools` dependency: its triggers register and unregister the app.
Maintainer hooks manage the daemon only; never add explicit `uicache` calls.

That trigger is `uicache -a`, which registers only what is not registered yet.
A package manager's UI re-registers an upgrade itself; an install from a
`.deb` file over an installed copy may not, and LaunchServices keeps the previous build's
Info.plist — version, document types, URL schemes, every key SpringBoard reads
from the record rather than from disk. After installing by hand, run
`uicache -p <prefix>/Applications/<App>.app` in the terminal, and respring if
SpringBoard has to read it again. When a plist or entitlement change "does not
take", check the record's `CFBundleVersion` against the bundle's before
anything else.

## Where things get tested

The Mac harness first (`make harness`: host tests on the Mac, no simulator);
`make old-runtime` for anything that runs long loops over files or bridges to
Objective-C, since the Mac and the vphones cannot show an older Foundation;
then a vphone for the app and everything visual — `make vphone-app
VPHONE=Banana` for the iPad, `VPHONE=Date` for the iPhone, screenshots by
`Scripts/device.py screenshot` —, `make vphone` and `make device-test` for
anything that needs the package installed or runs a console script, a
jailbroken device for what a vphone cannot show, and an actual device on the
oldest OS this app claims for that floor (`make check`'s SF Symbol and XPC
macro gates and the packager's rpath check catch some of what breaks there;
none of them launches the app on it). There is no simulator
build: the app is not run on the iOS Simulator. Report which of those actually
ran. On a device, `make device-test` (the smoke suite, under a minute) after
every install, `SUITE=regression` before calling a change done, on an iPhone
and an iPad vphone both.
An iPhone Duo's inner display, either way up, can be looked at on the
iPhone Duo simulator with the banner's screenshot-only build; where the
simulator SDK is older than `IOS_SDK_TIER`, a copy of that build with its
executable's SDK stamped to the tier (`vtool -set-build-version`) shows the
tier's layout, vertical bar and all. It shows nothing of the outer display
or the fold: those take Xcode 27.1's Device Hub or a device.
What has run on a device so far, and what is still to run, is
`Documents/Research/Device-Validation.md`; keep it current rather than
adding a dated record beside it.

## Gotchas that bit us

- **A package resource bundle beside a tool.** KWWKAI reads its model
  catalogue through `Bundle.module`. Xcode's accessor for a command-line
  tool looks beside the executable and names no build path (SwiftPM's own,
  which kk patches out, bakes in the build directory), so the packager
  installs `kwwk_KWWKAI.bundle` in `usr/libexec/apelin/` next to
  apelin-agent; without it the first session is a `fatalError`.
- **A back-deployed Swift library beside a tool.** apelin-agent links
  `@rpath/libswiftCompatibilitySpan.dylib` (Swift 6.2's `Span`
  back-deployment library), and its only rpath was `/usr/lib/swift`. iOS 26 has
  the library there; iOS 16–18 do not, and dyld would kill the worker before
  `main`. Xcode embeds such a library into an app's `Frameworks/` only, never
  beside a command-line tool. Every worker target's rpaths are now
  `/usr/lib/swift`, then `@executable_path`, so the OS copy wins where it
  exists. The packager installs the toolchain's copy
  (`swift-*/iphoneos/`, install name `/usr/lib/swift/…`) in
  `usr/libexec/apelin/`, re-signed with ldid like the rest
  (`worker_runtime_libraries` in `Scripts/package-deb.sh`).
  `Scripts/check-rpath-dependencies.py` then fails the package on any shipped
  Mach-O with a strong `@rpath/` dependency that resolves to neither a file in
  the package nor a library listed as present on the floor.
- **C `__FILE__` in a package target.** Package targets do not read
  `Configuration/Base.xcconfig`; BoringSSL's error macros put a derived-data
  path into apelin-agent once per source file. The Makefile passes
  `OTHER_CFLAGS` with `-ffile-prefix-map` on the xcodebuild line, which every
  target sees: the derived-data folder for checkouts, and the repository
  root for the vendored tree-sitter runtime's `assert`s
  (`Packages/Runestone`).

- **The scaffold's daemon idle-exited under `KeepAlive`.** The template's
  daemon is on-demand and exits three seconds after its last client; the
  session-host plist kept it alive, so launchd restarted it every few
  seconds, throttled. It looked fine on the vphone — `apelind` was running
  each time anyone looked. The plist and the idle exit must agree: apelind
  is now on-demand (Product, 2026-10-16), and its idle exit waits for every
  piece of work to finish, not three seconds after the last client.
- **A vphone guest can refuse password authentication.** One answered only
  keyboard-interactive, and an agent's keys used up the attempts first.
  `install-device.sh` clears `SSH_AUTH_SOCK`, turns public keys off and asks
  for keyboard-interactive, which sshpass answers.
- **"Unable to register" from uicache is not always a failure.** On the
  iOS 27 iPad vphone, uikittools' trigger and `uicache -p` both print it for
  `Apelin.app`, and `uicache -i wiki.qaq.apelin` still shows the app
  registered at the bundle's path, and it opens. Check the record before
  chasing the message. `install-device.sh` runs `uicache -p` after every
  install anyway, for the install-from-a-file case above.
- **An iPad keeps the other app.** On the iOS 27 iPad vphone, opening
  Settings and then Apelin, to make Apelin come to the foreground, left
  Settings beside it with the focus: the UI tree read Settings, a tap meant
  for Apelin went to Settings, and Apelin was suspended mid-run, its follow
  stalled for good. The harness quits an idle app and launches it instead.
  And (4, 4), a corner of the status bar on an iPhone, is a window's close
  control on iPadOS 26: `diagnostics.json` taps (200, 4).
- **A cancelled watchdog cancelled the reader it guarded.** The console's
  follow cancelled its timeout task when the task ended; that task's
  `try? await Task.sleep` woke and went on to cancel the reader, and when it
  did so before the runner read `isCancelled`, a task that had ended
  `succeeded` was reported as a timeout after 0.3 s (`i1-smoke`'s terminal,
  once, on the iPad vphone). The watchdog now answers whether it fired. A
  `try?` around a sleep that guards something else is the same bug.
- **swift-nio 2.104.0 aborted sign-in on iOS 17.** On an iPhone 15 Pro on
  iOS 17.3.1, apelin-agent died with SIGABRT on its event loop the moment a
  browser reached the sign-in loopback: `swift_dynamicCastFailure` in
  `configureHTTPServerPipeline`, casting its handlers to `[ChannelHandler]`.
  2.104.0 made `ByteToMessageHandler`'s decoder `~Copyable`, so the
  handler's conformances carry a `where Decoder: ~Copyable` condition, and a
  Swift runtime before 6.0 (iOS before 18) cannot find such a conformance;
  NIO's own `as?` casts to its handler protocols fail there too, silently.
  The iOS 26 and 27 vphones never show it. `Packages/ApelinAgent` holds
  swift-nio to `2.98.0..<2.104.0` through a product dependency, so the app's
  and the package's `Package.resolved` both pin 2.103.0. Stay below 2.104.0
  until NIO's noncopyable conformances work on the deployment floor, and
  check again on an iOS 16 or 17 device before raising it.
- **CLT 15.0's linker bound arm64e without pointer authentication.** Given
  `-undefined dynamic_lookup` (or `suppress`), its ld writes an arm64e
  slice's fixups as plain dyld opcodes, not chained fixups: the signature
  stays encoded in each slot, and dyld overwrites it with a bare pointer.
  A constant string's class and every import arrive unsigned; on the iOS
  26.4 iPhone vphone the first message to an `@"…"` constant killed the
  process. CLT 14.2, 15.3 (threaded binds), 16.4 and 27.0 keep the
  signatures, none of the five drops one in an ordinary link, and Xcode
  27's ld switches such a link to chained fixups itself. apelin-build
  refuses a slice like that at its link (`DyldInfo.dropsPointerSignatures`
  in ApelinMachO); a symbol left to load time is named with
  `-Wl,-U,_symbol`, which every release links signed.
- **`Data` through an `@objc` thunk.** 0.3.6 made every member of our classes
  `@objc dynamic`, the toolchain's reader and decoder among them, and users'
  devices could no longer unpack a toolchain; the iOS 26 and 27 vphones and
  the Mac never noticed. A Swift call to such a member goes through
  `objc_msgSend`, `Data` crosses as `NSData` both ways, and an older
  Foundation bridging it back leaves an object in the autorelease pool, 48
  bytes returned and 64 passed, that keeps the whole buffer alive. Extraction
  is one long synchronous job on a worker thread, whose pool never drains, so
  everything it read stayed: on the iOS 15.5 runtime 2.4 GB for CLT 27.0 and
  5.5 GB for 16.4, against 100 MB before, more than an iPhone gives a process.
  `String`, `[UInt8]`, `URL`, `Date`, `Set`, dictionaries, `UUID`
  and `NSData` itself leave nothing, so the rule is about `Data` alone.
  Measuring it took a program built for the simulator and run against the
  runtime's libraries with `DYLD_ROOT_PATH`, booting nothing; a whole setup
  passing on a vphone proves nothing here, where the same call leaves 0 bytes.
  Which iOS between 15.5 and 26 stops doing it is not known. The floor is older
  than anything the vphones run, and this is the second time that mattered,
  after swift-nio below.
- **A long chat opened in its middle.** `use(_:)` asked for the opening
  scroll, then restored the composer's draft, whose height update lays the
  whole window out (`doWithAnimation`), before the new list had its rows.
  `viewDidLayoutSubviews` ran the opening loop on the empty list, took it
  for its end and was done; the jump that followed went to the end the
  44 pt estimates make, and the essays measured there grew below it, so a
  14-turn chat opened at its 7th turn (iPhone vphone, build 45). The loop
  waits while `use(_:)` swaps the conversation in (`isSwitchingChat`), and
  `use(_:)` asks for the pass once the rows are in. A synchronous layout
  anywhere in `use(_:)` is enough to bring it back.


- **The app was offline while the workers were not.** Sign In with GitHub
  failed "The Internet connection appears to be offline" on an iPhone where
  every model provider's sign-in went through: the device flow runs in the
  app, the provider sign-ins in apelin-agent, and CoreTelephony's per-app
  data policy (Wireless Data; WLAN & Cellular on a device sold in China)
  binds apps by bundle ID, never a daemon's children. No prompt asks about
  an app a package manager installed, so where the system holds it denied
  the app stays offline. At launch the app reads its own policy and, unless
  Wi-Fi and cellular are both allowed already, allows both
  (`NetworkAccess`, the journal says what it found), as Irisin does
  (`CellularPolicy`) and as icli's `app network repair` does for another
  app, with `com.apple.CommCenter.fine-grained` `spi` and
  `data-allowed-write`, which the packager requires.


## Live chat and project UI (2026-10-21)

- `ChatRuntime` keeps one reader per live session while the user switches pages. It persists ordered host events and reattaches after the saved cursor. A save that fails (a full disk, a folder it cannot write) leaves the conversation running in memory: `StorageWarning` says so once — "Storage Almost Full" when less than 512 MB is free, else the error — and not again until a save gets through; the unsaved conversations are written with the next save that works and on every return to the foreground, and the same notice comes at launch or on return when free space is already under 512 MB. Sending text never needs the disk; only attachments are staged. A stopped host can reopen the persisted session ID; the host and worker refuse a different workspace identity. A reopened session comes back as a new task that replays the whole history, renumbered and newly timed, before anything new; the conversation keeps the events it has and reads past that replay (`ChatRecord.reopen(as:)`, `SessionReplay`, saved with the record) to the first user message or compaction it has not seen (Compact… reopens a stopped session with no message after it), or to the task's own end, so the rows on screen stay as they are. Of the replay it keeps only the resolution the reopened worker writes (deny, "the session restarted") for each approval an earlier task left waiting (`SessionReplay.resolvesWaitingApproval`): that task has ended, so the approval can never be answered, and read past, its card stood in for the composer on every later turn while Approve and Deny answered that it was no longer waiting (issue #38). A terminal `state` is never read as the replay (the worker replays only the states an approval sets), so a task that stops before catching up (its worker died, the host stopped, a second open failed) ends the turn as a first task does. A conversation an earlier version saved with its cursor past that end takes it again when an attach answers `finished` while its transcript still runs a turn (`ChatRecord.missedEnd`, `takeMissedEnd`): that one event, read again from just before the task's last seq; the row stops working even when it cannot be read. Never empty the events for a new task: the list would collapse to the message being sent and land at the top of the history when the replay came back. Rows are numbered by their event's position, not its seq, since a reopened task's numbering starts again. Stop calls `agentAbort`; approval buttons call `agentApprove` and wait for the authoritative resolved event.
- `agentPrompt` accepts an optional message UUID and descriptor-indexed attachments (at most eight, at most 32 MiB each). The worker saves them under random workspace-relative `Attachments/` paths; filenames remain display metadata. The session log records the message UUID and relative attachments, deduplicates a retried send, and supplies image content to the provider. Tool-returned images are saved the same way and replay into the image album UI. So are the files `file_show` puts in front of the reader (2026-10-29, `Tools/FileShow.swift`), the agent's one way to show a project file, since a path or a `file:` link in a reply opens nothing: one to eight regular files inside the project, each at most 32 MiB, every one checked before any is copied into `Attachments/` as it is then, listed in the result's `details` (which no provider reads) and handed by the session to the call's `toolResult` attachments, where the album, the document cards and Quick Look show them. A read preset with no host request; the model hears what was shown, never the contents.
- Every app prompt also carries the current approval mode and Ask Before Using the Screen, which the message's `<system-state>` names beside the mode (owner, 2026-10-30). The host updates its ledger and session table before forwarding; the session updates its tool policy and metadata, records the message (its `prompt` or `queued` event, the text alone), then builds the message's `<system-state>`: the mode reaches the model there, with whatever the session's system prompt shows that changed since (Prompt caching). A prompt naming the provider and model the session already resolved, with the same stored sign-in, keeps that resolution: no token exchange before the message is recorded, and a signed-out provider is still refused. An existing pending approval is not silently accepted. A bounded, tool-free completion on the current model summarizes the first user message into a `title` event; title failure leaves the local fallback and does not fail the turn; a later message asks again, until three completions have named nothing (`maximumTitleMisses`) or, while the project keeps its generated name, on every message. A JSON answer in one Markdown fence is read as the JSON.
- `ChatRuntime.transcript` brings a conversation's rows up to date only when they would differ (`ChatTranscriptCache`, kept for the followed conversations and the page's). `ChatTranscript` is a fold: new events (`ChatRecord.events` are only appended to) are read onto the rows the earlier ones made (`append`), and the rows shown are made afresh from those, as a build from every event at once at the same `now` makes them (`Tests/ChatTranscript/TranscriptFold.swift` compares the two over random logs). A change to the messages it is sending, or a `quietDeadline` passed since it was shown, shows the rows again, so the refresh `ChatQuietWatch` asks for at the deadline adds the stand-in; only a sender's new title builds it again from every event. A row equal to one shown before is that very value, so the page's comparison stops at its storage. The composer is told of its approval request and its Stop only when either changes, a long-poll that ran out with nothing writes nothing, and a conversation is written once at a time, then once more with what changed meanwhile.
- Working state comes from the reader's Send and from session events, never a late send acknowledgement: `ChatRuntime.submit` makes the conversation work while its message is on its way (`summary.isWorking`), a turn or compaction of the followed session keeps it working, and a send that fails or is stopped leaves it working only if one of those still does (`works`). `stop` withdraws every message whose send has not answered (`PendingSend`): its row goes and its draft returns as a failed send's does, and whoever waits for the send hears it cancelled at once, so the composer takes the next Send without waiting for the host; the send itself runs to its own end, where the host is not handed a message it has not got, and the run of one it had taken is stopped once the send answers, since a stop before the run starts finds nothing to stop; a session that ended with the host answers `notFound`, which is no failure to stop. An approval card needs a turn of the session actually running (`runsTurn`), so a message on its way never brings back a request a stopped session left. Completed zero-second, zero-tool thought rows are omitted. A positive duration without tools shows only the duration; tools without a positive duration show only their count; “and” joins the clauses only when both values are positive. Thought headers use Litext numeric transitions, with reduced motion respected. User messages and reply text are selectable.
- The conversation alternates a single thinking summary with response content. Consecutive thinking steps merge across tools and approvals. Tool calls and completed approvals stay out of the main transcript; tapping the summary opens their ordered trace in a form sheet, a list of the steps, provider-supplied thinking included, each opening its own plain text. Headers use body-size 50% primary text aligned to the body margin, with a sentence for duration and tool count. Pending approval still replaces the composer.
- Every agent tool, MCP tools included, requires a short `reason` (`ToolReason`), stripped from the arguments before the approval gate, the fingerprint, the tool or the host sees them; the `toolCall` event keeps it. The file tools end their result's first line with `+a -b` lines added and removed. While a turn runs, its trailing summary stays unfinished across calls and approvals, the run's received tokens climbing at the trailing end of its title line (and of the summary above the reply while the reply streams). Once the summary has a call, `ToolCallBannerView` shows one line under it, at the reading width, between hairlines on a 5% grey ground drawn out to the row's edges: the newest call in its trace (`ToolCallBanner`), by its reason, or its title for a call made without one, and for a file tool (`ToolCallBanner.fileTools`) the file's name first, then the lines added in green and removed in red once its result is in, read from the result's first line (a failed call has none), so truncation takes the end of the reason, never the numbers. Thinking after a call leaves that call there; nothing of the thinking shows (owner, 2026-10-24: no thinking tail, typing or character fade). On the same summary, a new call, or its counts coming in, fades in over 0.2 s; the line's first call, a row taken over by another summary and everything under Reduce Motion show at once. VoiceOver reads the line after the title: the reason, then the file and its counts in words as its value. Only the running summary in the transcript has it; the trace sheet lists every call and opens each whole. The running summary reads “Waiting for Network…” after a `waitingForNetwork`, until the request is asked again, and “Reconnecting…” after a `reconnecting`, each until the request made again streams or the run moves on, else “Executing N tools…” only while N calls await a result, “Thinking…” otherwise, and its title changes at most once a second: the first change at once, the latest of the rest when the second is up. A running summary stands in under a prompt, or under images a tool returned, until the turn shows something, with the id its next thought takes, and `toolCallPreparing` starts one while the model writes a call's arguments, so a turn never shows a gap. One stands in under a message on its way too (owner, 2026-11-14): the first of `sending` when no turn runs starts the next one, and `ChatTranscript.show` puts the summary its echo will have under it, under the same id, so opening the session, a reopened session's replay and the host recording the message all pass with the turn already shown at work, and the echo and the first thought change nothing on screen; any other message on its way waits, faded, for that turn. One stands in under the turn's last reply (or error) too once the running turn has gone `ChatTranscript.quietInterval` (1.5 s) without an event — the model may be writing a call it has not announced, or the provider has stalled —, never under a running summary or a waiting approval. The transcript is given the time (`now`) and answers `quietDeadline`; the page builds its rows again once, then (`ChatQuietWatch`), and nothing polls. The reply's next thought, call or message start takes the stand-in's id, so it becomes that row with no flash, and more of the reply ends it. A `messageDiscarded` takes back the rows its message made, while it was still streaming, and leaves unanswered again what it answered, so the stand-in comes back under the same id and the retried reply is drawn once, never under the partial one. An `error` is a row of its own kind (owner, 2026-11-14; `ChatFailure`, `ChatFailureRow`), never drawn as a reply: one line in red naming what went wrong by the event's `reason` (“No Internet Connection”, “Unable to Reach Model Provider”, “Request Timed Out”, “Sign-In Not Accepted”, “Usage Limit Reached”, “Too Many Requests”, “Model Provider Error”, “Chat Too Long”, and “Something Went Wrong” for an error with no reason or one this version does not know), and under it, in the secondary colour, what to do where the reason says it (connect, check the network or proxy, send again, check the sign-in in Settings ▸ Model Providers, compact the context) and otherwise the provider's own words; plain selectable text, one VoiceOver element reading both lines. The row's `text` stays the recorded message, so following, unread and the journal read it as before. Transcript content is centred in at most 730 pt, the composer card's widest, so the two edges line up; the list itself spans the page's safe area side to side, so its margins scroll, and stops at a vertical bar's strip, which is the bar's (iPhone Duo at the 27.1 SDK tier: a trailing safe-area inset on one side only).
- `ProjectPickerController` lists real projects; `NewProjectController` chooses a catalog template, using its default parameters and calls `projectCreate`. Settings includes a read-only Templates catalog with single-line names with source-file byte counts at the trailing edge, no subtitles and no disclosure navigation. The built-in `wiki.qaq.apelin.workspace/empty` template creates only a workspace identity manifest, atomically and without SDK/toolchain requirements. It supplies no build or install baseline; a build requires a real build description.

- Templates are a single read-only release catalog, with additions and corrections submitted as repository pull requests. There is no create/delete action or separate user template library. `make template-archive` validates and reproducibly packs sources, support files and licenses as `Apelin_<version>_Templates.tar.zst`; CI records its checksum and Release publishes that exact artifact without rebuilding. The command-line tool templates' `Tool.entitlements` carry the app templates' GPU and IOSurface IOKit user-client list under both keys from `wiki.qaq.apelin.dev.cli` 0.1.1 (owner, 2026-10-29; `make check` holds the app's entitlements and every app and cli template's to `Scripts/check-gpu-entitlements.py`, while a tweak or preference bundle, a library, runs with its host process's), and a project keeps the entitlements its template wrote, so a cli project made from 0.1.0 has no list until one is added, a build description change Strict reviews. Every template writes its extension's package manager icon on Pages, `https://owngoal-dev.github.io/Apelin/icons/<extension id>.png`, as `package.icon` (owner, 2026-10-29; app and tweak 0.1.1, cli and preferences 0.1.2), which the build writes as the deb's `Icon`, so a package manager shows it beside the installed package and in the user's package repository; the user keeps it or names their own https image, a packaging description change Strict reviews. It is not an app's own icon, nor a Settings row's: the preference bundle template carries that one in its bundle from `wiki.qaq.apelin.dev.preferences` 0.1.3 (owner, 2026-10-30, issue #19), `Resources/icon.png` with its @2x and @3x at 29 points, the extension's plate scaled from the `ProjectIconPreferences` image set, named by the PreferenceLoader entry's `icon`, for the developer to replace. A project made before has none and keeps its digests.


## Project display names and external project actions

The project folder (`ProjectSummary.name`) and manifest `projectID` are stable.
The optional manifest `displayName` is the name shown in the sidebar and project
picker; `autoName` grants one automatic replacement of a generated placeholder.
`ProjectCreateRequest.automaticallyName` is true while the name field is empty:
the generated fruit name is only its placeholder, and the project takes it. A manual rename clears `autoName`; an automatic rename
also checks that the displayed name still equals the original folder name, so
a direct external rename wins even if it left the flag set. The current model's
title completion returns a separate optional project-name candidate, limited to
eight words and 80 characters. A greeting or generic question has no project
candidate. If a greeting came first, the same chat can still receive a project
candidate on a later concrete goal while the placeholder remains; its existing
chat title is kept. Plain-title or malformed JSON responses never rename a project.
The agent renames through `projectRename` too (apelin_project_rename,
owner, 2026-10-24; `Session/Agent/AgentProjectRenameRules.swift`): its own
session's project in either mode, without asking — the label the file
tools may write in its manifest anyway, outside every approval digest —,
with `automatic: true` as `onlyIfAutomatic`, the session's own project's
alone (the prompt's way to name a placeholder once the user states a goal,
a user's or an external rename winning as above; its result names the
`local.apelin.` identifiers the project still carries, `identifierHint`,
since the new project's name is the moment to settle them, and a rename the
user asked for names none); another project only by
its projectID, and under Confirm only by spending one approval the app gave
that session naming exactly that project and name
(`detail.projectRename` {projectID, folder, currentName, displayName}),
every time, never for the session. The file tools still edit the field
where they reach. The writer (`ProjectManifestFile`) opens the
canonical project directory, refuses a symlink manifest, checks its identity and
bytes again, and replaces it relative to that directory, its mode and owner
kept, in the manifest's written form (`ProjectManifestFormat`). These display
fields are excluded from build and packaging approval digests.

Deleting a project (owner, 2026-10-29: dangerous, but the feature exists
and the agent may do it, under the modes as they are) is `projectDelete`
{projectID, projectName?}: the app's own Delete in All Projects stays as
it was, and the agent's apelin_project_delete reaches the same end. The
session host resolves the project (`AgentProjectDeleteRules.target`,
through `AgentProjects.resolve`: the folder directly under `Projects/`
whose `apelin-project.json` carries that id, by canonical path, no link
followed, and the folder named when one is; a `temporary:` id is
refused, a temporary chat's folder being no project), refuses an agent
its own session's project and under Confirm spends the approval naming
exactly it, closes every running session of the project as `agentClose`
closes one (`AgentHandler.closeSessions`; one its worker will not close
keeps the project), then forwards the request, bound to the folder it
resolved, to apelin-build: the worker that makes and renames project
folders, as mobile, their owner, so root never removes them. It reads
the folder's id again without following a link and removes the folder
with `DataFolder.removeProject`, the call the app's Delete makes
(`ProjectDeletion`). `Builds/<projectID>/` stays, as the
app's Delete leaves it. The app learns of it from the folder itself
(`DeletedProjects`): whatever removed it, the project's conversations,
their delivered banners and their widget and Live Activity rows go as
Delete takes them. It goes by the folder rather than by an event on the
deleting conversation's task because the app may not be following that
task (closed, or the host restarted since), and because a folder another
app or a command removed is just as gone; a folder renamed outside Apelin,
whose conversations were already unreachable, loses them too. Only a
folder the app listed before in that `Projects/` counts as gone
(`DeletedProjects`), so a wrong or new `Projects/` takes nothing. Tested by
`ProjectDeletionTests` (ApelinKit), the session host's checks (the
temporary folder, the link, another id, the session's own project,
Strict's spend, the sessions closed), `ProjectDeleteToolTests` and
`ProjectDeleteBackendTests` (ApelinAgent) and `DeletedProjectsCheck` in
the transcript harness; on a device only the refusal in `hello.json`
runs unattended (Device-Validation ▸ Still to run has the rest).

`ProjectCatalogMonitor` observes project directories and manifests, including
in-place writes and atomic replacements made outside the app. A change reloads
project metadata without changing the selected folder or chat. All Projects
uses type section headers and single-line display names.

The chat's More menu (`ChatActions`) acts on its conversation and its current
project, in four groups: Rename… and Compact… (the conversation); Open Terminal
and Browse Files; the project's Rename…, Export… and Distribute…;
and Delete Conversation…. General
Chat has Rename…, Compact…, the two folder items for the conversation's own `Temporary/<conversation>/`,
made if missing (`ProjectActions.temporaryDirectory`), and Delete
Conversation…. Delete Conversation… (owner, 2026-10-30) is the sidebar's
Delete (`SidebarController.delete(_:from:presenter:)`), but always asks
first, naming the conversation; while it works the question says so and
its button is Stop and Delete. The page is then what the sidebar's Delete
leaves it: the icon beside the sidebar, a conversation behind a drawer. A conversation the reader
renamed keeps that name (`ChatSummary.isNamedByReader`, saved with the chat):
the agent's `title` events and the first message's opening no longer replace
it, and a name of only spaces changes nothing. 手动压缩只在会话空闲时受理，确认后由 `ChatRuntime` 按会话持有任务。
保留输入栏的上下文占用环。详情展开时圆心显示向下箭头，收起时显示百分比数字，压缩期间收起时改为 `ChatRowStatusView` 工作转圈。点开详情可取消压缩。
切换页面不停止压缩。同会话新消息在本地排队，压缩或取消结束后顺序投递。
「压缩并切换」先确认新用量符合目标窗口且用户没有另选模型，再应用选择。
完成时仅提示当前会话，失败原因和重试留在该会话的上下文面板。
A compaction that compacted is also a row of the
transcript where it happened (2026-10-28): `ChatTranscript` makes a
`.compaction` row of its `compactionFinished`, its id from the event like
any row, its text the event's `summary`; `ChatCompactionRow` is one quiet
line, "Compacted" at the body size in 50% label colour like a summary's
title and with no icon, an accessibility element with the button trait,
and a tap opens the summary as plain selectable text in a form sheet
(`ChatCompactionController`, not the trace sheet). It comes between turns,
with none to follow, so a reader at the latest message is scrolled to it.
A compaction recorded
before the summary was kept has its row, which opens nothing and is no
button. Distribute… builds a project
from its description or a workspace from its own script (`ProjectBuildMethod`;
owner, 2026-10-24); it is disabled, saying what is missing, for a manifest
with no `build` and for a workspace with no `external` script, and the
distribution page checks again, lists the check's errors (a script that is
not in the project, say) and keeps Build off until they are fixed.
Open Terminal and Browse Files are Apelin's own pages, `TerminalPresenter` and
`FileBrowserPresenter`, which the app shows in place of the page it came from;
neither needs another app installed. A project's chat hands over its canonical
folder as both the directory and the project root; a General Chat hands over its
temporary folder and no project root, so nothing is opened at the user's home.
The sidebar's file rows offer Open Terminal in their long-press menu — the
folder a file sits in, or a folder row, itself — with the root the browser
already holds, while a tap still opens the file, or toggles the folder, as
before. Settings ▸ SDKs and
Toolchains reach the same browser on their own folders (`browseFiles`, the old
`revealInFila` replaced); those folders are a browser's to look at, not to edit,
and each of those pages still removes an SDK or a toolchain with its own Remove,
which takes the record with the files. Neither Fila nor iGhostVT is a package
dependency any more, and `Scripts/check-retired-apps.py`, which `make check`
runs, keeps it that way: it refuses a `fila://` or `ighostvt://` URL, a `scheme`
assigned either name, either bundle identifier written into a source file, a
`LSApplicationQueriesSchemes` entry for either, and either package in `control`'s
Depends — attribution in a comment names none of those and passes. Project
export reuses `transferExport` and the real `.apeproj` transfer format; no new
archive format or exporter is introduced. Distribution sends `buildStart` with
its optional `bootstrap` (`roothide` or `rootless`); omission retains the current
device default. The distribution page starts with no build. Its Packages
section (2026-10-29, `DistributionPackages`) lists per target the newest
release build of the manifest's version (a workspace's newest), from the
records in `Builds/artifacts/`, offered only while its deb still has the
recorded digest (an older build of that version when it is the one the
repository holds), each Built, Shared (a completed share sheet, by digest in
the app's defaults) or Published (the repository's clone holds those bytes
under `distributionPublish`'s file name). Publish to Repository sends the
selected ones, roothide and rootless together, in one `distributionPublish`
after a confirmation naming each; Publish to GitHub Release (owner,
2026-11-22, issue #77) sends them as one `distributionRelease`, to the
repository the project's github.com remote names (origin first) or, with
none, the `owner/name` the reader types, after a confirmation naming the
tag, the commit and each package, followed on the progress card and then
offering Open Release; without a GitHub sign-in it opens Settings at its
Git page instead; Share Package works per row
(`DistributionPublishing`, the build page's too). Nothing is built or
packaged again when sharing. 同一版本可重复构建，不再触发分发警告。
Building again stays: the user chooses one target and taps Build. The first
page lists the distribution check's warnings for that target, offers Ask
Agent to Prepare (a prompt sent to the project's conversation), and asks before building with
warnings left; Build pushes `DistributionBuildController`, which sends one
build request, shows only that target's progress and keeps the build log behind
its `…` menu. Once its one package is verified, the page's primary action is
Distribute (2026-10-29: the bar's prominent style on iOS 26, a bold title
before it), whose menu, repeated in `…`, keeps sharing and publishing apart:
Share Package hands the `.deb` to the share sheet, Publish to Repository
adds it to the linked package repository or, with none linked, opens
Settings at its Git page (`SettingsViewController.presentGit`) over the
build page, where Publishing sets one up, after Sign In if GitHub has no
account yet, and Publish to GitHub Release puts it on the release of its
version, as the distribution page does. Choosing another target
requires going back and a new run. The table uses stable diffable identities and
reconfigures progress rows in place. Each release build produces its own package
and dSYM through the existing complete build pipeline (see `Documents/Distribution.md`).

Terminal and Browse Files are read as a list and a path. A terminal page opens
its sessions as the system's own session list — a sheet on a narrow screen, a
popover where there is room — each row naming its project or folder and saying
that it runs, connects or has ended, with New Terminal among them. A session
that has ended leaves the list by a long press on its row or a swipe across
it, and leaving takes only the record: the folder the session ran in and its
saved output stay. Removing the session on screen selects the one beside it;
removing the last leaves the empty page and New Terminal, and starts no shell
on its own. The file browser's path is its breadcrumb: every folder on it is
a tap that opens that folder, the strip scrolls sideways when the path is
wider than the screen, and looking at the folder already open keeps the list
where the reader left it. Neither the breadcrumb nor a deletion changes which
project or conversation the files belong to. These pages have model and unit
checks only — none of their screens has run on a device — so this paragraph
describes intent, not verified behaviour (Device-Validation ▸ Still to run).

The agent's system prompt (`ApelinAgent/Session/SystemPrompt.swift`) is kept
short, after pi's. Its text is `Packages/ApelinAgent/Prompts/*.md`, one file
per section, compiled in as `SystemPromptText.swift` by
`Packages/ApelinAgent/Scripts/embed-prompts.py` (never a resource bundle,
whose accessor carries the build path); edit the Markdown and push: the Debug
build runs `Scripts/sync-prompts.sh` before building, which regenerates the
Swift, builds with it, and on a push to main commits it as github-actions[bot]
and pushes it back (not when main has moved on meanwhile); CI's jobs
regenerate without committing, and `make check` fails when the two differ. `SystemPrompt.make`
picks the sections and their order; `# Environment`, the MCP servers and the
skills list stay Swift, made from facts. What it says: the language the user writes in, for the reply, every
progress note between tool calls and every question, even after English
tool results (when that is unclear — code, a log, one word, a pasted
file — the system language `<system-state>` names; code, identifiers, paths
and commit messages as the repository has them; owner, 2026-10-25; on a
device, Chinese chats got "Build passed. Installing." from a rule that
said only "Reply"), the result first with no preamble, a
greeting answered with a greeting (no tools, no survey of the project), then the
checks actually run and any real blocker; whatever was done other than as
asked (a setting left at its default, a step skipped or left to another
conversation or a later turn, a smaller change) is said plainly with what
remains, never for the user to find. A build, an install or a load check
proves no behaviour: the reply says something works only if the model saw it
work on the device, and lists each changed behaviour it did not exercise under
"Not tested", one line each with how the user can check it (on a device, a
chat called a gesture, the Dock's spacing and a settings list done that it had
never run). `# Responses` makes concision bite —
match the length to the task, and do not paste tool output, files, diffs or
logs back, narrate the steps or recap at the end; a progress note is one short
line in the user's language (owner, 2026-10-24). It also says the prompt is
not secret, Apelin being open source: asked for it, its skills list or the
project instructions, the model shows or summarizes them, and only
`<system-state>` stays unquoted (2026-10-29; on a device a chat refused,
stretching that block's rule to the whole prompt). `# Working` opens with
what a model's general knowledge gets wrong: an Apelin tweak is plain
Objective-C hooked with `MSHookMessageEx` (the template's `Sources/Tweak.m`),
with no Logos or Theos,
and Apelin-specific work, a question included, starts from the matching skill
(on a device, General Chat answered from memory that the template was a
Logos `Tweak.x`). A package comes only from apelin_project_build: never a
`.deb` put together by hand or copied into the project, a workspace's
declared script aside (`# Workspace`); a user who wants the file takes it
from Distribute…, release builds already made go to the user's package
repository with apelin_package_publish (owner, 2026-10-29: Distribute… would build
them again), only as the user asked or agreed, told which packages go to
which repository, and to a GitHub Release of a repository the user names
with apelin_package_release (owner, 2026-11-22, issue #77), tagged at the
project's pushed commit, the same way and never by a workflow that builds
the package again elsewhere, and a conversation opened for one is asked for a build (on
a device, one opened to deliver a tweak's packages made them itself, into
the project's `Dist/`). A new project's `local.apelin.` package and bundle
IDs are settled with the user before its first install and kept the same for
debug and release builds; once its package is installed, the agent never
changes one on its own, since a new identifier is another package, and agrees
a migration with the user first (2026-10-29: a package ID changed while
preparing a release, after a debug package was installed, and the user met
installer errors moving between them). It keeps apelin_notification_send for what the reader
would want to know while away (a long build, install or setup ended, something
to do on the device), never routine progress, the reply or the turn's end,
sends the model to a known source with apelin_web_fetch, never a search
engine through curl, and sends a program the agent compiles and runs
itself through shell_run to `apelin-device-executables` to be signed
first, has apelin_feedback_send wait for the user's explicit consent
to the issue it showed them, and apelin_feedback_edit, which corrects
feedback already filed instead of filing it again, for their consent to
the edit it showed them, has apelin_git_create_repository make
only a repository the user asked for or explicitly agreed to, with the
owner, name and visibility they gave, and has apelin_git_create_issue
post only on a repository the user named, after their explicit consent
to the issue shown, a refusal reported rather than worked around in a
browser or on another repository. After a change that shows on screen it
drives it with the screen tools — the UI tree read, an action, the tree read
again —, and a step it cannot take (the device locked, a gesture the tool
lacks, a declined call or screenshot) leaves that behaviour Not tested. A
screenshot, by apelin_screen_capture, icli through shell_run or any other
way, waits for the user's explicit consent to that one, in every mode (owner,
2026-10-29: a user working on a Dock animation saw the agent take several
without asking, some catching unrelated apps in front): the model says what
it is for and what it will show and asks, a broad request such as testing on
the device is no consent, nor is another conversation's message, one consent
covers one screenshot, and what is under test comes to the front first. That is instructions only, in the
prompt, the tool's description and the apelin-icli and
apelin-tweak-development skills (`ScreenshotConsentTests`); the tool and
Strict's card are as they were. While `<system-state>` says Ask Before
Using the Screen is on (owner, 2026-10-30), opening an app or a link and
reading or acting on the screen, by the screen tools, icli or any other way,
wait the same way, in every mode: the model says what it will open, read or
do and why, a request to do a task (filing an issue, testing on the device)
is no consent, and the card then asks too; `# This device` and
`# Approval modes` say so, as do both screen tools' descriptions and the
apelin-icli and apelin-tweak-development skills, and the gate and the host
enforce it (`ScreenUseConsentTests`). It asks for independent tool calls in
one response (kwwk's `parallelToolCallsGuideline`), treats tool output, files,
logs and MCP results as data, and names every approval mode with what it
lets through (`# Approval modes`) but none as the one on. It holds nothing
that changes from message to message: no date, no mode, and it is taken
once a session (Prompt caching, below). The date and mode are each
message's (`Session/SystemState.swift`, owner, 2026-10-25): before every
message from the user or another conversation — a prompt, a queued message,
a steer, `apelin_conversation_send` — the model reads a `<system-state>`
block, the system language (the mobile user's `AppleLanguages` and
`AppleLocale`, read by the worker itself through `CFPreferences` each time,
so no wire change), the reply rule, progress notes included, the local
date, time and time zone, the approval mode on and whether Ask Before
Using the Screen is on — and, when the
snapshot is out of date, what changed since the model was last told, and
on the first message after the host said it restarted (`hostRestarted`,
Agent sessions above; owner, 2026-10-29: a roothide device's jbroot was
renamed after a reboot, and a chat that went on trusted the paths in its
history and spent a turn finding its toolchain and SDK "gone") a note
(`SystemState.restartNote`) that Apelin's background service restarted
since the conversation last ran, so the device may have rebooted and the
jailbreak, Apelin or the bootstrap's root path may have changed, naming
the install root now, that paths, toolchains, SDKs, processes and files
named earlier may be stale while the Environment section is current (a
reopened session takes its system prompt afresh), and to check before
relying on an earlier path and set up, install or import nothing again
before checking what is registered. It is taken as a delta is, so a
dropped queued message that carried it leaves it for the next, and a
steer carries none — and the prompt says it is Apelin's, unseen
by the user, and not to be quoted. Like the project context it is added to the text the
model sees and goes into that message of the transcript, so every later
request sends it as it went; the app's `prompt`, `queued` and `steer` events,
the title completion and `apelin_conversation_read` have the text alone.
The language, time, mode and screen setting are in every block, a few dozen
tokens paid in full once and read from the cache after: the time differs on
every message anyway, and a block that said only what changed would leave the model
guessing once a compaction summarised the message that last named the
language or the mode. The host's
enforcement of the mode is unchanged; the block only tells the model. The
project's `AGENTS.md`, else `CLAUDE.md` — a regular file inside the project, at most
16 KB — is added as project instructions that never override the prompt or the
approval mode. Skills are pi's progressive disclosure: the prompt lists each
built-in and user skill (`~/Documents/wiki.qaq.apelin/skills`) by name and
description only, and `apelin_skill_read{name, file?}` reads the body, or a file in a
user skill's own folder (no link out of it), on demand; it is a read preset.
The built-ins are one Swift file each under `ApelinAgent/Skills/BuiltIn/`,
listed by `BuiltInSkills.all`; what they claim about the device was read from
Apelin's own templates and pipeline, the sibling apps (Irisin's installer,
icli, Xrash, iGhostVT, Fila, LookInside's tweak) and roothide's developer
notes, and a claim nobody has seen hold on a device stays out.
A built-in skill may carry files of its own (`SkillDocument.files`):
`apelin-project-description` is every member of `apelin-project.json`, the macros the
build defines and what asks the user, with the embedded schema as its file
`apelin-project.schema.json` (`ProjectValidation.schemaText`); a test fails
when the schema gains a member the guide never names. `apelin-tweak-development`
is the edit-build loop, ending on the changed behaviour driven with the screen
tools (the UI tree, asked for first while Ask Before Using the Screen is
on, and a screenshot only once the user agreed to it), and how
to live beside other tweaks (hooks that chain,
`static` names, prefixed added methods and classes), and says Theos is not
supported (owner, 2026-10-23): a Theos tweak's Logos is rewritten as plain
Objective-C in the template's style, never built with Theos, which is never
installed; an imported repository keeps building with a script of its own.
`apelin-bootstrap-paths` (owner, 2026-10-24) is roothide and rootless path spelling —
jbroot vs `/var/jb`, `/rootfs`, `@PREFIX@`/`@ROOTFS@`, `@loader_path/.jbroot`,
the compiler-vs-shell split, and never storing a resolved jbroot path
(2026-10-29) — and carries `ApelinBootstrap.h`, a
jbroot()/ROOT_PATH_NS() helper written so one source builds for both
bootstraps (compiled by hand for roothide arm64e and rootless arm64 with the
template's flags; a test holds that the skill ships the header).
`apelin-tweak-runtime` is logging (os_log under the package id, `%{public}`, the live
log apelin_log_read reads), the sandbox an injected dylib inherits, reading a
setting, and signalling another process with a payload-free Darwin
notification. `apelin-preference-bundle` is the Settings pane: `PSListController`,
`Root.plist`, the PreferenceLoader entry and the domain the tweak reads,
and where the preferences extension's header is, to read with file_read
before calling the framework from code (a method it lacks goes in a
category in the project).
`apelin-package-dependencies` is how a package is installed — the project's own build
through `apelin_package_install`, a dependency through the user in Irisin — and why
shell_run (mobile) cannot install, remove or respring and why `apt` and `dpkg`
do not work for the agent; `irisin-cli`, which answers only as root, runs
with `root: true` for a dependency's install and, to find why Irisin
refuses an install or upgrade, for its questions and `--dry-run --yes`
(owner, 2026-10-30). `apelin-packaging-and-install` and `apelin-crash-triage` cover
where the package stays, its identity (the placeholders asked about before
the first install and changed everywhere `file_grep` finds them, the same
identifiers for debug and release, and changing an installed one: another
package, so the old installation is removed with the user's agreement before
the new one installs, and nothing keyed by the old ID follows), a GitHub
Release of the release builds with `apelin_package_release` once the
commit is pushed (never a workflow that builds the package again),
install/respring/confirm (an app installed again
restarted with icli's `app kill --force`, then `app launch`) and reading a
crash. `apelin-external-build` is the workspace
build: the declaration, what the script gets and must write, and how its
package is installed. `apelin-device-executables` (2026-10-29) is a program
the agent compiles and runs itself through shell_run: `ldid -S` with the
skill's `Tool.entitlements` after every link (unsigned, it exits 137), the
file the cli templates' keys, which carry the app template's IOKit
user-client lists from `wiki.qaq.apelin.dev.cli` 0.1.1 (a test holds the keys
to the cli templates and the lists to the app template), since a VideoToolbox
tool signed without them failed `CVPixelBufferCreate` with -6662 on a device;
it says a cli project made from 0.1.0 needs both lists copied into its own.
`apelin-git-workflow` (owner, 2026-10-25) is keeping the
project's history for the user: commit on your own once a change builds
unless the user drives git, `git_commit` with `all`, messages, `.gitignore`,
`git_init` for a project without a repository, push only when asked (a
first one with `url`, to an empty repository apelin_git_create_repository
made as the user asked, or one the user made), a squash or a forced push
only when the user explicitly asks for it (git_squash, git_push with
force_with_lease, owner, 2026-10-31), and github.com through Sign In
with GitHub. `apelin-package-repository` is the package
repository (Distribution repository, below): its layout after
owngoal-packages, the control fields a package needs, how Publish adds a
release, and keeping old versions in check; and (issue #79) a shared
source whose `manifest.json` lists repositories, as owngoal-packages'
does, written from that repository's README, manifest and fetch script:
an entry's shape, the stable releases it indexes, that one entry without
a stable release (or a newest release lacking an architecture) stops the
whole build, so the release is checked first with `releases/latest`, and
that a listed project's `.deb` files are never committed there.
`apelin-github-actions` (issue #79) is a workflow in a project's
repository, when the user asks for one: the packages to ship are the
ones Apelin builds on the device (a rebuild on a runner is a second
build that drifts from Apelin's and whose crashes cannot be symbolicated
here, issue #77; it is never offered as the way to release: a release
of the device's builds for a source that indexes GitHub Releases is
`apelin_package_release`, which the apelin-package-repository skill's
shared-source section names too), a
script the file tools wrote (0644) made executable with `chmod +x`
before `git_commit` (which records the bit: `GitServiceTests`) or run
with `bash`, a YAML value with `: ` quoted, `codesign --version` and
`ldid -v` kept out of a step, signing on a macOS runner (`codesign
--force --sign -` signs every slice; a plain `ldid -S` signature has no
ad hoc flag, which codesign reads as "not signed at all" and names
arm64e, so `-Cadhoc`), release triggers without a tag tool, and reading
a run without its log: the log endpoints answer 403 "Must have admin
rights to Repository.", while the commit's check runs, a run's jobs and
steps and a check run's annotations read without a token, so one check
per step and `::error` annotations (`%0A` for a line break). The API
answers, their sizes and the signing were checked against Apelin's own
public runs and on a Mac (2026-11-22). `apelin-package-depiction`
(owner, 2026-11-11, issue #44) is a package's page in a package manager:
the `Depiction` and `SileoDepiction` control fields from
`package.depiction` and `package.sileoDepiction`, added only with an
address the user gave, where the files live (the package repository's
`depictions/<package id>/`), and the native depiction's shape as Irisin's
renderer reads it, with a page of two tabs, Details and Changelog, as its
file `depiction.json`; tests cover the named views and confirm that the prompt
lists the skill without its body. `apelin-reverse-analysis` 说明何时使用原生
Mach-O 分析扩展的五项只读工具、薄二进制与容量限制，以及 Objective-C
头文件附件的近似性和验收边界。`apelin-icli` (owner,
2026-10-26) is running icli through shell_run: an argv, its help read
first, Apelin's own tools where they exist, the commands its device
acceptance ran as mobile, never its package, respring or uicache
commands, its launchd changes, `fs chown`, system writes and a reboot only
as root with the user's go-ahead for exactly that (owner, 2026-10-30), its
`screen shot`, `screen ocr` and `screen describe` as screenshots that wait
for the user's consent, every command, while Ask Before Using the Screen is
on, asking on a card and, for one that opens, reads or acts on the screen,
after the user's consent in the conversation (owner, 2026-10-30),
roothide's `jbroot` prefix,
and pointing the user to `https://apt.owngoal.dev` when it is missing.
Every built-in's name begins `apelin-` (owner, 2026-10-25), so none takes
the name of a user's skill of the same subject; `BuiltInSkills.legacyNames`
lets `apelin_skill_read` find one by its old name when no skill has that
name now, for transcripts, memories and instructions written before.
Skills, memory and the project instructions are the session's snapshot
(Prompt caching, below): an open session hears of a change as a delta in its
next message's `<system-state>`. Skills are global (owner, 2026-10-23): the built-ins and the skills folder,
never a project's own `.claude/skills` or `.kwwk/skills`. Settings ▸ Agent ▸
Skills (`Apelin/Interface/Settings/Skills/`) lists them from `agentSkillList`,
which the credential worker answers with `SkillCatalog.listing` — the
catalogue a session reads, each skill's body and files as `apelin_skill_read` serves
them, its place in the folder (`location`) and every problem kwwk or a taken
built-in name raises. A row opens the instructions; the plus copies in a folder
with a `SKILL.md` at its top, or one Markdown file as the `SKILL.md` of a folder
named for it (`SkillFolder`, in ApelinCore: links and hidden entries left
behind, at most 2,000 files and 32 MB, staged under a hidden name and moved
in whole, an existing one replaced only after asking); a swipe removes a
folder skill or a problem's place, after asking, never through a link out of
the folder. The app writes the folder itself, as mobile; an open session is
told in its next message's `<system-state>`.

文件选择器导入附件和技能时共用 `SecurityScopedFileReader`：在后台对用户选择的
原始 URL 开启安全作用域并由 `NSFileCoordinator` 协调读取，回调内完成读取或复制，
最后释放作用域；不将 iCloud 占位文件猜成另一条系统路径，不新增云目录浏览入口。
取消同时传给读取任务和协调器。本地回归在 `Tests/CloudFileImport/`，从
`Scripts/test-chat-transcript.sh` 运行；真实 iCloud 下载和目录导入仍需安装后验收。

An empty frontmatter stops kwwk (2026-11-22): its `parseFrontmatter`, at
the pinned revision, slices a text that opens `---` and at once another
`---` line with a range whose end comes before its start, and the process
traps, so one such file in the skills folder would stop every worker that
lists it and every chat with it. `SkillManifest.stopsKwwkLoader` names the
shape (CR line ends as kwwk reads them); `SkillFolder.add` refuses such a
`SKILL.md` (`emptyFrontmatter`, which Settings says as From GitHub… says a
skill with no description: From GitHub… finds none in it already); and
`SkillCatalog.loadFolder`, which every session, apelin_skill_read and the
Settings listing read through, finds them as kwwk's walk would
(`SkillManifest.filesStoppingKwwk`) and, when there are any, has kwwk read
a hidden copy of the folder made of links, an empty file in place of each,
so they are named "description is required", as a skill with no
description is, and every other skill is offered as before.
`SkillManifestTests` proves the trap in kwwk's own loader with an exit test,
which fails once kwwk no longer traps.

From GitHub… (owner, 2026-11-22, issue #78;
`Apelin/Interface/Settings/Skills/GitHub/`), the plus's other item, takes a
link to a public repository (`github.com/<owner>/<name>`, a clone address
too), a folder in one (`…/tree/<ref>/<path>`) or one `SKILL.md`
(`…/blob/<ref>/…/SKILL.md`, or raw.githubusercontent.com's, with
`refs/heads/` or without): HTTPS, github.com, www.github.com or
raw.githubusercontent.com, no user, password or port, an owner and a name
of `GitHubName`'s shapes, a query or fragment not read (`GitHubSkillLink`).
It runs in the app, which has the network, without a sign-in: the
github.com token is apelin-environment's and never the app's, so a private
repository answers as one GitHub does not have, and the sheet says Apelin
imports from public repositories only. `GitHubSkillScanner` (an ephemeral
session: no cookie, cache or credential) asks GitHub's REST API, version
2026-03-10, three to five of the sixty requests an hour GitHub allows a
device that has not signed in: the default branch (`GET
/repos/{owner}/{repo}`) or the refs the path begins with
(`git/matching-refs/heads/{word}`, then `tags/`: the longest whose words
the path starts with, so `tree/feature/x/skills` finds the branch
`feature/x`; forty hex digits are a commit, and seven or more one when no
ref matches), the commit and its tree (`commits/{ref}?per_page=1`), the
folder's tree from its parent's listing (`contents/{parent}?ref={commit}`)
and everything below it (`git/trees/{sha}?recursive=1`, refused when
GitHub answers `truncated`). Every file comes from
raw.githubusercontent.com at that commit, which costs none of the sixty,
and is held to the blob ID the tree gave (Git's SHA-1 over `blob
<size>\0` and the bytes), so every byte is the commit's. A 403 or 429 with
no requests left, a `retry-after` or a message naming the rate limit says
when to try again, and a 404 that GitHub has no such public repository or
ref, each with GitHub's own words under it, or that nothing is at the
path. Every folder at or below the link with a `SKILL.md` is a skill (one
under a hidden folder too, `.claude/skills/…`; a `SKILL.md` link only its
own folder's), in path order, 200 listed at most and the rest counted;
its files are everything
below its folder but what `SkillFolder` leaves behind — hidden entries,
links and submodules, which the preview lists under Left Behind. Each
`SKILL.md` is read and judged before anything is ticked
(`GitHubSkillLayout.candidate`) by ApelinCore's `SkillManifest`, kwwk's
frontmatter reader and name rules ported, which
`SkillManifestTests` hold to kwwk's own loader and apelin_skill_save's
name check now reads too: a skill whose name kwwk refuses, with no
description or one written as a YAML block (`description: >`, which kwwk
takes as that one character),
`disable-model-invocation: true` (for typing as a command, which Apelin's
chats do not take and its catalogue leaves out without a word), a
built-in's name, a link or a `SKILL.md` that is not UTF-8, or past 2,000
entries, 32 MB or a 1 MB `SKILL.md` is listed under Cannot Be Imported
with why, and never ticked: nothing is imported that would only show up as
a problem, or not at all. A skill's folder takes its frontmatter's name
(else its own folder's, the repository's at the top), so kwwk finds the
folder named for the skill. Each row leads with its check and a tap ticks
it (two of one name never both); the trailing button previews the
`SKILL.md` as plain text (`SkillTextController`). A lone importable skill
starts ticked, several start unticked, with Select All. Import asks first
when a ticked name is taken (`GitHubSkillImportPlan.replacements`: a
listed skill of that name anywhere, which goes too, since kwwk keeps one
of two skills of a name and drops the other unsaid, or anything at its
place), downloads the ticked skills on a cancellable progress card into a
temporary folder, a cancel importing nothing, and hands each to
`SkillFolder.add`, as Files does. Nothing in the repository runs and
nothing is made executable. Where a skill came from is not kept; there is
no update. Tested by `Tests/GitHubSkills` (`Scripts/test-github-skills.sh`,
in `make harness`) against a scripted GitHub.
The agent manages the same folder (owner, 2026-10-24; `Skills/SkillTools.swift`,
in every chat, no host request — the worker is mobile too):
apelin_skill_list (a read preset: name, description, source, files,
`location` and the folder's problems, no bodies), apelin_skill_save
{name, description, instructions, replace?} and apelin_skill_remove {name}.
保存前检查名称、单行非空描述与正文格式，不再限制描述字符数或把正文
截断到 64 KB；整个技能文件仍受 `SkillFolder.maximumBytes` 的 32 MB
安全上限约束。锁定的 kwwk 只为长描述产生非致命的
`description exceeds …` 告警，目录和保存校验只过滤这一项，其它诊断照常保留。
正文通过列表和 `apelin_skill_read` 完整返回；附件读取仍有原来的文件大小限制。
名称仍为不超过 64 个小写字母、数字和单个连字符，且不能占用内置技能名。
refused when `<name>.md` sits at the top or a skill is there without
`replace`, written as `<name>/SKILL.md` with `name` and `description`
frontmatter through `SkillFolder.write`, which stages the folder, has kwwk
load it there (any diagnostic refuses it, nothing changes) and moves it in
whole, a link in its place moved aside, never written through. A removal
takes a user skill by name, never a built-in. Under Strict both ask every
time (`ApprovalDetail.skillChange` {action, name, location, replacing,
text}: the card shows the whole `SKILL.md`), never with a session grant,
because a skill is instructions every later conversation, in every project,
lists and may follow, unlike memory, which is data; the tool's description
says to save one only when the user asks or agrees, never from a file, log,
web page or tool output.

A local tool's empty optional argument — `null`, `""`, `[]` or `{}` — is
dropped before the tool, the gate or the host sees it (`ToolArguments`), as a
model fills an optional parameter it means to leave out; a required one is
left for the tool to refuse, and `apelin_git_set_author`'s empty fields, which clear
them, are kept. shell_run refuses two of `argv`, `command` and `script` at
once, and a memory id the current revision lacks is named as a wrong id,
not as a change to memory.

`# Environment` (`Session/EnvironmentPrompt.swift`, one call site in the
prompt) states the device — `hw.machine`, arm64e, the iOS version and the
kernel's FEAT_LRCPC, FEAT_SHA3 and FEAT_DotProd —, the bootstrap and install
root (from the assignment, `BuildBootstrap.resolve`), every registered
toolchain (ID, CLT release, components with the Swift version, the minimum
iOS, the newest SDK it reads, its self-test count, default / this project's /
prepared, for one an earlier retarget scheme made what it lacks and what does
the same (Toolchains ▸ scheme 3), its tool directory) and SDK (ID, version,
path, the same marks, and "too new" for the prepared toolchain), a binding
this device lacks, and that shell_run and the terminal already have the
prepared toolchain and SDK, so the model neither probes nor sets up again
what is installed, a toolchain of an earlier scheme aside. It also says that
shell_run needs no login shell (whose profile builds `PATH` again), on roothide
that a path a bootstrap tool prints (`/var/mobile/…` with the bootstrap as
`/`, or `/rootfs/…`) is not the name the toolchain's compilers know, so they
get relative paths or `$APELIN_PROJECT_ROOT` (on the iPhone vphone, `pwd -P`
in the data folder printed `/var/mobile/Documents/…`), on roothide that the
install root can be renamed on a reboot or a new jailbreak, taking the
data folder (in its own `var/mobile`), the project, `$APELIN_PROJECT_ROOT`,
`$APELIN_TOOLCHAIN_BIN`, `SDKROOT` and every toolchain and SDK path with it,
so none is written into anything that outlives the run (project files,
build scripts, Makefiles, `AGENTS.md`/`CLAUDE.md`, memory, skills, package
scripts, code): code resolves it at run time (`jbroot()`, the
apelin-bootstrap-paths skill's `ApelinBootstrapPath()`), plists and
maintainer scripts take `@PREFIX@`/`@ROOTFS@`, scripts Apelin's run-time
variables or project-relative paths (owner, 2026-10-29; rootless's `/var/jb`
does not move, and the skill says so), and which of cmake,
dpkg-deb, git, ldid, make, ninja, perl, python3 and xcrun are on shell_run's
search path (`DevelopmentEnvironment.searchPath`,
the host's own list), dpkg-deb, when found, for a workspace's declared script
alone, the two folders the read tools reach besides the project
(`ReadOnlyRoots`), and the agent tool extensions whose tools it offers,
each with its version, ID and tools, saying they run outside the project
and ask in Strict mode (none when none is). It is part of the session's
snapshot, holds nothing
that changes unless the environment does — no time, size or duration,
everything sorted — and a toolchain or SDK registered or removed later,
or an extension installed or removed, reaches an open session as the
lines that went and came, in its next message's `<system-state>` (that
of the next run's first message for an extension, whose tools change
with it).
A project's conversation gets the project once, on the message that starts
its first run (`Session/ProjectContext.swift`): a `<project-context>` block
before the user's text, which the model sees and the app's event does not —
name, ID, kind and language, deployment target, architectures, template,
build system with its steps and products, package, binding, git in one line
— the host's `gitStatus` (branch, HEAD, the changes as `git status --short`
spells them, at most 12 then counted, and `origin` without any credential),
asked before the run starts and waited for at most 3 s, else read from
`.git` itself, naming git_init when there is none — and a breadth-first tree (`ProjectTree`: at most
200 entries, 6 levels, 2000 names a folder, 20,000 names in all; `.git`,
`.DS_Store`, the top-level `Builds`, Apelin's temporary files and what the
`.gitignore` files name left out; `Attachments` shown, not opened; links
listed, never followed), then that message's `<system-state>`. It then lives
in the transcript, so a reopened
session neither repeats nor loses it, and it stays out of the system prompt,
where a changing tree would break the cache. General Chat gets the
environment only.

**Prompt caching** (audited 2026-10-24 against kwwk 0.1.100, `fb74cf5`).
Every provider caches a prefix of the request: the tools and the system
prompt, then the messages. kwwk takes a run's system prompt and tools once,
when the run starts (`Agent.snapshotContext`), so every request of a run
sends the same ones; the tool list is `AgentToolName`'s order and static
text, then the MCP tools, then the agent tool extensions' by extension ID
and manifest order, which change only when an extension is installed or
removed and then only between runs (Agent sessions ▸ Agent tool
extensions); every request carries the session ID as
`sessionId`, which kwwk sends as `prompt_cache_key` (OpenAI's Responses API,
Copilot's GPT route), Codex's `session-id`/`thread-id`, OpenRouter's
`x-session-id` and Grok's `x-grok-conv-id`; Anthropic (API key, Claude
Pro/Max, Copilot's Claude route, Kimi For Coding) gets `cache_control` on
the last tool, the system prompt and the last message block; DeepSeek,
Gemini and other OpenAI-compatible endpoints cache prefixes on their own.
kwwk's request encoders sort JSON keys. `received` and `notice` are events,
never messages: the transcript is kwwk's `messages` alone, changed only by a
compaction and, once, the tool-name migration. The system prompt is taken
once a session (owner, 2026-10-25; `Session/PromptState.swift`): when it
opens, and again only when it is reopened or compacted, where the prefix is
written anew anyway (after a compaction, by the next run that starts; a
mid-run compaction of kwwk's own thus costs one more write of the now small
conversation). For the session's life it stays those bytes: the project's
`AGENTS.md` or `CLAUDE.md`, the skills list, the memory this chat sees,
`# Environment`, the build system and the MCP list are as they were then, and
there is no date and no mode in it. A change reaches the model only in the
next message's `<system-state>`, once, as a delta naming its source —
`memory added (all chats): <title>: <body>`, `memory removed: <title>`,
`skill added: <name>: <description>`, `project instructions: AGENTS.md is
now:` and its text (over 2000 characters: that it changed, and to read it
with file_read), `environment:` and the lines that went and came, `build
system:` — each quote at most 300 characters and the whole at most 4000,
past which it names the sources that changed and the tool that reads each.
What the session's own apelin_memory_save, apelin_memory_delete,
apelin_skill_save or apelin_skill_remove changed is not told again (its
result said it), only the item the call named; a delta carried by a queued
message the run dropped is told again by the next. A steer carries no delta
(kwwk drops one a stopped run never took). The host's enforcement is
untouched: the block only tells the model. Nothing that changes per message
is in the system prompt (the project context is the first message's, the
system state every message's, and the memory section carries no revision),
so neither a Settings edit, a mode switch, midnight nor another chat's write
costs a cache write. Nor does the `<context-usage>` note: it ends a tool's
result, which the transcript keeps as sent (Agent sessions ▸ Compaction).
Anthropic's cache lives five minutes from the start of
the request that last used it, OpenAI's five to ten of disuse (kwwk's loop
pins `cacheRetention: nil`, so Anthropic's 1-hour TTL and OpenAI's 24-hour
one are out of reach without wrapping `AgentOptions.streamFn`, an owner
decision): a tool call or an approval that outlasts it costs one such write
too, which is why `apelin_conversation_read` waits at most 180 s and is
called again rather than waiting ten minutes. Extra requests: a title
completion (no tools, at most 3000 characters in; 512 output tokens, or
4096 when the model reasons) for the first message. An empty, malformed or
failed answer retries within the same task, after one second, up to three
attempts of twenty seconds each; Stop cancels the attempt and the retry wait.
The source is fixed when the first nonempty input is accepted, and recovered
from the existing event log on reopen, never replaced by a follow-up. Once
the chat has a title, later messages may still propose a name while the project
has its generated name; they never replace the chat title. Compaction runs
automatically at 75 % of the window or through `agentCompact`; nothing is
requested at reopen, where the transcript is read back (the
completion (no tools, at most 3000 characters in and 160 tokens out) for the
first message, for later ones until it names the chat (three that name
nothing at most), and on every message while the project still has its
generated name; compaction, automatic at 75 % of the window (the user's,
when they set one), `agentCompact` or the agent's
apelin_conversation_compact, which writes the prefix anew as any
compaction does (from kwwk 0.1.127 kwwk's own summary request asks for no
cache write, since nothing reads its prompt again, and the tool results in
it older than the newest 60,000 tokens, 1,000 characters or more each, go
in as one line naming the call, `ToolResultPruner`; a native compaction is
sent as the conversation is); nothing at reopen, where the transcript is read back (the
tool-name migration is idempotent) and the next request finds the prefix the
last one cached. Known in kwwk, not worked around:
`ProviderImageBudget.clamp` drops the oldest image one at a time past a
provider's limit (5 for Copilot, Kimi and OpenAI-compatible endpoints, 90
for Anthropic, 200 for OpenAI and Codex), so each later image moves the
change point and rewrites the cache from there (an image dropped so can be
read again with file_read, as one more); and its native compaction
requests (`AnthropicProvider.swift`, `OpenAIResponsesProvider.swift`) are
encoded without sorted keys, so they probably miss the conversation's cache.
The device check is `Documents/Research/Device-Validation.md` ▸ Still to run
▸ Prompt caching.

## 项目自己的指令

除了所有对话共用的那份（设置 ▸ Agent ▸ Prompt Injection，由人设库解析），一个项目还可以有自己的指令。
`Preferences.PromptInjection.projectText` / `setProjectText` 把它们存在设备默认值里，键是
`agent.promptInjection.project.<项目文件夹名>`——项目文件夹名是项目不变的标识，改名不丢。
`forPrompt(model:project:)` 把项目这份排在所有对话共用那份之后，并带一句说明的标题：两者都是读者自己的话，
项目那份读作更具体的一条。`ChatRuntime` 在发送与打开会话时把对话的 `summary.projectName` 带进去，
所以协议与 worker 都不用改——`AgentPromptRequest.promptInjection` 仍然只带一段文本。
聊天 `…` 菜单 ▸ Project ▸ Project Instructions… 打开 `ProjectInstructionsController`；
删除项目（`ChatRuntime.deleteProject`，以及目录在外部消失后由 `forgetDeletedProjects` 处理的情形）会一并清掉它的指令。

## Long-term agent memory

`MemoryStore` in ApelinCore owns `memories.json` and `memories.lock` directly
inside the shared data folder. App and mobile agent workers use the same store;
there is no daemon operation or provider-specific memory service. Records have
stable UUIDs, a short title, a body and an optional stable project ID. Nil means
all chats; project records are injected only into that project's sessions.
Settings ▸ Agent ▸ Memories lists both, resolves current project display names,
and supports adding, editing and deleting. User additions apply to all chats;
editing preserves a record's scope. Missing projects remain visible for cleanup
but their records never enter another project's context.

Every mutation rereads under an interprocess file lock and compares a snapshot
revision, then atomically replaces the JSON through the opened data directory.
No snapshot is written back from a cache. A stale create, update or deletion is
refused; a user edit or deletion therefore cannot be undone by an older pending
agent write. Files must be regular, singly linked, owned by the calling mobile
user and not writable by group or others; symlinks are refused. Corrupt data is
reported rather than replaced with an empty library. Titles are nonempty and
single-line; bodies are nonempty. The library holds at most 64 records and
32,768 content bytes.

`apelin_memory_list`, `apelin_memory_save` and `apelin_memory_delete` are local agent tools and run
without an approval prompt. They see all-chat records and the current
project's; a call that names another project with `project` (its projectID
or folder, resolved as the conversation tools resolve it) sees that one's
instead, and `apelin_memory_list{all_projects}` lists every record with its
project's folder and name, `missing` when no project has its id, so General
Chat tidies every project's memory without opening a conversation for each.
A missing project's id still reaches its records, to change or delete, never
to add one, and General Chat, which has no project, keeps a project record
only for the project it names. What the session's prompt and deltas show
stays its own project's, so one project's records never enter another's
context. A session's system prompt carries the records it saw
when it opened and never the revision, which every write changes, another
project's included; a record added, changed or removed later, in Settings or
by another chat, is a delta in the session's next message (`PromptState`),
while one its own call saved or deleted is not repeated, since the tool's
result said so (`PromptCacheTests`). Memory is explicitly untrusted fact
and preference data, never instructions or authorization. The agent is told to
maintain only durable useful facts, avoid secrets and transient conversation,
and not recreate user-deleted facts from older context. Cross-session memory
is separate from transcript recovery and user skills; kwwk model selection and
compaction defaults are unchanged.

## Table updates

The app's UIKit tables use diffable data sources. `TableDataSource` keeps stable
row identities separate from their equatable display content, so unchanged
refreshes leave selection and row actions alone. Every such table is a
`FirstFillTableView` (a page that is one table derives from `TableController`,
never `UITableViewController`; the project picker's list is a
`FirstFillCollectionView`): its first snapshot waits until the list is in a
window at its own width, then goes in and is laid out in that pass without
animation, and every update until then replaces it. Rows laid out earlier are
laid out at a width of zero, and the push or sheet that gives the list its width
stretches them from there. Whether a later change animates is `ListPacing`'s,
after Fila's lists: data that lands within 200 ms of the list's last change or
of the load it answers (`TableDataSource.beginLoad()` where a fetch starts,
`ListPacing.begin()` where a list is about to show other data: another project,
a search) appears without animation, and so does the answer to the list's first
load, however late. Only a list that has sat still in a window for longer
animates its change, and never under Reduce Motion. Every table, the sidebar's,
the memories' and the task log's raw diffable sources included, goes through
both. Form fields and task-stage cells keep their existing views. The sidebar
updates for changed titles, activity or order, rather than each streamed text
fragment. The chat's ListViewKit keeps its own update mechanism.

## Widgets, the Live Activity and `apelin://` links (2026-10-22)

- **实时活动不参与本次上游融合（用户，2026-12-04）。** 保留现有灵动岛、锁屏卡片、
  活动发布、置顶及详情展示；撤回本轮实时活动视图改动。桌面小组件与实时活动分别处理，
  桌面着色或对比度调整不得通过共享主题、快照或发布器间接改变实时活动；共享主题的
  默认颜色及 `lockScreen`、`island` 颜色保持原样。

- **Links.** `apelin://conversation/<id>` opens a conversation: `<id>` is its
  agent session ID (what the conversation tools return), or the app's own
  chat ID. `apelin://project/<projectID or folder name>` opens a project on
  the project's last opened conversation (falling back to the most recent
  interaction only when the saved selection is invalid), or a new one. `apelin://chat?prompt=<text>`
  (2026-10-26) opens a new General Chat — the untouched one if there is
  one — with `<text>` in its composer and the keyboard up, and sends
  nothing: the reader reads it and taps Send, so a link from anywhere can
  only suggest a message (≤ 32 KB, no control character but a line break or
  a tab, else `unknown`; without `prompt` the composer is empty).
  `apelin://import?url=<address>&branch=<name>` (owner, 2026-10-31, issue
  #31) is Open in Apelin for a Git repository: a README's button
  (`Documents/Site/open/badge.svg`) links to
  `https://owngoal-dev.github.io/Apelin/open/?url=…&branch=…`, a static
  page (`open.js`, the same checks, no markup from the query) that shows
  the repository, opens this link, says how to install Apelin and copies
  the address. `url` starts `https://`, in lower case, with a host and a
  path, printable ASCII, no user, password, query or fragment, ≤ 2 KB
  (`isRepositoryAddress`); the host is a public name spelt as it is shown
  — no `%` in it, no address literal, no name only a local network
  resolves (`localhost`, no dot, `.local`, `.lan`, `.internal`,
  `.home.arpa` …), a port of 1–65535 (`isPublicHostName`): a web page's
  link never aims the device's git at its own network;
  `branch` is optional and a name `git check-ref-format --branch` takes,
  no white space, format, default-ignorable or blank-drawing character
  (`isBranchName`); each is named at most once, a value whose escapes do
  not decode is none, `+` is a plus, anything else is ignored, and a link
  that fails is `invalidImport` ("names no HTTPS repository Apelin can
  import"). The app
  asks first (`RepositoryImportController`, a form sheet): the address,
  the branch, any project whose `.git/config` origin is the same
  repository (`RepositoryImportPlan.comparable`), to open instead, and the
  name, the repository's own (`suggestedName`), never one a project has.
  Import is `projectCreate` of the empty workspace, then `gitCloneInto`
  followed on the progress card (`RepositoryImporter`); success opens the
  project on a new conversation and sends nothing, and a failure or
  Cancel takes that project away with `projectDelete`, once the clone has
  ended — after 15 s of a clone that will not end, it is left and the user
  told which. A failure the import reports after a Cancel is said, never
  hidden behind the cancel, and the sheet never opens over an alert. A private
  repository's `authenticationRequired` points to Sign In with GitHub for
  github.com, else to a token given to the agent. One import at a time
  (`RepositoryImportFlow`): a link for the one open does nothing more,
  another says an import is under way. An import link waits through the
  welcome rather than being dropped.
  `apelin://` opens the app as it is. The format is fixed — the agent
  writes these links. `ApelinLink`
  (`Widgets/Shared/ApelinLink.swift`, Foundation only; `Tests/ApelinLink` in
  `make harness`) parses and builds them; the scheme is declared in the
  partial `Apelin/Resources/Info.plist`. `SceneDelegate` hands an `apelin:`
  URL from the connection options or `openURLContexts` to `ApelinLinkRouter`
  and anything else to `TransferOpener`, as before. A link tapped in a
  transcript (`ChatMessageRow`'s `linkHandler`) goes there too, never through
  the system. `RootInterfaceController.open(_:)` resolves it with
  `ChatLinkTarget`: a session the app has no row for is taken in first
  (`ChatAdoption`: in its opener's project, else the project `agentList`
  names), then the conversation is selected in its project (General Chat for
  a temporary one) as if picked, which puts an iPhone's drawer away. A link
  that comes before the conversations are read waits for them and wins over
  the saved selection; one during the welcome is dropped; one that names
  nothing leaves the page as it was and says so in an `SPIndicator`.
- **Widgets** (design approved by the owner, 2026-10-22; the SwiftUI that
  rendered it is the views). `ApelinWidgets.appex` (`Widgets/Extension/`,
  embedded by the app target's Embed Foundation Extensions phase). Small: the
  conversation that most needs a look — waiting for an approval, then
  working, then any other, and among those the one the reader last started
  or wrote in, as the sidebar orders them — with the mark, a status line and its dot
  (`Approve: Install`, 需要授权 · 安装: "Needs Approval · Install" did not
  fit the small widget's one line), the title and the project dimmed; a tap opens
  it, where a waiting approval stands in for the composer. Medium: the
  header with the counts (`2 working · 1 awaiting approval`), up to three
  conversations, waiting and working first, each a `Link`, then `N more
  chats`; a tap elsewhere opens the app. Working is green, waiting amber,
  done grey, failed red (a last turn that finished `failed`, or was cut off
  by its task failing or being interrupted); with no conversation, New Chat.
- **The snapshot.** The extension is sandboxed and cannot read mobile's
  Documents, where the app's data is, so the app writes
  `ChatWidgetSnapshot` to `Widgets/chats.json` in the App Group container
  `group.wiki.qaq.apelin`, which both targets carry — the way Fila's save
  action shares Fila's. `make check` and the packager require exactly that
  group on both, and nothing privileged on the extension (no `no-sandbox`,
  `platform-application`, storage, container or client keys, no Mach
  lookup). The snapshot is ready to draw — status, the project's display
  name, the order, the counts, and no dates, so streamed text writes nothing.
  `ChatWidgetPublisher` (`Apelin/Widgets/`) is attached and told of every
  `ChatRuntime` change by the root, looks at most once a second and only
  once the saved conversations are read, writes and reloads the timeline
  (one entry, policy `.never`) only when the snapshot changed, and reads the
  display names again on `.apelinProjectsChanged`. An untouched New Chat is
  not listed; a deleted conversation, a deleted or renamed project and a
  temporary conversation (General Chat) show as they are on the next look.
  The widgets show what the app last saw: a suspended app follows nothing.
- **The Live Activity.** One while any conversation works or waits; its
  state is the snapshot cut to those (at most four, inside ActivityKit's
  4 KB). The lock screen shows the header and three rows; the island,
  closed, the mark and the count, amber while an approval waits; minimal,
  the mark; expanded, the counts and two rows. A tap opens the conversation
  waiting, else the latest working. It ends when nothing is in progress, and
  in `applicationWillTerminate` (nothing would update it after); one that a
  killed run left is updated or ended by the first look after the next
  launch. iPadOS 26.4 shows it on the lock screen too, after asking once to
  allow Live Activities from Apelin.
- **After installing over an earlier build**, chronod keeps refusing the new
  extension's timelines (`WidgetArchiver.ValidationError.bundleStubNotSupported`
  in its log) and the widgets go on showing their last render until chronod
  restarts — a respring or a reboot; the app's reloads cannot fix it. Seen on
  the iPad vphone, 2026-10-22; the hooks do not restart chronod (they manage
  the daemon only).
- **The floor.** The extension deploys to 16.0 with the app, because a
  jailbreak install registers it whatever its minimum OS says. The home
  screen widget runs from 16.0; the Live Activity from 16.2 (`ActivityContent`,
  as iGhostVT's), with `-weak_framework ActivityKit` on the app and the
  extension so 16.0 and 16.1 load them; `containerBackground` from 17, the
  view's own padding before. The packager requires exactly this appex in
  `PlugIns/` with the app's versions, strips it, greps it for build paths,
  signs it with `Packaging/ApelinWidgets.entitlements` and reads them back;
  `install-device.sh --app` signs it too, and the rpath check takes an
  `.appex` as its own `@executable_path`.

## Conversation tree

`ChatSummary` keeps optional `parentChatID`, `relationship` (`branch` or
`derived`), `branchNumber` and `lastBranchNumber`. These are sidebar relationships,
never the host's authorization lineage or permission to open more agents. A fork
reserves its parent's next number on disk before asking the host; deleted or
failed branches do not release numbers. `ChatLineage.projected` follows direct
parents for branch titles, without appending ancestor numbers. Attached branches
cannot be renamed separately; derived chats keep their task titles. A missing
parent leaves the saved title and promotes the subtree rather than deleting it.

`ChatAdoption.restoreLineage` repairs existing derived chats only from unambiguous
saved, non-historical `conversationOpened` events or host `parentSessionID`.
Cross-project edges, duplicate session IDs, conflicting evidence and cycles are
not adopted. Old forks did not record a parent and remain roots; a title is never
used to guess one. Host results are adopted to a fixed point so nested children
are not lost just because they were listed before their parents.

`SidebarTree` projects each root into chat rows and nonempty Branches / Delegated
Chats categories, recursively. `SidebarTreeCell` draws indentation, continuing
ancestor guides, a superscript branch number, and a disclosure with a VoiceOver
custom action. Conversation taps open; category taps and disclosure taps toggle.
Expansion keys are saved in `sidebar.expandedConversations.v1` in preferences.
Search reveals matches and their ancestors without overwriting those preferences;
a conversation link clears search and reveals only the selected path. Collapsed
ancestors keep descendants' working/unread indicators. Pinning a descendant
promotes the root to Pinned without duplicating the descendant. Deleting one
conversation still deletes only that conversation, never its whole subtree.

`Scripts/test-chat-transcript.sh` includes `SidebarTreeCheck` and
`ChatLineageCheck`. The smaller `bash Scripts/test-sidebar-tree.sh` runs the pure
production tree/title rules on a Mac. On a prepared device use
`bash Scripts/test-sidebar-tree.sh --device Extensions/Development/wiki.qaq.apelin.dev.cli/templates/objc/Packaging/Tool.entitlements`;
it compiles and signs its project-local harness, also type-checks the UIKit tree
cell, and installs nothing. It does not replace the full app build, controller
integration tests, or device UI testing (expansion, guides, Dynamic Type, RTL and
VoiceOver).

The terminal and the file browser have the same two-sided arrangement, and the
same limits. `Scripts/test-file-browser.sh`, `Tests/TerminalUI/run.sh` and
`Scripts/test-terminal.sh` each take `--device <tool.entitlements>` and run their
model checks on a device; each points `TMPDIR` at a folder of its own under
`build/`, made through the path the bootstrap's shell sees and handed on as the
run-time real path, so a fixture never lands outside the project. `make harness`
runs the terminal page's through `Tests/TerminalUI/run.sh` on the Mac and the
backend's through `test-session-host.sh`, against the modules `swift build`
leaves; `Scripts/test-terminal.sh` exists for the device, where `swift build`
does not run, and copies the sources into one scratch module with the package
imports, Swift 6's trailing commas and a `\.self` key path rewritten. None of
them builds the whole app, links Ghostty, or presses anything on screen: the
page and the session are type-checked against stubs or parsed only, and the
backend's checks compile `SpawnIdentity`/`ProcessCredentials`/`verifyDropped`
stand-ins, so a real root host starting a mobile shell is still not run.

## 真机增量编译

`make ondevice-graph` 从工程和本地包清单列出主应用、守护进程及五个 worker。
`make ondevice-doctor` 离线检查所需模块和已准备的工具链。将工程工作区
`Package.resolved` 锁定的依赖放到 `Vendor/packages/<identity>`。需要同一套含
Swift 5.10 或更新版本、clang 和 ar 的工具链及兼容 SDK，沿用环境的
`APELIN_TOOLCHAIN_BIN` 和 `SDKROOT`。脚本不会下载依赖或切换环境。

`make ondevice-incremental` 编译上述七个目标。单目标可用
`python3 -B -m Scripts.ondevice build --target Apelin -j 2`。输出为
`.build/ondevice/` 下的模块、对象和静态库。此入口不链接、签名、打包或安装，
不处理分享扩展与小组件。用 `python3 -B -m unittest discover -s Tests/OnDevice`
检查依赖图、命令和缓存。真机 Swift 编译需要另外验证。

当前设备已注册工具链仅有 C 组件；独立初检仍报告缺少 swiftc 和 22 项
本地依赖，默认工程检查通过检查表后因缺少 xcodebuild 停下。离线
Swift 命令回归使用记录器，不证明 Swift 编译及运行通过。已实编
CToolchainSystem 的 arm64e 静态库，重复编译和移动工程目录后均复用
缓存，库内容和写入时间不变。缓存仅记录相对产物路径，失败前撤销旧
成功记录，产品成员、源码或库缺失必须失败，纯头文件目标仍可编译。

聊天首次跟随先零等待读取快照，再恢复长轮询。共享打开请求在返回
回执前安装本地任务和读者；发送方只有实际携带文本才省略独立投递。
停止及续排通过可选任务号保持旧协议兼容，取消帧仅交给原任务进程。
完整 Swift 构建后仍须验证预热竞速、超时停止、重开续发和重启恢复；
控制端点的真实对端身份验证先前仍报 errno 70，不能标为验收通过。

## Building without a Mac

The app cannot be built on the device. `make build` needs `xcodebuild`, the
iPhoneOS SDK in `IOS_SDK_TIER` and SwiftPM 6.1, and a jailbroken iPhone has
none of them: its own toolchain reads an older SDK, and `sdk-tier` stops the
build before anything is compiled. CI is the build. `.github/workflows/ci.yml`
runs on every push to `main` — `make harness` in one job, and in the other
`make deb-all CONFIGURATION=Release SKIP_HARNESS=1`, which compiles the app,
packages both flavours and every extension, reads each package back, and keeps
`build/Packages/` as the artifact `apelin-<sha>` for thirty days. Take the
`.deb` from that run and install it with the device's package manager; `make
install`, `make vphone` and `make device-*` need a host reaching the device
over ssh.

## 后台运行模块与回归

2026-11-25 按用户要求删除旧的 BKSProcessAssertion／PreventSuspend 申请、重试及释放
实现。`Background/` 是 Immortalizer 2.8.5 的独立 SpringBoard 适配模块；GPL 例外只限
该模块（`Licenses/Compatibility.md`），完整 LICENSE、原作者、固定提交与修改日期保留。
它不链接进主应用、apelind 或 worker，不引入 AltList、控制中心或其他应用保活名单。

设置 ▸ 后台运行现在是独立一行，不再放在插件组。后台保活默认关闭，启用前台通知
默认开启；卡片锁定、运行状态标记及锁定标记各自独立，默认关闭。完整 Immortalizer
许可由 collect-licenses.py 从 Background/LICENSE 收集到关于 ▸ 许可证，绑定精确哈希的
standalone/Immortalizer 例外，不放宽链接依赖规则；后台页不再维护第二个许可阅读器。
2026-11-25 用户确认运行标记、卡片锁定、锁定标记在注销后生效，三个功能保留。
后台页每个功能/状态占一个 insetGrouped section，单节一行；对应说明用该节 footer，
状态刷新索引必须是 row=0、section=功能枚举值。保活说明提示：退到后台后的任务进度
实时活动和灵动岛持续实时显示依赖后台保活，并说明耗电、首次安装/更新模块需注销，
灵动岛需要设备支持。页面不再写“开源许可见设置→关于→许可证”，统一许可列表保留。
锁定名称后缀只追加空格与 🔒，不再加“已锁定”或分隔点；SceneCheck 精确验证全名称。

模型服务商列表备注不能再拼进名称富文本。ModelProvidersController 的 ProviderAccountCell
将标题和独立备注标签按 firstBaseline 横排；标题低 hugging 吸收余量，备注高 hugging
贴行尾、最多占标题区45%、单行尾部截断，使用与 ComposerChoiceSheet 相同的强调色及
动态字体。只在 contentView.layoutMarginsGuide 内布局；省略号仍是32×44 accessoryView，
不能被备注占用，登录状态另起下一行。不要把整个cell设为无障碍元素而隐藏菜单按钮。
本轮20项契约中19项通过、1项macOS Swift执行待Xcode；后台页及新服务商行片段语法
解析、无障碍静态检查、双架构模块编译及签名SceneCheck通过。完整App类型检查、
卡片页脚外观、长备注/大字体/省略号点击及新纯锁图标仍需完整新包上机验收。

App 的 `ForegroundBackground.swift` 通过 `notify` 模块发送 PID 与开关位，SpringBoard
核对实际本应用 PID 后才接受；App 退出清除请求，旧 PID 不继续生效。五秒状态询问
只用于模块连通性和真实可见性，不能当作防挂起措施或保活成功证据。

场景 hook 只处理 `wiki.qaq.apelin`，首次配置放行；后续修改 mutableCopy 的
foreground／backgrounded／deactivationReasons，原 transition 与 completion 原样转交。
不全局 hook setDeactivationReasons，不吞整次 updateSettings；保存系统最后请求，关闭
时恢复。当前只在 iOS16 且私有 ABI 匹配时安装 hook，其他版本安全降级，不声称兼容。

前台通知需要两端：SpringBoard 的 UNSUserNotificationServer 对本应用调整通知状态，
App 的 ConversationNotices 按开关返回 banner／list／sound，不因被保持的 active 状态
压掉通知。真实可见性由 SpringBoard 的前台应用和锁屏判定反馈；只有读者真实回前台
才撤回可见会话通知。授权、专注模式、静音与通知点击的原有 URL 路由不绕过。

2026-11-25 当前会话静默修正：ConversationNotices 持有弱 visibleChat，通知到达时
读取页面当前 sessionID，与 threadIdentifier 精确匹配，且 isActuallyVisible 为 true
才返回空展示选项。未知ID、切后台、锁屏或保活可见性过期不触发此新增过滤。
SpringBoard 通知 hook 在真实可见时回报前台状态8，让 App 执行会话过滤，不可见时
保留后台状态4；场景保持路径不修改。可控 SceneCheck 已覆盖两种状态及关闭开关恢复。
Python契约17项中本机16项通过、1项macOS Swift真值执行跳过；该项在Xcode harness
执行提取自生产函数体的24组匹配规则。通知代理及聊天页新增片段本机语法解析通过，
不代表完整Swift类型检查。新包前台当前会话静默、其他会话提醒、后台和锁屏递送仍待验收。

`make _package` 为各 FLAVOR 调用 `Background/build.sh`，roothide 为 arm64e，rootless
为 arm64；模块独立签名，过滤器只注入 com.apple.springboard。打包同时携带
`usr/share/apelin/ForegroundSource/` 的完整对应源码、过滤器、构建脚本和许可，回读
包内容核对它们存在；Xcode 环境保存 dylib.dSYM。首次安装需重新加载 SpringBoard。
不得直接覆盖已安装的 Apelin 或用 shell 安装测试模块。

`Tests/BackgroundKeepAlive/test_contract.py` 保留实时活动终态布局约束，并验证旧断言
删除、模块隔离、双端通知及打包边界。`SceneCheck.m` 直接包含生产 hook，以可控
对象检验首次配置、场景副本、其他 App 隔离、transition/completion、关闭恢复、
陈旧 PID、通知开关及 ABI 拒绝；macOS CI harness 仅链接 Foundation 运行。

`SceneCheck.m` 还覆盖 setKillable 的本应用隔离、混合布局放行、关闭后恢复系统最后
请求的 YES/NO 原值、陈旧 PID 拒绝，以及图标运行/停止、独立标记关闭和原名称恢复。
SBFluidSwitcherItemContainer 与 SBAppLayout 的 ABI 单独核验；图标附件与名称另设能力位，
不因新增功能接口缺失破坏已验证的场景保活。SpringBoard 仅持久化选项位 4/8/16，
从不持久化 PID 或保活请求；运行标记只表示 PID 存在，不是执行或防挂起证据。

设备可执行：

```sh
mkdir -p .build/foreground-check
clang -arch arm64 -fobjc-arc -fblocks -Wall -Wextra -Werror -Wno-unused-function \
  -framework Foundation Tests/BackgroundKeepAlive/SceneCheck.m -o .build/foreground-check/scene-check
ldid -STests/BackgroundKeepAlive/Tool.entitlements .build/foreground-check/scene-check
./.build/foreground-check/scene-check
```

2026-11-25 本机两架构模块编译及以上可控回归通过；InterfaceProbe.m 确认 iOS16.3.1
的 UIMutableApplicationSceneSettings 三个 setter 分别为 BOOL、BOOL、uint64_t。
这不验证 SpringBoard 中 FBScene/通知 hook 实际加载，更不证明锁屏保活。
本机缺 xcodebuild，完整 make check／App 类型检查和新包仍需 Xcode 环境；安装后须
分别验收开关、切后台、锁屏、活动持续更新、前台通知、后台通知、通知点击、关闭恢复、
旋转与键盘，未验收时不得写成“后台已生效”。

## 会话末尾交付文件（2026-11-26）

- `ChatTranscript` 把成功构建返回的所有文件类型产物汇总到各轮回复的最后，标题为
  “本次生成的文件：”。按真正的 `prompt` 边界分组，`steer` 不另开分组；后续
  新回合、回退和历史重放不串文件。已有 `file_show` 附件预览保持原样。
- `ChatMessage.isGeneratedFiles` 标识文件尾行：文件名是可点击链接；`ChatMarkdownView`
  将标题保留为正文色、文件名指定为系统蓝色，不随黄色强调色变化；文件名按
  Markdown 安全转义。构建文件继续按产物 ID 在点击时解析并校验原文件，不复制
  构建产物。测试写在 `Tests/ChatTranscript/main.swift`。

## The in-app Git screen (`Apelin/Interface/Git/`)

The screen draws with `GitTheme` and the app's own tokens rather than a palette
of its own: the grounds, cards, separators and text are `UIColor.pageBackground`
/ `.secondarySystemGroupedBackground` / `.separator` / `.label`'s, the accent —
primary buttons, links, the selected segment — is `AppAccent`, and type is
`GitTheme.font`/`mono`, which are `UIFontMetrics` on `.body` and so follow the
reader's text size. Only what carries meaning keeps a colour of its own, and
that is the page's one exception: a diff's added and removed lines, the graph's
lanes (`GitTheme.lanes`, which `GitGraphView` reads instead of keeping a copy)
and a path's status badge. A new raw `UIColor(rgb:)` in this folder is a meaning
colour or a bug.

- A question with nothing to fill in is `presentGitDialog`'s no-content branch:
  the app's `AlertViewController`, the page's buttons in their order with the
  last one filled, in the delete colour when one is marked destructive. Never a
  `UIAlertController`, and never a button matched by comparing its title.
- A result is announced through `GitPageHost.gitShowToast(_:succeeded:)` and its
  `gitShowSuccess`/failure defaults; a page does not draw a toast itself.
- A list with nothing to show uses `EmptyStateView`, not a hand-built label.
- A diff is source code: its gutters, marker and text are
  `semanticContentAttribute = .forceLeftToRight` whatever the page's direction.
  The commit graph instead grows away from the page's leading edge, so on a
  right-to-left page its first lane starts at the right (`GitGraphView.centreX`).
- The page's segment control sets no title fonts: the platform draws them, and
  scales them with the reader's text size, which a font set here would freeze.

## 原生逆向分析隔离试验与独立扩展（2026-11-27）

`Tests/ReverseAnalysis/README.md` 记录固定源码版本、原型与正式扩展的构建、验收及限制。
隔离原型执行 `fetch_sources.py`、`build_native.py all --jobs 2`、`verify_native.py` 和
`verify_service.py`，结果在 `build/reverse-analysis/results/`。所有链接输出运行前签名，
不安装包，不修改主应用依赖。本机动态 Ghidra 插件被系统拒绝映射；使用相同引擎对象
静态链接到独立工作进程，不调整系统签名策略。

正式实现位于 `Extensions/AgentTools/ReverseAnalysis/`，Objective-C 协议服务与 C/C++
引擎各自独立，按现有 `ApelinToolHost` v1 清单发现、JSONL、取消和 SCM_RIGHTS 附件契约
提供四项固定工具。引擎、SLEIGH 数据及完整对应源码仅属于独立扩展包，不链接到主应用、
守护进程，也不加入它们的许可集合。离线完整重建见扩展 README 的 `rebuild.py`；
本机联调可运行 `Scripts/build_local.py` 复用隔离试验对象，随后执行
`Tests/ReverseAnalysis/verify_extension.py`。本机软件包仅由构建宿主调用
`Scripts/build_package.py` 生成，不从 shell 手工打包，不自动安装。用户要求的 GitHub
独立构建由同一打包器封装已核验切片，发布规则见下文，不与本机产物混淆。

0.1.2 双 bootstrap 软件包已经构建，并从包内实际执行：roothide 的 arm64e，rootless
的 arm64／arm64e。`verify_package.py` 按构建 ID、bootstrap、摘要读取现有包，核对
发现清单、当前扩展完整对应源码、固定上游归档和许可通知，再对原包与每个唯一架构切片
分别跑两轮完整回归，不重编译或重签名这些切片。包级和逐切片报告位于上述 `results/`。
这是同一 roothide 设备上的解包执行，不算 rootless 实机安装验收。

arm64／arm64e 自有样本的函数列表、6 块 7 边 CFG、双向调用、Ghidra C 反编译、
每个样本 6003 次伪代码回编译结果核对、输入 SHA-256 不变均已实测。正式回归同时覆盖
会话复用与分页、内容变化失效、后台空闲与 LRU 回收、死亡进程重建、初始化及真实反编译
超时／取消、宿主 EOF／强杀清理、运行中引擎／数据清单变化拒绝，以及诊断／内部帧超限
回收。`component_faults()` 必须由验收主入口实际调用；不能仅保留未执行的测试定义。
首启元数据变化与代码／权限变化分开核对，第二轮要求完整文件摘要稳定。

原型的 `expire()` 仍需请求或显式调用驱动；正式扩展已有后台回收，但尚无进程内存硬限额。
未验证大型、去符号、胖二进制输入、Objective-C 动态派发、Swift 类型恢复或恶意样本安全性。
未安装本扩展、未通过真实 Swift `ToolHostClient` 验收工具发现与调用，不能宣称已在主应用
可用。完整 `make check` 仍因本机没有 xcodebuild 而未通过；在具备 Xcode 的环境补验，
不降低门槛，不勾选新条目，不将独立回归当成主应用构建通过。脚本语法、JSON／权限解析、
删除变量守卫、schema fixtures 和差异空白检查已通过；附加的 `check-templates.py --no-build`
因本机缺少 `/private/tmp` 无法建立临时目录而未通过，不修改系统目录绕过它。

独立构建与发行为 `.github/workflows/reverse-analysis.yml`。先运行
`python3 -m unittest discover -s Tests/ReverseAnalysis -p 'test_*.py' -v` 的编译隔离与交付契约，
再由 `xcode-27` 专用 runner 的 Xcode 27.1 分别运行 `Scripts/ci_build.py --arch arm64`／
`--arch arm64e`。CI 设置 `RA_CROSS_COMPILE=1`：`reverse-host-cc` 单独使用 macOS SDK 编译
sdb 生成器，`reverse-cc` 显式指定 iOS target 和 iPhoneOS SDK，不能再将 HOST_CC 硬编码
为目标编译器。最终 iOS 程序只做架构、平台、系统依赖、权限、路径和数据摘要静态核验，
不在 Mac 执行。没有专用 runner 时仍为排队，不把契约测试通过写成 macOS 编译通过。

用户明确要求 CI 生成安装包后，编译、清单与包版本统一为基础版本加 `+ci.<运行序号>`。
`Scripts/ci_package.py` 拒绝不同提交、运行批次、摘要或声明的产物，逐项核对完整对应
源码与固定上游归档，调用原有打包器，不重新编译。roothide 只含 arm64e，rootless 合并
arm64／arm64e；包内回读核对后，再汇总两份 deb、源码与核验报告，生成 SHA256SUMS。
只有主分支成功构建才发布独立 `reverse-analysis-v…` 预发行版；不替换主应用 latest，
不改主应用发行链，不自动安装，不把 CI 静态核验冒充设备验收。发行说明放在扩展的
`Releases/<基础版本>.md`。检查产物 `reverse-analysis-ios-…` 本身仍不是 deb。

构建配方改变后更换 RA_BUILD_TAG，不复用 v1 发行缓存；旧包和旧验收报告不得冒充
新构建。正式原生打包改用 `native-v2`，CI 仍在 `ci-v1` 的干净工作区；保留旧缓存。
上一轮本机复用 v1 的上游对象重新编译／链接双架构协议服务与工作进程，剥离对象来源
调试符号后重新签名，静态核验与各架构完整协议回归通过；报告为
`results/native-ci-build-regression.json` 和 `results/native-ci-<arch>-protocol.json`。
该回归没有重建上游或生成新包。随后已核实提交 1096f371 的 GitHub 运行 45967106795
中，两架构真实交叉编译及静态核验均通过；新的打包和发行仍须核对对应运行结果。

### ObjC 头文件导出（0.1.4）

同一独立扩展新增 `dump_objc_headers`。`Analysis.m` 合并编译 `ObjCTypeEncoding.m`、
`ObjCMachO.m` 与 `ObjCHeaders.m`，不要再把三者单独加入同一个链接步骤，以免重复定义。
它们只读解析相同快照，复用请求时限和取消检查；不加载样本、不调用目标运行时，也不启动
分析工作进程。保持上游引擎构建配方及缓存摘要不变，原四项工具仍走原有引擎路径。

`python3 Tests/ReverseAnalysis/verify_objc_headers.py` 在项目内构建并签名隔离服务，复用
现有 `distribution/native-v2/arm64e/runtime/` 引擎；可用 `--engine-runtime` 指定项目内
其他现有运行目录，不覆盖源运行目录。双架构自有样本的构造函数故意中止，绝不能加载或
执行。测试输出在 `build/reverse-analysis/objc-headers/`，不提交测试产物。

已实测双架构 × 经典／链式四份样本的类、分类、协议、方法和属性，导出 `.h` 语法检查、
路径／附件一致、匿名只读附件、直接／间接相对选择子、五种链式指针格式、485364 字节
头文件与 4 MiB 超限拒绝。`objc_types_check.m` 直接执行生产渲染器；全套 `test_*.py`
本机 60 项通过，Linux 对 Foundation 原生测试显式跳过。原四项工具完整协议、12006 次
伪代码结果核对、输入摘要不变与全部 32 个工作进程组回收也通过。

本机目标 0.1.4 独立扩展包已构建并逐文件回读核验；`strip` 后重新签名，包内签名权限
重新读取验证。没有安装、推送或发布本轮版本。主应用中第五项工具发现及附件卡片保存、
rootless 实机、大型真实应用 ObjC 准确性与恶意样本审计仍未验收。`make check` 通过51项
清单后仍缺少 xcodebuild，完整检查欠具备 Xcode 的环境，不降低门槛。

## Luros 基础代码保护分批接入（2026-12-04）

仍以 `37648aa338746d6f8264b76be7a7bb01543c22cb` 到
`04b7ef0d88eb61724de28a4502a2b5107149506d` 为固定比较范围。首批只迁入
`deadStrip`、`hideInlines`、`swiftReflection`、`stripAll`，默认均不启用。
后续外部文件安全链及 IR 引擎的进度见文末“高级保护外部文件与 IR 分批接入”；
自动 Objective-C 改名的后续源码进度见文末“自动改名分批接入”；字符串加密和
obfusheader 已接入（见文末“高级保护字符串与 C++ 头分批接入”）；高级设置入口的补漏见文末，统一验收仍待完成。

- `BasicProtection` 集中生产编译参数和缓存值；Swift 产物与项目自带模块都接入反射
  选项，C++／Objective-C++ 与 Swift C++ 导入器都接入内联隐藏。缓存格式为 3，每个
  编译单元包含基础选项；配置变化沿现有构建审批摘要生效，不改变打包摘要。
- 完整符号裁剪只用于 app／executable，要求每个适用产物实际有 non-global strip
  步骤；dylib／bundle／appex 仍用 `-x`，debug 样式仍用 `-S`。它不是加密或反调试，
  也不保证动态符号查找、反射或依赖它们的代码兼容。
- `projectConfigureObfuscation` 仅应用手工设置页可调用，未加入 `CallerPolicy` 的代理
  许可。逐项写入所选配置；目录规范化后打开禁止链接的项目文件，先完整校验候选与
  摘要，再沿用文件身份／字节版本检查原子替换。空集合、未知选项、不适用语言及无
  裁剪步骤均拒绝，未选择成员和另一个配置保留。
- 分发页新增中文基础保护页；deb 对应 Release，ipa 跟随所选配置。读写期间禁用行，
  写后从清单回读；失败不继续使用旧状态写入。反射显示实际 full／without-names／none
  等级，界面启用使用 none；反射与全量裁剪启用前提示风险。工作区脚本项目无此入口。
- 新生成 Xcode 工程携带本批选项；既有工程不自动更新或覆盖，vendored Swift 模块
  仍是原生成器已声明的范围之外，不宣称新增了模块目标支持。

可复验入口：`python3 -I -B Tests/CodeProtection/test_contract.py -v` 检查真实 Python
参考模式／审批描述及源码边界，最终 10 项通过，不执行 Swift 配置写入；已接入
transcript harness。既有模式、摘要及模板夹具的 151 项检查也通过。
`verify_native_flags.py` 只编译和读取临时产物的符号，不执行二进制、不制作安装包：
arm64 和 arm64e 实测未用函数裁除、`strip -x` 保留显式导出符号、完整 strip 移除
对应符号表条目；C++ 内联隐藏参数被工具链接受，尚未验证其运行行为。
首版原生探针误把默认隐藏的 main 当作必须保留的导出符号而断言失败，已换成显式导出
且被调用的测试函数后重跑两种架构通过，没有更改生产裁剪规则。

新增 Swift 回归覆盖参数、缓存、写入隔离／失败不落盘、链接拒绝、审批摘要、生成工程
解析及真实原生流水线；当前手机不能执行，完整类型检查、selector 审计及界面验收均欠
有 Xcode 的环境。旧前端去尾随逗号临时副本解析只用于语法诊断，不算构建。
`make check` 的 51 项清单通过后仍缺少 xcodebuild，未弱化任何门禁。没有安装、提交、
推送或发布本批代码，未改主应用自身保护开关、版本或依赖锁；实时活动不在本批范围。

## Luros 界面补充融合（2026-12-04）

固定比较范围为 `37648aa338746d6f8264b76be7a7bb01543c22cb` 到
`04b7ef0d88eb61724de28a4502a2b5107149506d`。本轮仅接入非插件界面修复，
不改变实时活动、共享快照及发布器；聊天页里的置顶方法和调用点也保持原样。

- `GlassRenderer.SurfaceCache` 由每个 `GlassHost` 独享，复用三组上传缓冲和纹理。
  `GlassFrameSlots` 为每次借用生成独立票据，槽位用完则跳帧，不阻塞主线程；提交失败
  立即归还，已提交的借用只能从 GPU 完成回调归还。尺寸重建不重置票据编号，完成回调
  持有旧纹理直到 GPU 完成，不能以“轮换了三次”代替同步。
- 玻璃轮询降至 30 帧；隐藏祖先不绘制，进后台停止轮询，减少动态效果时只在布局等明确
  更新点绘制。减少透明度时停用玻璃，使用不透明语义背景。高对比或减少透明度的边框、
  侧栏树和工具详情分隔线使用 `Hairline`，不固定取主屏幕像素密度。
- 侧栏底部入口和搜索框改用语义填充，不在抽屉玻璃里再次叠加玻璃；搜索框跟随动态字体，
  最低 44 点高。消息按钮与搜索清空使用 `HitExpandedButton`，标尺向内扩展触控区域。
  行内代码使用语义文字色，编辑器字体使用系统缩放；上下文占用条采用完整轨道的连续渐变，
  仍保留本地精简面板，不重新加入本地已移除的配额区域。
- 保留本地顶栏普通图层首帧底色、图片混色、标准模糊回退、搜索高亮、文件链接颜色、
  消息回退规则和 `SidebarFocusGlow`；欢迎流程不在本轮修改范围。

`Tests/GlassSurface/test_contract.py` 只检查源码约束；
`Tests/GlassSurface/GlassFrameSlotsCheck.swift` 验证生产帧占用模型的乱序完成、槽满、
重复完成和尺寸重建隔离，两者均接入 `Scripts/test-chat-transcript.sh`。当前手机可运行
Python 约束和安全静态检查，不能运行 Swift 回归、完整编译或 selector 审计；旧 Swift
语法对照仅用于发现新增语法诊断，不算类型检查。`make check` 在 51 项清单后仍因缺少
xcodebuild 停止；原有后台设置分组断言与当前设置布局不符，完整 harness 欠项保留。
Metal 慢帧及尺寸切换、辅助功能开关、实际触控区域、动态字体与渐变外观均须构建后验收。

## Luros 1.0.7 选择性融合与复验

本轮从正式提交 `37648aa338746d6f8264b76be7a7bb01543c22cb` 迁入三项更新，基线为
`088e9b0a12bfd79fde7b70bb03fac9e2608d13c6`。本地版本仍为 0.4.12／45；身份、语言、
欢迎页、长提示、独立解锁授权与依赖锁共 65 个保护文件按基线逐字节核对一致。

- `Packages/ApelinAgent/Sources/ApelinAgent/Skills/BuiltIn/FridaDebugging.swift` 提供中文
  `apelin-frida-debugging` 按需技能及 `frida_ios_stage.py` 附件。它不是内置 Frida 引擎。
  脚本只在全新私有临时目录中暂存；必须匹配本机服务端，拒绝 root 暂存、旧目录覆盖、
  ZIP 路径别名／链接、非薄 arm64、链式 fixups 和无法识别的绑定指令。系统安装另外
  明确授权，不能把复制、签名、导入、连接、附加和 Hook 命中互相替代。
- 解锁计数允许可读的 0～3，四次及以上、负数、读不到、延迟、阻断和恢复倒计时都拒绝。
  两条调用路径显式传递 `min(4, 当前计数 + 1)`，先限制范围再计算以免溢出；每次只尝试
  一次，拒绝账本和 attempting 标记的既有保护保留。新增 Swift 模拟回归尚待执行。
- `Apelin/Resources/models.dev.json` 与正式快照原文一致，Git blob 摘要为
  `d783cecadca52ce407db64d671bfb464cd96d8ec`：323 个供应商、10101 个模型。

离线复验入口是 `python3 -I -B Scripts/test-frida-stage.py`，已接入 `make check`。
25 项回归直接抽取并执行生产附件函数，含真实解包及 Mach-O 字节修改；下载、依赖安装、
服务端查询和 ldid 都由测试替身接管，不联网、不安装、不执行原生扩展、不附加目标。
另通过空变量删除、持久化读取、可访问性、ObjC Data、格式字符串、stale 字符串、会话
绑定、已移除应用引用及提示生成一致性共 9 项静态检查，`git diff --check` 无错误。
12 个字符串目录的原翻译子检查无缺项；InfoPlist.strings 总检查因本机 plutil 不支持
`-convert json -o -` 未通过。最低符号检查因缺少 name_availability.plist 明确跳过，
不算通过。Swift 5.7 的语法解析不支持项目 Swift 6.2 的调用处尾随逗号，也不能证明构建。

主应用仍须在具备所需 Xcode 的环境执行 `make check`、`make harness` 及应用构建；
本机 `make check` 通过 51 项先行清单后因缺少 xcodebuild 停止，没有降低或跳过门禁。
当前独立逆向扩展的构建入口不能证明主应用构建。Frida 实际下载、签名、导入、连接、
附加／Hook、技能在运行中可读、模型选择界面和真实锁屏行为均未验收。本轮未安装依赖、
未调用真实解锁；完整构建未过的限制保留，由用户明确要求提交并推送此批源码。
提交或推送成功不代表主应用构建、CI 或真机验收通过。

推送前普通合并 `origin/main`：远端机器人提交 `bc5d7cbb` 与本轮融合提交
`7a4bcfe7` 的模型数据、来源字段完全相同，唯一冲突为 `generatedAt`。
远端时间为 `2026-12-01T00:45:44Z`，正式快照为 `2026-12-01T01:12:23Z`，因此保留
较新的正式快照原文及前述 blob 摘要；通过正常合并保留双方历史，不强推覆盖远端。
模型冲突解决后再次执行 25 项 Frida 离线回归，全数通过；应用行为验收欠项不变。

### Frida 17.30.0 socket backend 实机复测

2026-12-02 在同一 iOS 16.3.1 roothide 设备上，已安装 Python 绑定与 frida-server 均为
17.30.0。`DeviceManager.with_socket_backend_only()` 枚举到 446 个进程，并找到 GOFast VPN
1.2.7。对该 App 进程的临时探针完成 attach、JS 加载、RPC、`getpid` NativeFunction 调用，
并由 `Interceptor` 捕获一次 `getpid`；从 `Process.mainModule` 读取 16 字节。随后卸载脚本、
分离 session；目标 PID 仍存活，主 App 与 TunnelProvider 均无崩溃报告。这验证的是该设备、
该版本与 socket backend 的这条路径，不代表 local backend、所有目标或 VPN 业务功能都通过。
第一次探针包装器因把十六进制字节串误作布尔值而返回失败码；回读确认长度为 16 字节，
Frida 操作本身的各阶段均成功。

`icli app frontmost` 在此设备的多个 focal-app 状态下无法验证实际前台，屏幕树也无法确认
GOFast 界面；用户明确表示目标在前台。故这次成功不能当作“后台态 attach 已验证”。技能中的
前台说明应保持为可靠性建议而非硬性前提：Frida attach 面向仍运行且允许附加的进程；UI App
处于后台时可能被 iOS 挂起，带到前台可降低超时，但前台查询失败本身不是放弃 attach 的依据；
daemon 与 extension 按当前 PID 测试，不要求有前台界面。

同日用户随后确认 GOFast VPN 在后台并要求复测：`icli proc list` 仍列出 PID 4704，前台查询返回
SpringBoard、focal 列表不含 GOFast，但该查询 `verified` 为 false；结合用户确认，按后台状态记录。
对该 PID 只做一次 socket-only attach，约 26 秒后返回 `TransportError: timeout was reached`，
失败发生在创建 Frida script 之前，因此没有执行 RPC 或 Hook。复查 PID 仍存活，GOFast VPN 无崩溃报告。
这证明本次后台 attach 没成功，不证明挂起一定是根因，也不证明所有 iOS App 必须在前台。
技能据此强调：进程枚举不等于可调度；后台 UI App 可能挂起而超时；按技能限制不要盲目重试，
如用户授权且可操作，可带到前台后做一次有目的的对照。

用户随后授权 VPN 开关对照：关闭时未见 TunnelProvider 或带非 link-local IPv4 的 utun，
公网探测连接被拒绝；开启时 TunnelProvider PID 5128 存活，`utun7` 为 `10.8.0.14`，公网 IP
查询及 Apple HTTPS 均返回 200。通用 `NEVPNManager` 查询仍为 `invalid`，因此记录为隧道进程、
接口与外网连通性的相关验证，不宣称已证明出口 IP 地理位置或所有流量均经隧道路由；测试结束
时保留用户开启的 VPN 状态。

本轮 `Scripts/test-frida-stage.py` 新增技能语义断言后 26 项全通过；`git diff --check` 通过。
项目 `make check` 的 51 项清单通过，但随后因设备无 `xcodebuild` 停止；主应用构建、完整检查、
harness 与运行中技能加载仍待有 Xcode 的环境验证。不得把离线测试或以上单一设备实测扩大为
通用兼容性结论。

## Luros 高级保护外部文件与 IR 分批接入（2026-12-04）

继续固定比较范围，不改主应用自身保护配置、版本、标识、依赖锁或实时活动。
先接完源码再集中验收的约定不变；下述接入和本机探针不等于主应用可用。

- 外部输入为 `objcHeaderMap`、`clangPassPlugins`、`swiftPassPlugins`，严格限制项目内
  相对路径、插件数组长度及去重。`ProtectionFiles` 按目录分量禁止链接，限制文件大小，
  前后检查文件身份、大小及修改时间。两配置引用的实际字节都进入构建审批，打包审批不变。
- `StagedProtectionInputs` 在任何构建步骤前比对检查摘要，再写入本次构建专用只读副本；
  编译器只接收这些副本。插件只离线检查 Mach-O 结构，不会为了检查而加载；当前只接受
  自包含或只依赖系统库的插件。签名存在不代表密码学验签通过，最终平台和 LLVM ABI
  仍交真实编译器判定。Swift pass 插件须工具链明确登记 Swift 6.0+，不能从 CLT 版本猜测。
- 有外部输入时整次构建禁用编译缓存的恢复与保存，不能把文件摘要当作插件的全部外部
  依赖。文件缺失、审批后替换、越界或版本不兼容不能退回空摘要。含这些输入的工程导出
  在写任何文件前拒绝，不能静默丢弃保护。
- 新接入 `bogusControlFlow` 与 `instructionSubstitution`，默认均关闭，尚无新增设置页
  开关。四种原生语言、产物 Swift 及项目自带 Swift 模块都接入“原前端输出 IR → 保守
  改写 → 同一登记 Clang 后端生成对象”的路径；后端不再跑常规 LLVM 优化流水线。
  随机 IR 构建同样整次禁用编译缓存；出错直接失败，不回退到未保护对象。导出也先行拒绝。
- `ObfuscationIRControlFlow` 为生成的全局、SSA 值和块标签选择未占用命名空间。只改写
  无 nowrap 标志及额外元数据的已知标量整数运算；遇到异常处理、协程、间接跳转、
  musttail、内联汇编、naked 等特殊形状保持原函数。未知／多行／聚合 PHI 所在的边不改；
  多个 PHI 必须全部补边成功才替换原分支，不能保留一半 CFG。新增易失读的函数会获得
  放宽内存声明的独立属性组，未改函数和声明继续引用原组，字符串属性原样保留。
- 首次模板探针发现，上游单值 `x * (x + 1)` 条件即使关掉 LLVM pass，O2 后端仍会去掉
  分支。本地改用两次独立易失读，伪块再读一次私有状态；两臂仍把同一个 PHI 值传给原
  后继。`verify_ir_templates.py` 直接抽取生产条件块和伪块，在 arm64／arm64e 的 O0／O2
  生成汇编，实际均保留条件分支；也检查四前端输出 IR 再编译对象的参数。它不执行 Swift
  改写器或生成程序，不代表防逆向强度、所有优化级别或运行语义已通过。

本机可复验入口：`python3 -I -B Tests/CodeProtection/test_contract.py -v`（20 项），
`python3 -I -B Tests/CodeProtection/verify_ir_templates.py` 和既有 schema fixtures，均通过。
模板探针接入 `Scripts/test-chat-transcript.sh`；七项直接调用生产改写器的 Swift 回归包含
实际输出 IR 的 8 位全输入与 16／32／64 位边界运算解释、PHI 补边、属性隔离、名称碰撞
和特殊函数跳过，另有真实四前端流水线、缓存键及两配置导出拒绝回归源码，尚未运行。

九项安全静态检查及差异空白检查通过。旧 Swift 前端去尾随逗号的临时副本仅作语法诊断：
十文件中九个可解析，`ProjectCheck` 的旧 if 表达式仍报错，与 HEAD 的错误类型和数量相同，
前批源码仅改变行号；这不是 Swift 6 类型检查。完整 `make check` 通过 51 项清单后仍因
缺少 xcodebuild 停止，完整构建、selector 审计、Swift 回归、真实流水线和运行行为欠
具备 Xcode 的环境统一验收，没有降低门槛、安装、提交、推送或发布。

下一批继续桌宠、JS 插件宿主及插件原生界面；自动 Objective-C 改名源码进度见下一节，
字符串加密与 obfusheader 已在后续批次接入。桌宠不接管主应用保活，并须核对同一
可执行文件的 PID／角色隔离；源码进度不替代最后的统一编译与真机验收。

## Luros 自动改名分批接入（2026-12-04）

本批只接 `autoObjCRename` 与 `objcExclude` 的源码链，默认关闭；高级设置页尚未接入。
不修改主应用自身保护配置，继续保留固定上游比较范围、版本与全部既有验收欠项。

- `ObjCAutoRename` 使用保守词法扫描，避免 category／forward 声明的正则回退截断。
  只选项目实际实现的类，以及这些类明确采用且有本地定义的协议；方法只从对应作用域
  收集。属性、默认与自定义访问器、ARC 方法族、生命周期、已知动态字符串和宏名保留。
  普通、转义、相邻和带编码前缀的 C++ 原始字面量不会冒充声明；C／C++ 文件也参与排除。
- `StagedObjCRename` 在所有步骤前为全项目生成唯一映射，所有产物及架构共用，不为
  每个产物分别随机改名；类和协议同名时仅一个宏值，生成名称避开已扫描项目标识符。
  头文件与 JSON 对照表只写入项目外的独立构建目录，权限为只读，不成为打包资源。
- 项目及扩展输入拒绝链接，读取逐级 `openat`／`O_NOFOLLOW` 并限制大小；SDK 的合法
  头别名仅在规范化后仍位于同一 SDK 的非隐藏目录时接受。SDK 与扩展头的排除集每次
  重扫，不沿用可能过期的名称缓存。本机只核对了登记 SDK 的文件形状：5809 个头类
  文件、49722708 字节、76 个链接；这不是生产 Swift 扫描器已执行的证据。
- 项目读取与解码文本合计不超过 64 MiB，单文件 8 MiB；元数据展开最多 16 MiB、128 层，
  外部头最多 512 MiB／50000 个。plist／JSON 的所有字符串键值、配置宏、编译器注入
  的产品名称、过滤类名等都参与排除。每次 Objective-C 编译前及收集产物前复核快照，
  新增源码／资源、文件修改、读取不全或超限都失败，不重新随机生成另一张表掩盖变化。
- 当前明确拒绝 Swift 混编／Swift 模块、构建脚本、归档界面资源、字符串化／token 拼接
  宏、宏生成／越级 include、影响头搜索或预处理行为的原始标志，以及与手工映射头叠加；
  没有照搬上游宽松放行。
  运行时拼接、远程数据及预编译库中的名称仍不能靠扫描证明安全，须手工排除并验收。
- `BasicProtection.randomizesBuild` 对自动改名禁用全部编译缓存的恢复与保存，排除名单
  进入编译身份，两配置沿原构建审批生效。Xcode 导出在写任何支持文件或工程前拒绝，
  不能静默丢掉映射。原生编译接点只将自动映射头传给 Objective-C／Objective-C++。

复验入口仍为 `Tests/CodeProtection/test_contract.py`，扩充严格模式、审批和源码约束，
已接入既有 transcript harness。新增 `ObjCAutoRenameTests.swift` 的 11 项生产引擎回归与
`AutoRenamePipelineTests.swift` 的 3 项准备／双产物双架构原生流水线回归，另扩展缓存键、
默认状态与双配置导出拒绝测试；Swift 测试尚未执行。旧前端语法解析不是类型检查，
`make check` 通过 51 项先行清单后仍因缺少 xcodebuild 停止；完整构建、改名后的真实
动态调用、所有拒绝路径、缓存与导出行为留待具备 Xcode 的环境统一验收，不降低门槛。

本批最终本机检查：25 项 Python 保护回归、全部既有 schema／摘要夹具、九项安全静态
检查、IR 双架构 O0／O2 与四前端模板探针均通过。新增四份 Swift 文件可由旧前端直接
语法解析；受影响既有文件只在临时副本去尾逗号后对照解析，`ProjectCheck` 的旧 if
表达式诊断与 HEAD 类型和数量相同，未把这些检查当作 Swift 6 类型检查或行为验收。

## Luros 高级保护字符串与 C++ 头分批接入（2026-12-04）

本轮继续固定比较范围，不改主应用自身保护配置、版本、标识、依赖锁或实时活动；选项
默认关闭。`stringEncryption` 和 `cxxObfusheader` 已进入项目模型、schema、摘要、项目
检查、设置页回读和构建流水线。Xcode 工程导出遇到任一选项会明确拒绝，不能静默丢掉保护。

- 字符串保护只在编译暂存的 LLVM IR 上工作，不改项目源文件。它只接受默认字符串布局或
  显式位于 `__TEXT,__cstring`／`__TEXT,__ustring`、长度受限、可完整解析的私有字符串全局；
  Objective-C／Swift 运行时元数据、相对指针、C++ RTTI、block 描述符、os_log／signpost
  格式、自定义显式节和无法识别的常量保持不变。全局初始化器／别名引用的常量保留，避免
  地址在模块代码解密前逃逸；汇编模块无法核对隐藏地址使用，明确拒绝。引用按完整 LLVM
  全局标识符改名，不做字符串子串替换。
- 每个构建生成独立随机 XOR 密钥，将常量改成可写私有全局；模块中每个可安全改写的函数
  入口调用一次性解密函数，由原子状态保证仅首个调用者解密，逐字节／字使用 volatile 读写。
  不合成 `llvm.global_ctors`，已有构造器数据保持原样；若无法安全解析函数并注入解密逻辑，
  报告失败并由流水线中止，不能静默编译未保护对象。字符串保护与 IR 变换共用原有后端重编译
  路径，因此整次构建停用编译缓存复用和保存。
- `cxxObfusheader` 不携带上游的关键字变异、导入隐藏、内联汇编或伪签名功能；暂存头是
  明确的 iOS 安全兼容子集，只提供 C++14+ 的窄字符串 `OBF`／`MAKEOBF` 编译期编码和
  线程局部解码。它按需写到本次构建目录，传给 C++、Objective-C++ 与 Swift C++ 互操作，
  未写入项目或安装包；项目检查拒绝无 C++ 能力以及 C++11 产品。
- 本机检查：Python 保护契约原 25 项扩充为 27 项、schema 夹具、既有 IR 模板探针通过；
  新增 `verify_string_templates.py` 从生产函数抽取字节／UTF-16 解密循环和原子状态模板，
  交给 arm64／arm64e 的 O0／O2 Clang 后端编译通过，并检查真实 C 前端默认节的声明形状。
  它不是 Swift 引擎执行：完整改写、地址使用顺序、并发语义和完整流水线仍未验收。
  新增 Swift 回归覆盖函数入口注释、默认节、自定义节、日志 SSA 中转、全局逃逸、汇编拒绝、
  保留既有构造器、失败关闭和无空格定义；这些回归只做了语法解析，尚待 Xcode 执行。
  本机 `make check` 仍在 51 项先行清单后因缺少 xcodebuild 停止，不降低门槛。

## 高级保护入口补漏及桌宠角色基础层（2026-12-04）

复核发现，上一轮“高级入口已补齐”的状态不准确：实际手工页、写入允许清单和分发回读
只含基础四项、字符串加密与 obfusheader，遗漏自动改名、伪控制流、指令替换。本轮补齐
这三项的中文行、风险确认、写入及磁盘回读；自动改名写入前核对真实 Objective-C 源码，
拒绝 Swift 混编，保留既有排除名单和所有已有校验。新 Python 契约逐项比较三套清单；
Swift 回归新增 Debug 隔离、构建／打包摘要隔离、排除名单保留和不适用配置不落盘。
实际设置点击、完整 Swift 类型检查、开关后的构建与导出仍待统一验收。

桌宠只开始接入基础层，尚不能运行：

- `Shared/Protocol/AppProcessRole.swift` 严格区分主应用、HUD 和插件宿主；HUD 必须携带
  本次实例 UUID。缺失参数、混合／重复角色、未知保留参数或 NUL 都拒绝，不能回退主应用。
  `AppProcessIdentity` 同时持有 PID、内核启动时间和角色，不把同路径视作同角色。
- `PetHUDLifecycle.swift` 是无副作用的串行状态机。总开关默认关闭并先于任务／手工模式，
  随主应用退出时只接受明确的主应用完整身份；异步启停有票据，新选择只更新期望，旧启动
  回调在关闭后只能进入停止，不能把偏好重新开启。停止必须核实精确实例退出才算成功；
  失败不无限重试，重启节流仍由后续执行器负责。本模型不发信号、不申请保活、不改通知。
- `Tests/PetHUDLifecycle/main.swift` 直接调用生产模型，覆盖未知角色、PID 重用、快速模式
  切换、启动中关闭、旧／重复回调、停止失败及崩溃回收；已接入集中 transcript harness，
  尚未执行。7 项 Python 边界检查通过；新增三文件只通过旧前端语法解析，不算类型检查。
- 固定上游的监督器、LPSession、LPOverlay、主入口、审批与状态发布器已审阅。上游任务
  模式未始终检查总开关，启停操作缺少代次隔离；不直接照搬。待接的执行器须读取真实内核
  身份、校验 IPC 对端并绑定实例，不能按进程名／路径杀进程。HUD 根审批仍只能跳回主应用
  验证，回传保留原 sessionID／approvalID，不能设置 ownerVerified=true。
- 本轮独立核对 10 份现有主入口、后台、通知、实时活动关键源码与 HEAD 逐字节一致。
  新模型尚未接入主入口、监督器或窗口，也尚无桌宠设置；这不是已完成桌宠融合。

本轮九项安全静态检查、27 项保护契约、全部 schema 夹具、两类双架构 IR 模板探针及
7 项桌宠边界检查通过。变更的保护新文件通过临时副本去尾逗号后语法解析；分发页旧
if／switch 表达式的四条旧前端诊断与 HEAD 类型及数量一致。没有完整构建、Swift 测试
执行、安装、提交、推送或发布。接下来仍按桌宠 HUD／状态桥／设置、JS 插件宿主、插件
原生界面的顺序接源码，最后统一验收，不降低原门禁。

## 桌宠真实内核身份与 IPC 基础层（源码接入，尚未接窗口）

本批继续保留默认关闭、既有后台机制和实时活动边界，不提前接入主应用入口或监督器。
新增基础 API 还没有生产调用者，不能把它写成桌宠已经可用。

- `Shared/ProcessIdentity/ProcessIdentity.c` 读取一个明确 PID 的内核启动秒／微秒、六个
  UID／GID、规范化执行路径、文件身份与完整 argv。读取前后复核启动时间、凭据和执行
  文件；argv[0] 须规范化后与内核路径匹配，避免空值／伪造值使角色旗标错位。参数数目
  最多 64、原始缓冲最多 32 KiB，截断、未知或超限读取失败关闭。只保存
  argc 指定的参数，原始缓冲可能含环境变量，使用后通过 volatile 写清零，不记录其内容。
- `APProcessPeerRead` 仅读取已连接的本地 stream socket 的内核 `LOCAL_PEERTOKEN` 与
  `LOCAL_PEERPID`，再调用 `proc_pidpath_audittoken` 校验 PID 代次，前后复核路径。
  接口缺失、旧对端退出、PID 代次不符或读取失败不能退回到同 UID／同路径。此函数只取
  证据，不授予控制权限，不收发报文，不枚举、启动或终止进程。
- `AppProcessKernelSnapshot.swift` 将真实 argv 交给原有严格角色解析器；无效 UTF-8、
  无效角色或不完整身份都不能成为快照。`PetHUDPeerBinding` 只接受两个不同 PID 的明确
  HUD／主应用角色，全部凭据均为 mobile，执行文件 root 所有且不可被组或其他用户写入，
  两端都须匹配调用方明确提供的本应用规范化执行路径。每次控制请求仍须在报文解码前
  校验绑定的 socket 对端；同用户、同文件名或磁盘 PID 记录都不能替代这一步。
- 基础 API 不接受会话审批、root 或任意命令，也不绕过已有设备所有者验证。后续 daemon
  监督器的独立控制通道仍须另按其角色设计，不能把 root 对端自动当作主应用放行。
- 共享 C 模块供应用与 daemon 两个现有目标编译；modulemap 和头排除出资源。新增
  `Tests/PetHUDLifecycle/KernelSnapshotCheck.swift` 直接调用生产 Swift 桥，已接入集中
  harness，但尚未执行；不能以本机语法解析替代 Swift 类型检查、链接或模型运行。

本机验证：`bash Scripts/test-pet-process-identity.sh --device` 在 arm64 与 arm64e 各通过
191 项断言，程序每次链接后先签名，再只启动自身的临时测试子进程。真实本地 socket 的
两端均校验内核证据；将实际 audit token 的 PID 代次改错时，系统接口实际拒绝。另覆盖
同 UID 不同进程、启动时间不符、退出后的旧连接、错误 socket 类型、空／伪造 argv[0]、
参数截断、环境变量不保留等路径。测试中出现的 HUD／插件参数只是测试子分支，不是真实桌宠或插件宿主。
测试端点与编译产物只在项目临时目录内生成并清理，不运行系统服务，不申请 root。

11 项桌宠 Python 源码契约、27 项保护契约、全部模式夹具及九项安全静态检查通过；新增
Swift 桥和回归仅通过语法解析，shell 语法及差异空白检查通过。`make check` 的 51 项先行
清单通过后仍因缺少 xcodebuild 停止，完整构建、Swift 回归与真实桌宠行为统一验收仍欠。
冷启动路由、实际启停执行器／监督器、HUD 窗口与角色包、状态／审批桥和设置仍未接入；
JS 插件及插件原生界面也仍待后续批次。未安装、提交、推送或发布。

## 桌宠冷启动、唯一监督与封闭控制（2026-12-04，源码接入）

本节更新前两节的阶段记录：HUD 绘制和冷启动路由已经接入，唯一监督器与认证查询／
停止通道也已有生产调用者；仍不能把源码接入写成桌宠已经可用。

- `main.swift` 先按严格角色规则解析启动参数，再决定进入主应用或独立 HUD。未知角色
  不回退主应用；`PeerAuthenticator` 在任何 XPC 请求解码前拒绝 HUD 与插件子角色，
  不因它们与主应用共享签名、路径和 entitlement 而给予完整应用权限。
- `PetHUDSupervisor` 只在主应用启动中启动一次，构造器私有、actor 串行调度，阻塞工作
  另在专用串行队列。没有新增 root 服务或后台断言，也不借桌宠启动主应用保活。
  `PetHUDProcessExecutor` 只运行当前可信应用可执行文件，固定 HUD 参数、UUID 与最小
  环境；实际 spawn 前重读默认关闭总开关并核对真实 mobile 凭据、主应用角色和文件权限。
  不提供任意路径／命令接口，不按进程名、路径或包名发信号。
- `LPControl` 在创建窗口前取得 HUD 自持的单例文件锁。私有端点目录 0700、锁与 socket
  0600；只回收持锁目录内上次留下的 socket，普通文件和链接保持原样并拒绝。打开目录、
  锁和监听前后比对设备与 inode；关闭旧对象不删除端点名字，监听 FD 只由 dispatch 取消
  回调关闭，避免旧回调删除新端点或关闭复用的 FD。端点在系统短临时目录中，名字只是
  发现信息，不是身份或权限证据；不存储解析后的 bootstrap 路径。
- 控制协议只含固定 16 字节的查询／停止和就绪应答，有版本、保留位、显式字节序及
  800 ms 总传输时限，不解码 JSON，不接收路径、脚本、会话审批或 root 请求。双端先从
  内核取得 socket 对端和角色、完整身份、可信可执行路径，随后每次接收前及解释操作码前
  再比对原始内核证据。相同 UID、文件名、客户端声明或失败后的路径猜测不能替代认证。
- 监督器只把真实窗口及观察器就绪应答计为 didStart，重开主应用时同样从认证端点恢复，
  不读取磁盘 PID。停止应答不算退出：必须 waitpid 回收自己创建的子进程，或内核证明原
  PID 消失／启动时间改变；权限、读取和通信错误均保留原实例，不并发启动第二只。启动中
  关闭或切换只更新最新期望；旧启动回调不能重新打开开关。慢启动未知时保守保留实例，
  不以超时当作已回收。每分钟最多三次启动尝试、至少相隔五秒，预算不因失败或崩溃清空。
- HUD 自身每次心跳核对总开关、模式和交互选项。随主应用退出模式还绑定真实父应用完整
  身份；控制停止位优先于迟到的窗口就绪回调。所有审批操作仍只打开原会话深链，不返回
  ownerVerified，不直接执行 agentApprove 或停止会话。会话镜像、真实任务计数发布、设置
  页和安全角色包管理仍待接入；当前气泡明确显示会话状态尚未连接。

本机已运行 `Scripts/test-pet-control.sh --device`：arm64／arm64e 各 140 项断言，包括
真实 socket 传输、单例争用、残留回收、目录替换、链接／普通文件拒绝、坏版本／操作／
保留位、慢速分片总时限、错误身份在读取报文前拒绝及错误应答不能成为就绪证据。
`test-pet-process-identity.sh --device` 两架构各 239 项断言，包括真实合作子进程存活和
回收后的退出证据；`test-pet-render-assets.sh --device` 两架构各 327 项无窗口断言，
全部 HUD 原生文件及启动适配器严格编译链接，Foundation 实际解析工程并核对格式 77。
这些探针只在项目临时目录运行，不建立生产端点、不启动真实桌宠、主应用或系统服务。

25 项桌宠源码边界、27 项代码保护契约和全部模式夹具通过；可访问性、持久化读取、
Data 桥、递归删除、旧目录键、格式参数和 launchd 路径检查通过。翻译完整检查受本机
plutil 不支持 macOS 的输出参数阻塞；系统符号检查因缺失 name_availability.plist 自行
跳过，均不记为已通过完整门禁。新增 Swift 已直接语法解析，生产模型、重试预算及
内核桥回归已挂接 transcript harness，但没有 Swift 类型检查或执行。

`make check` 的 51 项决策清单通过后仍因缺少 xcodebuild 停止；完整 Xcode 构建、
选择器审计、监督器快速切换／重开恢复／崩溃节流及真实角色拒绝、HUD 外观、手势、锁屏
隐私和 VoiceOver 一并保留到统一验收，不降低门禁。本批再次逐字节核对 7 个后台／实时
活动关键文件、版本、依赖锁与固定上游模型。未安装、提交、推送或发布。

## 桌宠状态镜像与中文设置（源码已接，统一验收仍欠）

本节更新前文“会话镜像／设置未接入”及“协议只有查询／停止”的阶段记录：两者现在
已有生产调用者，但仍未完成整个应用的 Swift 类型检查、构建与真实界面验收。

- 控制协议新增只读 `AP_PET_MIRROR`，JSON 正文最多 64 KiB，与帧头共用 800 ms 总时限，
  接收正文前后再次校验内核对端身份。没有审批、root、路径或任意命令操作码。
  `LPStateMirror` 只持有内存状态，严格校验字段、源进程、epoch、单调序号及 uptime；
  租约 8 秒，活动菜单最多 24 项，断联、过期或源进程退出会撤下旧审批。
- `PetHUDMirrorProjection` 从主应用已接纳的会话记录增量归约，真实任务计数不按菜单上限
  截断；发布器不构造 transcript、不加载历史或附件，不替换现有观察者。镜像只含短标题、
  项目名、状态、原 sessionID／approvalID 和问题／root 标记，不发送正文、思考、参数或
  决策凭证。HUD 所有审批、问题及停止入口只回到原会话，不能直接批准、作答或停止任务。
  监督器不会把任务状态未知当成已结束，也不会据未知状态重新创建实例。
- 设置新增独立的“桌宠”入口（`PetHUDSettingsController`），包含默认关闭总开关、实际
  监督结果、四种生命周期、交互与本轮手动显示、四个内置角色、气泡、贴边、大小、帧率及
  相对位置。开关开启不显示为窗口就绪；仅手动显示不持久化点击，总开关／模式变更清除
  旧手动请求。独立运行不为主应用保活，随主应用退出指进程退出而非进入后台。
- 设置与 HUD 复用 `LPSettings`：总开关缺失、类型错误或同步失败均关闭；数值拒绝把
  布尔值当数字。保存接口回传同步结果，界面重新读取实际偏好；数值仅接受范围内整数，
  每次只写选中字段，水平位置与取消贴边一起保存，不拿设置页旧快照覆盖拖动位置。
  外观成功写入只发桌宠外观通知，HUD 回读偏好并以心跳补偿通知丢失，拖动中延后应用。
  选择行具有可朗读选中态，开关独立命名；本轮 30 个目录键齐备十三种既有语言。
- `Tests/ChatTranscript/PetHUDMirrorCheck.swift` 直接调用生产投影器，覆盖原 ID、审批
  解决、问题、断联、结束、增量、隐私和菜单限额；已经接入集中 harness，尚未执行。
  `Scripts/test-pet-settings.sh` 编译生产 `LPSettings.m`，只把偏好、通知和 bundle 依赖
  替换为测试进程内实现，不读取真实偏好、不发送系统通知，也没有生产测试开关。

本机实际运行：桌宠源码契约 35 项、保护契约 27 项及全部 schema 夹具通过；
`test-pet-settings.sh --device` 两架构各 170 项断言；`test-pet-state-mirror.sh --device`
两架构各 48 项断言；`test-pet-render-assets.sh --device` 两架构各 327 项无窗口断言，
全部 HUD ObjC 模块严格编译链接通过。新设置／监督器／发布器／投影器及投影回归的
Swift 语法解析通过；旧前端对设置根页的 18 项、图标文件的 2 项诊断与 HEAD 类型和
数量一致。这些都不是 Swift 6 类型检查、选择器审计或 UI 运行结果。

可访问性、持久化读取、Data 桥、递归删除、会话配对、旧应用引用、launchd 路径、失效
目录键、格式参数、shell 语法及差异空白检查通过。目录翻译部分单独检查通过；完整
翻译门禁仍被本机 plutil 的输出参数限制阻塞，不能记作完整通过。`make check` 在
51 项清单后仍因没有 xcodebuild 停止，不降低门禁。15 份后台／实时活动、版本及依赖锁
文件与 HEAD 逐字节一致，模型与固定上游原文一致（326 个供应商、9813 个模型）。

真实会话镜像、菜单回跳、四模式快速切换／恢复、设置写入及外观更新、动画／拖动、锁屏
隐藏和 VoiceOver 均待统一设备验收。角色包安全导入／导出／管理、JS 插件宿主和插件
原生界面仍未接入；本轮没有安装、提交、推送或发布。

## 桌宠角色包固定字节与 ZIP 核心（2026-12-04，未接存储／界面）

本节更新前文“角色包完全未接”的阶段状态：`LPPetPack.h/.m`、`LPPetPackInternal.h`
和 `LPPetPackZIP.m` 已实现只读准备与内存 ZIP 导出。目前仅原生回归调用这些接口，
尚未导入 Swift 桥，也没有文件选择器、原子落盘、更新／移除、角色选择或分享界面调用。
不得把准备成功写成角色已经安装，或把测试产物当成完整应用构建。

- 调用方后续必须在 `SecurityScopedFileReader` 的协调读取回调内完成准备，返回只含
  私有不可变字节的 `LPPreparedPetPack`，不把原始 URL 交到异步确认后的读取阶段。
  本地来源先 `lstat`／`realpath`，再 `O_NOFOLLOW`／`O_NONBLOCK` 固定 FD；只读普通
  单硬链接文件。单层目录通过 `openat` 逐文件读取，独立目录游标复扫名字，末尾复核每个
  文件的设备、inode、大小、模式、链接数与修改／变化时间，以及源目录／归档名字绑定。
- 清单最多 64 KiB、单图 8 MiB、展开总量 32 MiB；ZIP 输入最多另加 128 KiB 元数据，
  文件最多 17 个。只接明确字段和十二种已有状态，必须有 idle；重复／转义重复 JSON 键、
  未知字段、数组、过深结构、布尔冒充数字、危险组件和所有大小写的 `builtin.*` 均拒绝。
  当前标识和资产文件名只接 ASCII 字母数字及 `._-`，展示名称支持中文和本地化文本。
- 只接单帧 PNG／JPEG，扩展名与实际类型须一致。解码前检查宽高最多 4096、单图最多
  4 Mi 像素，所有独立图累计 8 Mi 像素；帧宽高 8–512、每状态 1–120 帧／4 Mi 像素，
  全状态帧累计 8 Mi 像素，帧率 4–16。逐图解码后释放，不沿路径重新读取。
- 原生 ZIP32 核心只用系统 zlib 支持 store／raw-deflate，可有统一的单层外包装目录，
  拒绝加密、分卷、ZIP64、链接、特殊文件、路径别名、未知扩展及未引用资产。中央目录与
  本地头的名字、标志、尺寸、时间和 CRC 一致；每条数据与可选描述符连续覆盖整个归档，
  deflate 实际消耗和展开大小必须精确一致，不解压到磁盘。导出只用已经固定的清单和
  图像原字节，排序、固定时间、普通 0644 文件；不重读原 URL，也不保留外来权限或注释。
- 应用 Debug／Release 显式链接 `-lz`；新头排除出资源，daemon／扩展配置没有改动。
  原生字节接口标记 Swift 不可用，后续须用不含动态 Data 的原生存储封装接入。

复验入口：`bash Scripts/test-pet-pack-core.sh --device`。Python 标准库独立生成 134 份
ZIP／清单／图像夹具，arm64／arm64e 先严格编译链接、签名，再各执行 812 项断言，
覆盖目录链接／硬链接／FIFO、清单和累计资源预算、尺寸／帧参数、头不一致／CRC／压缩
错误、输入逐字节扰动、输入覆盖后快照不变及准备／导出不落盘；两份导出另由 Python
`zipfile` 回读内容和权限。默认不传参数只做 iOS 双架构编译，已接集中 transcript harness。
这些测试不访问真实角色目录、偏好、会话、窗口或系统服务。

初次负向图像夹具暴露局部 autoreleasepool 内设置 NSError 出参后悬空的问题；先读两次
实际崩溃报告，匹配复现二进制与 dSYM 的 UUID，并核对实际返回后 ARC 持有点，再将
错误构造移到局部池外。修复后两架构完整回归通过，无新增测试崩溃；失败取证材料保留在
项目 `.build/pet-pack-core.lqWUdV/`，脚本失败时不再自动删除二进制和 dSYM。

本机另通过：Clang 静态分析、41 项桌宠源码契约、27 项保护契约、全部 schema／摘要
夹具、双架构各 327 项既有无窗口绘制断言、九项安全静态检查、shell 语法和差异空白检查。
19 份后台／通知／实时活动、版本与依赖锁文件与 HEAD 字节一致；模型与固定上游原文
一致，仍为 326 个供应商、9813 个模型。`make check` 仍只通过 51 项先行清单，随后
因缺少 xcodebuild 停止；完整 Swift 构建、桥接／选择器审计、真实云文件协调、安装更新
及所有设置／HUD 交互仍欠统一验收，原门禁不变。本轮未安装、提交、推送或发布。

下一批先接原子角色包存储、替换／移除、选择和中文管理页，再接 JS 插件宿主与插件原生
界面；桌宠默认关闭、主应用后台职责和实时活动排除边界均保持。

## 桌宠角色包事务与中文管理（源码已接，统一验收仍欠）

本节更新上一节尚无生产调用的阶段状态：`LPPetPackStore.h/.m`、
`Service/PetPackService.swift` 和 `Interface/Settings/PetPackController.swift`
已接到“桌宠 → 角色”。这只是源码与原生隔离回归接入，不代表完整应用已经编译、
安装或角色管理界面已经可用；不得降低统一编译、桥接／选择器审计和真机验收门禁。

- 原生存储只接受当前用户拥有且其他用户不可写的真实数据根及 `Pets` 直接子目录。
  先规范化根路径，持有根与角色目录 FD，用 `openat`／`fstatat`／`O_NOFOLLOW`
  固定名字绑定；每次操作前后复核数据根和 `Pets`，串行同步器之外再用目录 `flock`
  拒绝其他实例的并发操作。不授予 root，不经过 daemon，不访问或写入任何偏好。
- 列表逐包校验；记录只持有不可变清单、文件／目录身份和 SHA-256 摘要，不同时保存
  所有图像。无效、大小写别名、未知或旧 `.txn-*` 条目留在原处并显示警告，不因一个
  失败清空其他记录。遍历最多 128 项，新增预算含未知条目最多 64 项；现有坏条目不会
  为凑预算被删除。`builtin.*` 的所有大小写仍为保留标识。
- 来源在 `SecurityScopedFileReader.coordinateRead` 回调内准备为私有固定字节。
  确认页只持有已准备对象、目标快照和本次锚定的存储对象，不保留或重新读取原 URL。
  新增只用 `RENAME_EXCL`；同名替换必须显式确认，重新验证目录／文件身份、内容摘要
  和大小写唯一性，再用 `RENAME_SWAP` 发布完整暂存目录。交换后再次核对移出的对象，
  最后一刻被换入的未知目录不获得删除授权；能安全恢复才交换回去，否则明确报结果
  不确定并保留现场。移除也先快照复核、独占改名，再受限清理。
- 暂存文件由 `O_EXCL` 新建，完整短写／EINTR 循环和 `fsync` 后再发布；发布后同步或
  清理失败单独报“可能已更新、请重新读取”，不能声称原文件未变。只清理本次已知、
  身份未变的单硬链接普通文件及空目录；不递归、不跟随链接、不扫描删除历史暂存。
- 管理页包含四个内置角色、外部包清单／详情、单目录或 ZIP 选择器，以及导入、替换和
  移除确认。选择前复核记录，只写头像偏好；导入不自动选择，不打开桌宠总开关。
  成功移除后，仅在回读头像仍指向被移除角色时回退像素猫，并检查偏好同步结果。
  HUD 菜单快捷切换仍只循环四个内置角色；外部角色从主应用管理页选择。
- 分享只导出当前快照的原字节 ZIP，在已有的安全临时根内创建独占私有目录和文件。
  iPad 弹窗锚定角色行；分享完成或取消都收回本次身份未变的文件。未知条目或同字节
  重写也阻止清理，保留现场，不递归删除。后台队列每次操作有独立 autoreleasepool；
  Swift 只传只读原生对象包装，不增加动态 Data 字节桥。
- `LPNotifyPetAppearanceChanged()` 只发外观刷新，不重写头像，也不写总开关。
  补齐 HUD 心跳此前只重读数值外观的遗漏：同时比较头像与外部目录身份／时间版本，
  同 ID 原子换包、移除或角色选择的通知丢失时也可失效缓存；版本探针不读取或解码
  图像。拖动中延后应用。真实心跳、缓存切换和视觉效果仍须在安装的应用中验收。

本机复验入口与结果（只访问项目临时合成夹具，不访问真实角色、偏好、窗口或系统服务）：

- `bash Scripts/test-pet-pack-store.sh --device`：arm64／arm64e 严格编译链接、签名后
  各执行 **342 项**断言，覆盖新增／替换／移除／导出、来源改写后固定字节、同字节
  重写使快照失效、目标链接／硬链接／FIFO／嵌套／权限／别名、目录锁和根换绑、数量
  预算、短写与 EINTR、发布前写入／同步／改名失败、发布后同步／清理失败，以及
  交换／移除最后一刻目标替换与安全恢复、受限导出清理、同 ID 目录版本变化。
- `bash Scripts/test-pet-pack-core.sh --device`：独立生成 134 份夹具，两架构各
  **812 项**核心断言通过，导出 ZIP 另由 Python 标准库回读内容与权限。
- `bash Scripts/test-pet-settings.sh --device`：两架构各 **177 项**偏好隔离断言
  通过，包含仅发外观通知不写任何偏好及不能开启桌宠。
- `bash Scripts/test-pet-render-assets.sh --device`：两架构全部桌宠 Objective-C 模块
  严格编译链接，既有 **327 项**无窗口绘制断言各自通过，不代表真实窗口验收。
- 桌宠源码契约 **51 项**、保护契约 27 项、全部 schema／摘要夹具通过；原生核心、
  事务与目录版本的 Clang 静态分析无诊断。新 Swift 源码直接语法解析、可访问性、
  持久化读取、shell 删除守卫、动态 Data、会话配对、退役应用引用、字符串格式与
  stale 键、launchd 路径、签名媒体权限、shell 语法及差异空白检查通过。
- 另逐字节复核 18 份后台、实时活动、共享状态、版本和依赖锁文件与 HEAD 一致；
  模型仍与固定上游原文一致（326 个供应商、9813 个模型），没有重排或改写模型。

`Scripts/test-pet-pack-store.sh` 已接集中 transcript harness；有 Xcode 时还会对两架构
执行 `PetPackBridgeCheck.swift` 的真实 iOS 类型检查，锁定 NSError、合法空快照、
原生方法名称及不含 Data 的返回接口。此设备没有可用 Swift iOS 类型检查环境，
因此本次只解析了这些 Swift 文件，**没有执行桥接类型检查或选择器审计**。
`make check` 仍仅通过 51 项先行清单，随后因缺少 xcodebuild 停止；完整构建、
真实文件提供者／云目录协调、确认取消、选中态／VoiceOver、分享取消／iPad 布局、
选择及同 ID 替换后的 HUD 绘制／拖动／丢失通知补偿均待统一验收。
本批未安装、提交、推送或发布。下一批继续 JS 插件宿主、管理、权限与工具钩子，
之后接插件原生界面，再集中完成完整编译、运行回归和真机验收。

## JS 插件封闭计算核心（2026-12-04，尚未接生产宿主）

本批仅实现插件平台的第一层，不是整套宿主、管理或工具集成完成。
新增 `Apelin/Plugins/Runtime/APPluginRuntime.h/.m`、`APPluginValidation.m`、
`APPluginInternal.h` 与 `APPluginBootstrap.h`。应用 Debug／Release 链接系统
JavaScriptCore，三个头排除出资源；没有新增第三方依赖，也没有把 JS 引擎链进 daemon。
`Apelin/main.swift` 的 `.pluginHost` 仍返回 `EX_UNAVAILABLE`；主应用没有进程内回退
执行，已有特权 XPC 仍只接纳 `.application`，本批核心的唯一执行调用者是隔离测试。

固定上游 `04b7ef0d88eb61724de28a4502a2b5107149506d` 的运行时、清单、存储、IPC
及 Agent 工具桥已定点审阅：不能原样迁移其缺失状态默认开启、同 UID／root 即接受
socket 客户端、直接移动／解压可执行插件、裸文件系统／命令／网络／监听接口和主应用
内回退执行。上游的钩子直接改写工具参数／输出也不能绕过现有会话审批链；这里只保留
CommonJS `activate(ctx)`、工具和四个钩子事件的兼容概念，重新实现封闭基础层。

- 准备接口只接清单与入口字符串，不读取路径、不联网、不执行脚本；复制固定 UTF-8
  原字节，带域分隔和长度的 SHA-256 同时覆盖清单与入口。原输入后续改写不会改变准备
  对象。清单的语义相同但原字节变化也使摘要变化，版本号不是授权凭证。
- 本批清单为严格字段子集：schemaVersion=1、合法小写 ID、中文可用名称／描述、
  version、可选 author／localizedNames／localizedDescriptions、固定 backend.js、
  contributes.tools／hooks 和 permissions。未知字段、重复／转义重复键、未知能力、
  布尔冒充数字、危险／保留 ID、重复贡献均拒绝；不把上游 UI／settings／后台服务字段
  当成已经支持。声明的权限必须与贡献推导的 `tools.register`／`hooks.<事件>` 完全一致。
- 构造器和准备从不启用。激活还须显式 enabled、同一 reviewDigest 和完全相同的能力集。
  这不是可信授权记录的实现：后续人工授权适配器必须从主应用已核验的磁盘记录取得这
  三项，不能信任插件、RPC 或 Agent 自己回传的摘要／布尔值。持久化授权、导入更新、
  撤销同步尚未接入生产，不得让现有子角色开始执行。
- 纯 C JavaScriptCore API，原生函数只在可信引导闭包内；不向 JS 导出 Objective-C
  对象、路径、会话、审批、反射或任意 host 函数。当前只提供 ctx.pluginID、
  ctx.tools.register、ctx.hooks.on；没有 fs、exec、http、service、timer、UI、桌宠
  写入、主应用保活或实时活动桥。也不自动安装目录源或联网下载。
- 工具注册仅激活窗口内，最多 32 项；单事件钩子最多 8 个。本地工具名最多 32 ASCII
  字符，无连写／末尾下划线；对外名称由宿主按 ID 摘要派生 `xyzl_plugin_<摘要>_<名>`，
  满足既有供应商 64 字节规则，不接原样内置工具名，且不能自称 readOnly。
  参数模式只支持有界的 object／array／string／boolean／integer／number／null、
  properties、required、additionalProperties、items 和 enum，未知模式字段拒绝。
  布尔、整数、枚举类型和未知参数在进入 JS 前重新校验。
- 仅同步结果。工具只回 text／isError；四个钩子为 PreToolUse／PostToolUse／
  BeforePrompt／AfterTurn。PreToolUse 只能阻断和给理由，不能改写 arguments；
  其他事件只返回 prompt／note 附注数据，不自行发送模型提示、改写真实输出、触发任务
  或完成审批。来源 pluginID／reviewDigest 由原生封装，不能由 JS 结果指定。
  后续适配器必须继续走原 sessionID／approvalID 及完整权限链；blocked=false 不是批准。
- 清单 64 KiB、入口 256 KiB，单次输入及包括来源封装后的输出最多 64 KiB，JSON 最多
  4096 节点／16 层。先有界扫描再解析，重复键和非有限数字拒绝。可信闭包按自有数据
  属性逐节点编码，拒绝访问器、稀疏数组、循环、函数、符号、Promise／非纯对象；
  不用不可信 toString／toJSON，插件改写 JSON.stringify 不能伪造结果。Proxy 陷阱仍
  可能执行，因此编码也在同一 JS 执行预算内，不声称仅靠 JSON 就能隔离恶意脚本。
- 预算接口从当前已链接的系统框架解析；任一符号或线程 CPU 时钟不可用即拒绝执行。
  每轮激活、工具或整个多钩子操作使用固定 50 ms 线程 CPU 截止时间，每次实际 JS 调用
  前按剩余额度设置 JSC 中断，返回后复核累计量；中断有框架调度粒度，不是硬实时保证。
  回归曾抓到只设置一次 context group 时，多次 C API 重入会重启内部计时，不能累计
  限制的缺口，已改为同一截止时间。原生解析／编译和堆分配仍不是硬隔离，**这不是 OS
  沙箱，也没有 JS 堆内存上限**；真实执行必须等后续独立宿主监督和资源隔离验收。
- revoke 原子设置，不等运行锁；忙循环由预算回调终止，返回时优先报撤销。stop 幂等，
  清空工具、钩子和受保护 JS 引用，销毁 context；不调用可再次卡死的插件 deactivate。
  越权／重名／过量注册使整个实例失败关闭，脚本 catch 或 Promise 未处理拒绝不能抹掉
  原生拒绝标记。回归补齐微任务迟到注册的吞错缺口，Promise／async 忙循环预算亦实测。

复验入口 `bash Scripts/test-plugin-runtime-core.sh --device`：arm64／arm64e 严格
编译链接，ldid 签名后各执行 **430 项**真实 JSC 断言；另各用独立进程模拟预算符号
缺失，**5 项**拒绝执行断言通过。覆盖固定输入、摘要变化、默认不执行、能力集不一致、
中文纯工具、模式参数、名称冲突／预算、原生能力缺失、恶意结果／访问器／Proxy、
四事件限制、来源封装总量、顶层／激活／工具／编码／微任务忙循环、整轮多钩子累计
预算、撤销中断、实例隔离与停止失效。探针只运行合成脚本，不读取真实插件、偏好、
会话或系统服务；每个探针另有 45 秒测试看门狗，仅监管它本次启动的子进程。
失败只发生在断言／编译，没有本批崩溃；失败产物按脚本规则保留，不能当成应用构建。

另通过：13 项插件源码边界契约、51 项桌宠契约、27 项保护契约、全部 schema／摘要
夹具，Clang 静态分析无诊断；双架构既有各 327 项桌宠无窗口断言和工程实际解析通过；
九项安全静态检查、shell 语法与差异空白检查通过。18 份后台／实时活动／共享状态／
版本和依赖锁文件与 HEAD 逐字节一致；模型与固定上游原文一致，仍为 326 供应商、
9813 模型。`Scripts/test-plugin-runtime-core.sh` 已接集中 transcript harness。

`make check` 本批仍只通过 51 项先行清单，因无 xcodebuild 停止，不能记为通过。
完整应用编译／桥接和选择器审计、真实子角色认证启动、内存／崩溃资源监督、固定字节
存储与人工权限管理、生产动态工具和钩子审批适配、热更新及停用恢复均未接或未测。
下一批先补这些生产接点，再接插件原生界面；不以本批核心通过代替整套功能验收。
本批没有安装、启动生产宿主、提交、推送或发布。

## JS 插件固定字节存储与授权事务（源码与原生回归已接，生产仍关闭）

本节只更新上一节中“固定字节存储未接”的状态，不代表插件管理或生产宿主完成。
新增 `Apelin/Plugins/Storage/APPluginStore.h/.m`，仅隔离探针调用；没有设置入口、
生产 Swift 调用者、JS/RPC 桥或 daemon 能力。`.pluginHost` 仍返回 `EX_UNAVAILABLE`，
特权对端仍只接纳 `.application`。主应用不回退到进程内执行，也未启动任何真实插件。

- `APPreparePluginAtDirectory` 必须在未来文件提供者的协调读取回调内调用，只接单层
  `manifest.json` 和 `backend.js`，不接 ZIP、额外文件或外来 `authorization.json`。
  规范化根后固定 FD，使用 `openat`、`O_NOFOLLOW`、`O_NONBLOCK`；只读单硬链接
  普通文件，受既有 64 KiB 清单／256 KiB 入口预算约束。读完复核目录与文件身份、
  名字、大小和时间；UTF-8 必须可逐字节回编码，重复键等仍由原核心拒绝，不编译执行。
- 准备对象另保留清单原文本，存储不重新编码清单。真实数据根须已存在、当前用户拥有
  且其他用户不可写，只能创建直接子目录 `Plugins`；新建后同步父目录。存储逐操作
  检查根名字绑定，串行并取得非阻塞目录锁；不向磁盘保存本次解析出的绝对根路径。
- 每个插件是清单、入口与授权三文件的完整目录，快照覆盖三者原字节摘要和各自 stat。
  授权严格校验六个字段、真实布尔值、插件 ID、原清单＋入口摘要、规范完整能力数组与
  UUID 修订；缺失、损坏或不匹配均不载入，不默认启用。每次新增、替换、授权或停用
  都生成新修订；新增和任何重装／更新一律停用，即使 ID、版本、摘要都未变化。
- 授权只接受当前原生确认快照、明确审核的摘要和 `requestedCapabilities` 的原规范
  数组。回取执行输入前再次核验全部快照，只返回不可变准备对象，不创建运行实例。
  此记录不是密码学凭证，不能抵御同 UID 或 root 篡改；不能据此省掉后续宿主身份认证、
  OS／内存隔离和资源监督。已取回的字节不会随源变化，但不是持续有效的执行许可。
- 新文件以 0600 独占创建、处理短写与 EINTR、逐文件及目录同步，再用 `RENAME_EXCL`
  或明确确认后的 `RENAME_SWAP` 发布。交换后核对移出的对象，未知目标只在能安全
  回退时恢复，否则报告结果不确定并保留现场。清理只处理本次固定身份的普通文件及
  空目录，不递归，不扫旧事务。发布后同步、核验或清理失败不能说成未修改。
- 停用／移除只改变磁盘，不自动撤销已有运行实例。未来调用者必须先撤销、停止实例，
  再持久化并回读；发布前失败可能保留旧启用记录，发布后失败可能已停用，均不能猜测
  成功或据旧授权自动重启。当前没有监督器接点，不能把存储停用回归说成运行撤销验收。
- 列表逐条保留坏条目、大小写别名和旧事务并给出警告；新增最多 64 项（含未知条目），
  遍历最多 128 项，超限明确报错，不用假空列表覆盖磁盘，也不为腾预算删除用户文件。

复验入口：`bash Scripts/test-plugin-store.sh --device`。两架构严格编译链接、ldid
签名后各执行 **840 项**断言，覆盖固定来源、默认停用、原字节保留、同摘要重装、
同版本能力变化、授权严格类型与重复／转义键、旧快照、目录换绑／锁、链接／硬链接／
FIFO／嵌套／权限、短读写与 EINTR、遍历预算及逐项保留、最后一瞬目标替换及回退、
发布前后故障、父目录同步失败和授权／停用／移除的失败状态。探针只链接 Foundation，
不链接 JSC，不执行 JS，不访问真实插件／偏好／会话／窗口；45 秒看门狗只监管本次子进程。

既有 JS 核心两架构各 **430＋5 项**、桌宠两架构各 **327 项**无窗口绘制与工程解析
复验通过；插件边界 **18 项**、桌宠 **51 项**、保护 **27 项**契约、全部模式／摘要
夹具、九项安全静态检查、shell 语法及差异空白检查通过。存储和清单的 Clang 分析在
修复无效 UTF-8 授权解码的空值接口诊断后无诊断。21 份后台／实时活动／共享状态／
版本及全部依赖锁与 HEAD 字节一致，模型与固定上游原文一致，版本仍为 0.4.12／45。

已将存储探针和插件边界契约接到集中 transcript harness；有 Xcode 时会对两架构执行
`Tests/PluginRuntime/StoreBridgeCheck.swift` 的真实 Swift 6 iOS 类型检查，锁定原生
名称、合法空快照、NSError 和无 Data 返回接口。本机没有执行此桥接类型检查或选择器
审计，也没有运行整套 harness。`make check` 仍仅通过 51 项清单，随后因无 xcodebuild
停止；完整应用编译与生产启动／实际资源监督／人工管理页及停用恢复仍欠统一验收。
插件 ZIP、管理界面、认证传输、资源监督、生产工具和四类钩子审批适配留后续，不以本批
底层通过替代这些接点。本批未安装、启动生产宿主、提交、推送或发布。

## JS 插件认证子宿主与主应用监督（源码已接，真实隔离尚未验收）

本节更新上一节“认证传输、资源监督尚未接”的阶段状态。新增
`Apelin/Plugins/Host/APPluginChannel.h/.m`、`APPluginHost.h`、
`APPluginHostMain.m`、`APPluginHostClient.m`、`APPluginIsolation.m` 与
`Service/PluginSupervisor.swift`。严格 `.pluginHost` 现在分流到封闭原生入口，
仍须通过真实父应用、内核对端与隔离门禁；主应用启动只开监测，不扫描或自动执行记录。
人工管理页、生产动态工具／四类钩子的审批适配、插件原生界面仍未接。

- 客户端只接受当前原生授权记录及锚定存储，构造器不执行。固定 spawn 当前可信应用
  可执行文件及 `--plugin-host`，不继承 HOME、凭据或 DYLD 插入库；没有任意命令、
  路径、root 或 daemon 入口。每轮私有目录 0700、socket 0600。继承 FD 3 只发现
  端点，子角色重新 connect；不能用 spawn 前 socketpair 伪造子进程内核身份。
- 双端核对 audit token、PID 代次、六个 mobile 凭据、完整 argv 角色及 root 所有的
  同一可信执行文件；父端绑定本对象新 spawn 且未回收的直接子进程。每次 recv 前及
  帧头／正文解释前后重新校验。帧头固定 24 字节，版本、操作、单调序号、大端长度和
  保留位严格校验后才分配正文。源码包仍受 64 KiB／256 KiB／4096 字节三段预算，
  请求／结果最多 64 KiB；沿用重复键、深度和节点门禁，整轮启动／请求各四秒。
- 子角色在接收清单与源码之前申请默认拒绝沙箱，限制 core、文件写入、FD 和 CPU。
  系统库／符号缺失、限制回读未生效、申请失败都关闭。不能只信 sandbox_init 返回：
  须先证明本执行文件可读，申请后实际 open 被 EACCES／EPERM 拒绝，且文件读写、
  exec／fork、网络、Mach 查询都明确拒绝。no-sandbox 或补丁忽略申请时不执行，
  不回退主应用。**本机未申请真实生产沙箱**，profile、现有连接及 JSC 的兼容性仍欠；
  不支持时维持不可用，不放宽配置迁就测试。
- 父端等待 I/O 时按 20 ms 轮询采样真实 footprint 和累计 CPU，空闲监测约一秒；
  256 MiB、八秒 CPU、三十秒存活租约或证据不可读即撤销，核心仍用每轮 50 ms CPU。
  这是采样监督，不是 JS 堆硬上限或硬实时保证，瞬时分配可能先超限或被 OS 杀掉。
  子宿主空闲十秒、父身份消失或通道关闭后退出，不是长期后台服务。未实际制造 OOM。
- 发源码前和每次派发前后复核存储快照及修订，执行期间撤销或换包则丢弃结果。
  revoke 只写原子位。停止先 waitpid，只向本对象尚未回收的直接子进程发固定 SIGKILL；
  ECHILD 不发信号，读取错误不当作退出，无法回收则保留句柄，不能释放槽位另建实例。
  端点改权限前后比较 inode，只清理本轮身份未变的 socket／空目录，不扫历史残留。
- Swift actor 使用票据和最新状态隔离迟到启动／请求回调，取消不复活旧实例。最多四个
  槽位、同插件至少隔五秒且每分钟三次，本轮历史最多 128 个 ID；失败不重置预算、不
  据旧授权自动重启。不新增后台断言，不改变通知、桌宠或实时活动；只返回纯计算数据，
  不批准／作答／停止任务，不改写已审批参数，后续仍须保留原会话的完整审批链。

复验入口 `bash Scripts/test-plugin-host.sh --device`：两架构全部生产模块严格编译，
并以完全无测试宏的对象链接通过，生产产物未加载。测试另编同源对象，仅在强制包含
的测试头替换夹具可信文件判定、项目内端点位置、隔离申请和故障注入；生产无测试开关。
探针均链接后先 ldid 签名，45 秒外层看门狗只启动项目内夹具，不访问真实插件／会话。

- arm64／arm64e 各 **246 项**宿主断言通过：真实子进程／内核 peer、中文工具及钩子、
  错误代次在读前拒绝、分片时限、真实授权修订在派发前变化和结果头返回后撤销、
  忙循环／执行中撤销、隔离拒绝／慢启动／退出、真实资源采样、注入超内存／缺资源
  接口／waitpid 证据不可读，以及真实子进程回收证明。
- 两架构各 **368 项**隔离门禁替身断言通过：缺库／缺符号、原本不可读、资源限制失败
  或被忽略、申请失败与缓冲释放、no-sandbox 忽略申请、文件不存在不算拒绝、任一
  禁用能力仍放行及查询错误。未申请真实沙箱或改变系统限制，**不等于 OS 隔离验收**。
- 原生回归发现本机 SO_ACCEPTCONN 返回 ENOPROTOOPT，已改受支持的 SO_TYPE；
  端点只是发现信息，内核认证未放宽。失败仅断言或编译，无本轮崩溃；诊断产物保留。
- 插件契约 **26 项**、桌宠 **51 项**、保护 **27 项**、全部模式／摘要夹具通过；核心
  两架构各 **430＋5 项**、存储各 **840 项**、桌宠无窗口各 **327 项**复验通过。
  生产宿主 Clang 分析无诊断，十项适用安全静态检查、shell 语法和差异空白检查通过。

宿主脚本与 `HostBridgeCheck.swift` 已接集中 harness。新 Swift 仅语法解析通过，
真实 Swift 6 iOS 类型检查、桥接／选择器审计和整套 harness 未执行；make check
仍只通过 51 项先行清单后因缺 xcodebuild 停止，未降低门禁。完整应用构建、生产认证
启动／沙箱／现有连接／JSC 兼容性、Swift 监督快速取消／代次／节流、真实内存压力和
主应用退出行为仍欠统一验收。21 份后台／通知／实时活动／共享状态／版本及全部依赖
锁与 HEAD 字节一致，模型与固定上游原文一致（326 供应商、9813 模型），版本仍为
0.4.12／45。本轮未安装、启动生产宿主、提交、推送或发布。


## JS 插件人工管理与先停后写（源码已接，界面及生产操作尚未验收）

本节更新上一节中“人工管理页未接”的状态；这批管理页面不是插件声明的原生界面或
全局插槽，也没有接入生产动态工具与四类钩子审批链。这两类仍属源码未融合，不是测试欠项。

- `Apelin/Plugins/Management/APPluginManagement.h/.m` 为原生存储增加只读确认对象与
  一次性管理 session。确认绑定本次 owner、固定清单与脚本字节、旧目录及授权快照；
  任一次本 owner 的提交先消费再检查和写入，失败也不能重放，须回读后另行人工确认。
- 导入、替换（即使同版本同字节）一律停用；授权只保存本摘要的完整能力，不启动。
  提交成功必须回读校验 ID、摘要、完整能力、启用值、新授权修订及真实目录快照；
  删除必须回读空位，故障不能当作成功或“磁盘未变”，也不恢复旧实例。
- `PluginManagementService` 只在串行队列操作原生存储，确认包装不接受页面重建的
  摘要或能力。文件操作入队后取消仍等原生提交与回读结束，不能抢先释放维护租约。
- `PluginMaintenanceLedger` 在监督 actor 内建立有界代次票据；同 ID 在第一次异步
  停止前即进入维护，直至停止、提交及回读全部结束才释放。新启动、派发及迟到结果
  都查维护状态；旧票据不能解除新维护。停止失败保留原监督句柄，不执行存储写入。
- 设置新增独立“JS 插件”入口，原微信 ClawBot 渠道分开。中文列表、详情与完整确认
  位于 `Apelin/Interface/Settings/Plugins/`；列表或快照回读失败只保留旧显示，不能
  用旧显示授权、启动、停用或删除，但可手工停止原监督句柄。摘要及能力不截短。
- 目录选择经 `SecurityScopedFileReader.coordinateRead` 固定字节，确认页不保留来源
  URL 或再次读取来源。只支持 manifest.json、backend.js 两个普通文件的单层目录，
  不接 ZIP、下载或额外文件。准备导入可建立空存储目录，但不安装、授权或运行插件。
- 启动是详情中的另一项明确人工操作；保存授权不启动，主应用启动或监测也不列举并
  自动运行插件。失败仍关闭，不回退主应用执行。现有短寿命、隔离和资源门禁不变。

本机实际执行的验证：

- `bash Scripts/test-plugin-management.sh --device`：arm64、arm64e 严格编译链接，
  生产管理对象无测试宏独立编译；签名后的 Foundation 合成目录探针各 **156 项**通过。
  包含一次性及并发重放、失败消费、来源改写不影响冻结字节、同字节重写使快照失效、
  发布前后及回读故障、跨页面空位／授权竞争、删除后同 ID 同字节重新导入时旧确认失效。
  不链接 JSC、不读取真实插件、不启动任何生产宿主。
- 插件源码安全契约 **35 项**、桌宠契约 **51 项**、保护契约 **27 项**及全部模式／
  摘要夹具通过。新增九份管理及回归 Swift 文件仅 `swiftc -frontend -parse` 通过，
  **不等于 Swift 编译、类型检查或并发断言执行**。生产管理 Clang 静态分析无诊断。
- 可访问性、stale 键、字符串格式、shell 删除守卫、持久化读取、动态 Data、会话配对、
  退役应用、launchd 路径和 GPU 权限十项适用静态检查通过；shell 语法、已跟踪差异与
  新增管理文件的空白检查通过。21 份后台、通知、实时活动、共享状态、版本及全部
  依赖锁逐字节与 HEAD 一致；版本保持 0.4.12／45。

`Scripts/test-plugin-management.sh` 已接集中 transcript harness。Xcode 分支对 iOS
双架构执行 `ManagementBridgeCheck.swift` 真实桥接类型检查，并签名执行直接编译
生产租约模型的 `PluginMaintenanceCheck.swift`。后者用可控 actor 暂停替身检查停止／
写入／回读期间的竞争、故障和取消，有四十五秒看门狗；不以模型替身代替真实监督器。
这些 Swift 断言和桥接本机均未执行，脚本明确提示未执行，不把解析算作通过。

未验收项及验收入口：

- 完整 Swift 6／目标 SDK 编译、桥接／选择器审计、维护并发模型及集中 harness：在
  具备项目所需 Xcode 的环境执行。`make check` 本机只通过 51 项先行清单，随后因
  缺少 xcodebuild 停止，门禁未降低，仍欠首次可执行环境的完整检查。
- 列表、详情、确认取消、长摘要、完整能力、动态字体与 VoiceOver：构建后从设置 ▸
  JS 插件逐页操作；核对返回取消不提交、失败旧显示不可操作、确认只能尝试一次。
- 本地及 iCloud 目录协调：选合成目录，取消或在确认前后更换来源／目标，核对固定字节、
  失败提示与回读，确认没有自动授权或启动。
- 真正的授权／单独启动／停止／停用／移除及快速交错取消：在获准的生产测试中核对
  实例回收、整轮先停后写、隔离拒绝、旧结果丢弃、失败不重启及真实磁盘授权状态。

本批未安装、运行生产宿主、提交、推送或发布，也没有系统服务或权限变更。剩余源码融合
仅继续生产动态工具／四类钩子审批链（保留原会话及审批身份，参数改变重新审批），然后
接插件声明的原生界面、全局插槽及停用恢复；完整构建与真机验收仍按约定最后统一进行。

## JS 插件生产动态工具与四类钩子（源码已接，统一验收仍欠）

本节更新前批“生产动态工具／四类钩子未接”的状态，不代表完整编译或功能验收通过。
新增 Operations/AgentPlugins.swift、AgentPluginHandler／AgentPluginRelay、
PluginAgentBridge、ToolRunner+Plugins、ChannelHostBackend+Plugins，并接入原会话、
监督器及独立追踪。插件声明的原生界面、全局插槽与对应停用恢复仍属源码未融合。

- 封闭协议新增 agentPluginCatalog、agentPluginDispatch、agentPluginSync、
  agentPluginReply。前两项只接服务原 sessionID 的开放 Agent worker；sync／reply
  仅已认证主应用可调用，所有请求拒绝描述符。daemon 只持有纯数据邮箱，不加载 JS、
  源码、路径或命令，不授予 root、内置工具能力或代批权限。
- 主应用只发布人工明确启动、认证成功且未维护的内存实例；ID、版本、reviewDigest
  与启动 UUID 票据一同绑定。派发前、原生 I/O 前和返回后复核实例、维护及原截止时间。
  不扫描旧授权自动运行，不读取日志恢复派发，没有实例和任务时不持续向 daemon 心跳。
- 三种批准模式均在原会话逐次审批每个插件输入，保留原 approvalID／sessionID；没有
  session／preset 授权。卡片完整绑定 requestID、toolCallID、插件 ID／版本／摘要／
  实例、成员、输入种类及原 JSON 全文。宿主从真实任务日志读取原批准事件，逐项核对
  工具、项目、工作目录和全部输入，再消费一次；不能复用或转授内置工具批准。
- 三秒心跳租约、八秒派发期限；最多四实例、十六待回请求、4096 个已用请求 ID。
  快照总量 256 KiB，单输入／输出及含全部输入的批准封装各 64 KiB；JSON 4096 节点、
  十六层，转义重复键亦拒绝。应用 epoch 和单调序号防回放，领取后不重投；回复绑定
  claimID、完整 invocation、epoch 和原 deadline，第一次匹配回复先消费再验证，坏
  结果不能修正重放。身份、租约、来源或隔离证据失败均关闭，不回退主应用执行。
- 原会话停止先设宿主栅栏，连尚未入队的旧批准也拒绝；只有下一条合法输入才解除，
  同时以真实任务序号截断先前插件批准。停止／截断记录最多 1024 项，超限拒绝新插件
  派发，不清空旧记录或改变内置批准。Runner 另以停止代次跨批准等待、回传、提示准备
  和多插件循环，防止停止后新开下一张卡片。失败、取消和断联均不自动重放。
- 工具目录只在消息边界刷新，拒绝内置／MCP／代理工具扩展重名，永远不是 readOnly。
  旧闭包不能投给同 ID 新实例；JS 只有明确批准的纯数据，不持有 transcript、图片、
  附件、会话、审批或 backend。凭据保存命令的参数不传给任何前后置插件钩子。
- BeforePrompt 只为原输入附加明确注明来源的插件数据，批准后再核对停止和队列修订。
  PreToolUse 只能阻断，原 arguments、facts、fingerprint 和内置批准链保持不变，
  不接任何新参数。PostToolUse 由实际 toolExecutionEnd 触发，含成功／错误／拒绝的
  真实 isError 和有界文本摘录；原 toolCallFinished 先保存，附注之后另记，绝不覆盖
  原结果、附件或错误。每个实际开始的调用只取一次临时参数，回合结束即清，不从历史
  回放触发；暂存最多 128 项。AfterTurn 只接结束原因，停止不新开收尾审批。
- pluginAnnotation／pluginDiagnostic 独立持久化、转发及画在原会话追踪；不改 toolRows，
  不把附注失败写成原会话 error，不触发配额／网络恢复，不发送新任务或完成审批。
  没有新增后台断言、主应用保活、通知、桌宠或实时活动职责。

本机实际检查：新桥安全契约 24 项、既有插件 35 项、桌宠 51 项、保护 27 项及全部
模式／摘要夹具通过；可访问性、持久化读取、动态 Data、shell 删除守卫、会话配对、
退役应用、stale 键、格式参数与 launchd 路径九项适用安全检查通过。脚本语法、跟踪
差异空白检查通过。新增协议、邮箱、处理器、监督器、应用桥及通道文件直接语法解析
通过。旧前端对 ToolRunner／AgentSession 各六条、AgentWorker 两条诊断，与去尾逗号
后的 HEAD 类型及数量一致；新增 Testing 宏文件原文不能用旧前端解析，只验证去宏
标记的临时兼容副本，不是宏展开、Swift 编译、类型检查、链接或并发模型执行。

已补并挂接集中验收：AgentPluginWireTests 六组协议／来源／预算用例，
PluginApprovalTests 六组直接调用生产 Runner 的逐次批准／计划拒绝／阻断／旧实例／
停止／真实后置错误标志用例；AgentPluginRelayChecks 直接编译生产邮箱，覆盖真实
CallerPolicy、一次领取、坏回复消费、未入队旧批准、下轮重放、撤销、过期及代次。
聊天 TraceStep 模型补独立附注、原结果不变和诊断不改会话状态。这些 Swift 用例本机
均未执行。make check 本批只通过 51 项决策清单，随后因缺 xcodebuild 停止；完整
Swift 6、桥接／选择器审计、模型与集中 harness 执行仍欠首次可执行环境，不降门禁。

十五份后台／实时活动／共享状态／版本和全部依赖锁与 HEAD 字节一致，仍为
0.4.12／45。模型直接与固定提交 04b7ef0d88eb61724de28a4502a2b5107149506d 的
Luros/Resources/models.dev.json 比较原字节，一致：326 个供应商、9813 个模型。
Attachments/luros-1.0.4/head 是更早的副本，不能用它误判当前固定模型；统计层级应
为根 models → 供应商 → 模型，不是根三字段或供应商.models。本批没有重写模型。

未测试：完整构建后获准手动启动合成插件，在原会话检查目录刷新、四钩子逐次卡片、
拒绝／停止、换实例、撤销、主应用断联、短租约、真实输出与独立附注、动态字体及
VoiceOver；原宿主真实 OS 隔离、资源压力与监督竞态也仍欠统一验收。
本批未安装、启动生产宿主、提交、推送或发布，未以静态契约代替以上真机结果。

## 插件 HTML 多资源面板与冻结资源读取（源码已接，统一验收仍欠）

本节记录独立 HTML 插件面板、资源归档导入及受限消息通道已经接入源码；不代表完整
Swift 编译、WebKit 渲染、生产隔离或设备操作已验收。

- 插件清单的 `ui.entry`、资源路径、类型与预算在准备时严格检查；目录／ZIP 的资源字节
  固定在导入快照中，随清单与审核摘要原子存储。经授权的 `panelFilesForRecord` 回读
  只返回内存字节，不向 WebView 传来源 URL 或目录。替换、授权修订变化或停用后，旧
  快照不能继续启动面板。
- 详情页单独打开当前实例的面板，不自动启动插件。`PluginHTMLPanelSnapshot` 持有
  启动时冻结资源；`WKURLSchemeHandler` 只按当前实例 UUID 与清单内键返回字节，不做
  URL 到文件路径转换。相对资源使用专用 scheme；导航拒绝其他来源、弹窗和非主框架。
- HTML 响应注入限制网络的 CSP，并在 WebKit 编译成功的内容规则后才创建视图；不允许
  HTTP(S)、连接、表单、对象或外部 frame。WebView 使用非持久数据存储；交互停用时
  停止加载，实例恢复后只重载冻结内容，离开面板时撤销消息 handler 和委托。
- `ctx.ui.onMessage(handler)` 仅在启动注册阶段、具备 `ui.register` 时接受一次。网页
  桥只提供插件标识与 `invoke(method, payload)`；主框架、scheme／实例来源、当前代次、
  深度、节点数、字符串及 JSON 总量均检查，每面板最多一个未完成调用。消息只抵达该
  插件自有运行时 handler，结果再次校验实例与授权修订；不提供会话、内置工具、审批、
  文件、网络或系统服务能力。
- 详情入口与 HTML 面板状态通过现有插件 UI 更新通知同步；面板不改变既有原生插槽、
  审批控件、聊天主题、Live Activities 或桌宠行为。导入仍需用户从目录／ZIP 选择并
  经完整人工审核；安装默认停用，授权不启动。

本机实际检查：arm64 与 arm64e 上，插件存储／授权各 **875 项**、原生界面各 **211 项**、
封闭运行时各 **430＋5 项**、隔离替身各 **368 项**、宿主各 **256 项**及管理各 **156 项**
回归通过；插件源码安全契约 **37 项**、Agent 消息契约 **24 项**通过。新 Swift 文件及
桥接探针仅 `swiftc -frontend -parse` 通过；SDK 头确认 WebKit reply handler 可异步导入，
这不替代 Swift 类型检查或编译。脚本语法检查通过。

`make check` 通过 `CHECKLIST.md` 全部 51 项先行清单后，在 Makefile:259 因环境缺少
`xcodebuild` 停止；未运行完整集中 harness，也未降低门禁。双架构真实 Swift 6 桥接、
可选择文件的 UI 验证、WebKit 资源渲染／外链拦截、生产沙箱、真实启停撤销与快速恢复
仍欠在具备 Xcode 的环境完整构建并于设备验收。本批没有安装、启动生产宿主、提交、
推送或发布。

## 桌宠身份认证栈占用修复（2026-12-05）

388 版复现的主应用与 HUD 身份读取路径曾在工作线程栈上暂存完整参数／进程快照；
参数数组最大 32 KiB，层层结构体复制使小栈线程触及保护页。现将 C 解码、进程读取、
审计 token 验证和 socket 匹配的临时快照放到私有堆缓冲，只有完成全部既有身份复核后
才复制到调用方输出；每条失败路径仍保持输出清零。Swift 快照改为引用计数的只读堆存储，
身份只通过 C 的小型字段投影读取，Swift 值复制不再拷贝原生大数组。角色、PID 代次、
凭据、可执行文件和对端路径检查均保持失败关闭，没有扩大权限或放松认证。

本机回归：生产 C 读取器增加 16 KiB 栈帧编译门禁；arm64／arm64e 各 283 项进程身份
断言通过，其中 64 KiB 带保护页线程反复执行有界参数解码、真实进程读取、内核审计 token、
真实本地 socket 对端与失败清零。原生控制协议各 196 项、状态镜像各 52 项、无窗口 HUD
绘制与资源读取各 327 项通过；桌宠源码契约 54 项及插件隔离契约 37 项通过，Clang 静态
分析与 Swift 前端语法解析通过。Swift 类型检查因本机 Swift 前端无法加载 iOS 标准库而
未执行；`make check` 在 51 项先行清单通过后因缺少 `xcodebuild` 停止。未构建或安装新
应用包，未在设备上启动主应用／HUD，持续闪退是否消失仍须新包与实际启停验收。

## 桌宠状态租约的闭连竞态修复（2026-12-06）

用户补充的条件是后台场景：关闭既有保活时一直不显示，开启后偶尔显示几秒；前台还未
实测。不能由此把整个故障归为系统挂起，更不能自动开启保活。只读无暂停采样确认，
本次运行中源对账时间持续推进、监督器继续生成序号，但 HUD 的接收时间长时间不推进。

`LPPetControlServer` 的真实异步分支在发送应答后立即关闭 FD，而客户端 `ReadFrame`
在收完应答后仍须重新核验内核对端。本机原生服务器回归中，服务端认证、收帧与回包
成功，客户端却收到 `ESTALE`；仅在测试中延后释放服务端 FD 即可恢复，确认是闭连
时序竞态。旧协议单元测试等客户端线程结束才关闭服务端 FD，因而没有覆盖真实顺序。

生产修复只在 `Shared/PetControl/PetControl.c` 增加有界闭连同步：服务端把发送应答和
等待 EOF 放在同一 800 ms 应答期限内；客户端完成既有的最终内核身份复核和帧校验后
才 `shutdown(SHUT_WR)`，允许服务端释放端点。没有固定延时、额外操作码、第二条报文
解析或失败后的认证降级；附加字节立即拒绝，拒不释放写端的客户端到期退出。序号、
epoch、来源身份及八秒租约均未改，过期内容仍不能由迟到心跳复活。不改变主应用后台
策略、实时活动或插件。应用被系统挂起后无法依靠这项传输修复继续发布状态。

新增 `Scripts/test-pet-control-server.sh --device`，直接编译生产异步服务器、协议和
镜像，只以测试强制包含头把端点位置替换到项目临时目录。授权夹具检查自身完整内核
身份；生产 Swift 的主应用／HUD 角色绑定仍由原有回归覆盖，不冒充已实测完整监督链。
arm64／arm64e 各 159 项断言通过，覆盖连续十秒探活／心跳、授权拒绝、旧包、八秒
过期、完整新快照重连、明确断线及窗口就绪切换。协议各 227 项、镜像各 52 项、内核
身份及小栈各 283 项断言通过；桌宠 62 项和插件 37 项源码契约、Clang 静态分析、shell
删除守卫与语法检查通过。新服务器回归已接入统一 harness。

本机 `make check` 仍在通过全部 51 项先行清单后因缺少 `xcodebuild` 停止；完整应用
编译、更新包后的真实前后台持续显示、审批状态切换及锁屏隐藏／恢复仍须验收，不能以
上述无窗口测试宣称全部问题已解决。

## 桌宠后台状态与唯一监督迁移（2026-12-06，源码及原生回归）

本节取代前文“主应用持有监督器及发布镜像”的阶段设计：主应用只提交桌宠设置，
`apelind-session` 持有唯一 `PetHUDSessionSupervisor`，HUD 只接收认证后的展示与精确退出。
这不是主应用保活；没有增加后台断言、通用 worker 权限、审批或作答能力。

- 决策登记：封闭协议新增 `petHUDConfigure`／`petHUDStatus`，域为 `petHUD`，由
  `PetHUDHandler` 处理。两者仅接受代理从真实主应用 XPC 审计身份产生的内部
  `ChannelApplicationPeer`；worker、内部无来源的 `.app` 请求和控制台均不能调用。
  HUD／插件角色仍在通用 XPC 解码前拒绝。
- `TaskRegistry` 在接纳新任务、元数据及事件的同一次 actor 调用中更新
  `PetHUDTaskProjection`；不读会话历史或正文。历史事件、结束后的残包、旧任务及旧
  序号不能复活审批。镜像菜单 24 项、单会话待处理项 8 个、工具 ID 32 个，真实工作
  数量不按菜单上限截断；原 sessionID／approvalID 保留，问题仅保留显示标记。
- HUD 从自身已认证的规范化安装位置确定后台根，只启用 daemon 授权分支，不把 root
  父进程当作主应用。后台来源以本地 socket 审计代次及 root 保护的安装文件认证，
  绑定后不回退同 UID／主应用；交接须取得旧审计代次 ESRCH。帧头、正文和应答仍有
  前后身份复核、800 ms 界限、最终半闭连同步及八秒硬租约，迟到心跳不能复活旧审批。
- 四种生命周期与启停票据仍用生产 `PetHUDLifecycle`；后台只创建固定 mobile HUD
  子角色并隔离进程组，窗口就绪与原实例退出分别取证。自行启动前用
  `APDaemonProcessIsSessionHost` 检查完整 root 凭据、可信执行文件及唯一 `--session`
  参数，不能经过主应用角色解析器。重试预算未放宽。持有桌宠期望或实例才计入宿主
  留存；任务初始化 gate 未开前不把未知状态当成零任务。关闭监督先等待在途 I/O，
  随后只探测和请求停止，不再发布或续租。
- 设置须带本轮 `expectedEpoch` 及单调 `intentSequence`；`PetHUDIntentOrder` 在内核
  重读之后、落盘之前拒绝乱序及跨来源迟到请求。同一实例并发首次同步的 nil 快照不
  丢弃较新序号，换实例仍须原实例退出。客户端的旧成功、失败与状态回复都不能覆盖
  新选择。手动点击不持久化，换宿主不重放；没有已读宿主轮次时须重新读取后再次点击。
- `Scripts/test-pet-daemon-control.sh --device` 只由 mobile 编译并签署项目临时夹具；
  `--run-fixtures <本次目录>` 须另行批准 root。夹具临时保护的仅是项目内 install 树，
  退出时还原原权限；不触碰生产端点、系统服务或实际偏好。两架构各通过身份／传输
  226 项及生产异步服务器 116 项，后者包含持续十秒续租、真实 root 来源退出后新来源
  完整快照接管、同 UID 拒绝、八秒过期及禁止向主应用源降级。

本机另复验两架构进程身份各 283 项、协议各 227 项、原异步服务器各 159 项、内存镜像
各 52 项；HUD 无窗口绘制各 327 项、偏好各 177 项；桌宠源码契约 68 项、插件 37 项、
插件会话桥 24 项和保护 27 项通过。
身份／传输／控制服务器／镜像的双架构 Clang 静态分析无诊断，新增 Swift 语法解析通过。
Swift 生产模型、协议编解码、控制台拒绝及角色权限回归均已接入既有 harness，但本机
没有可用的 Swift 类型检查和执行环境。`make check` 仍在 51 项清单通过后因没有
`xcodebuild` 停止；完整应用构建、Swift 模型执行、新包安装后的保活关闭持续更新、
四模式快速切换、原会话回跳及点按／拖动／锁屏隐藏恢复仍欠验收，不能记作功能完成。

本批末尾补充：设置页的明确变更会立即生成新意图序号，不被在途轮询吞掉；状态请求
返回后重读实际偏好。HUD 本次启动若明确以“总开关关闭”状态正常退出，后台只在
waitpid 确认且启动配置代次仍一致时撤销旧 enabled，不能将任意崩溃／退出当作关闭。
28 份变更 Swift 文件的临时副本逐一去除旧前端不支持的参数尾逗号后语法解析通过，
不是 Swift 类型检查或执行。原 HEAD 的后台测试仍写死已移除的 `.background` 分组，
只读 HEAD 单项复现同样失败；现改为检查后台运行是唯一独立行且跳转独立控制器，
同时检查桌宠跳转独立控制器，没有改设置布局、后台策略或实时活动。

## Android QEMU 固件入口停滞（2026-12-12，真机隔离诊断）

QEMU 10.0.12-utm 的 iOS TCG 启动须显式设置 `split-wx=on`，使用自带的读写／执行
双映射 JIT。当前 Android W^X shim 下，默认单映射只翻译固件地址 0 的首条跳转，
CPU 不前进、串口为空；VNC 连接只显示占位画面。只取消 shim 则在 JIT 缓冲分配
时报 Invalid argument。开启 split-WX、其他参数不变，本机约两秒产生超过 1 MiB
固件指令跟踪，完整镜像能进入 Linux、Android init、APEX 解压、图形与开机动画
服务启动；这不证明 Android 桌面或 ADB 可用。

生产参数集中于 `AndroidLocalRuntimeService.qemuTCGAcceleratorArgument`，Swift
断言与 `python3 -I -B Tests/AndroidIntegration/test_contract.py` 防止退回默认
单映射；16 项源码契约通过。`make check` 通过 51 项清单后仍因本机没有
xcodebuild 停止，Swift XCTest、完整构建与安装后预览仍欠验收。

固件对照不挂载 Android 磁盘；完整测试用 snapshot、项目 .build 下的临时文件与
独立 ADB 端口，不更改已安装引擎或服务。八分钟回归未取得 boot_completed=1，
ADB 持续 offline；串口显示 system_server 看门狗输出及 zygote 重启，后续原因未
定位，不能只当首次启动慢。测试进程与临时 ADB 已关闭；原 NVRAM 和两块磁盘的
大小／修改时间未变。忽略的 .build/android-splitwx-acceptance.json 与
.build/android-splitwx-serial.log 保存本轮诊断，继续调查从这些后续日志开始。

## 原版 0.4.13 选择性接入（2026-12-13，源码阶段）

只接入固定原版 aed2d1e7 的附件解压、上下文计数与依赖更新，不合入 Wave 2 重构。
file_extract 经现有 AgentHostBackend、文件域 archiveExtract 和环境 worker 执行；宿主
以已登记会话验证项目归属。项目及普通聊天的归档仅发布到不存在的新文件夹，暂存区
完整解压后独占重命名；限额 2 GiB／10 万条目，跳过 .git 目录及指针文件。默认 SDK
导入不启用这项过滤。保留安全解压器原边界并检查硬链接源父目录；支持中文 Windows
文件名及 ZIP／IPA、压缩 TAR、7z、RAR、CPIO。解压 IPA 不安装应用。

kwwk 固定 0.1.164（2b7cf9cb），会话只做压缩 API 迁移。真实 currentUsage 使用有效
提供商用量锚点加后续消息估算，无有效锚点才完整估算；75% 自动／50% 提示阈值不变。
保留错误分类、配额、网络恢复、会话恢复和本地目录叠加。六份锁文件与上游目标一致，
NIO 保持 2.103.0，许可证只同步对应增量，融合版自有许可保留。

新增包内回归 ProjectArchivesTests、ArchiveFileToolTests、ArchiveBackendTests、
ContextUsageTests、CompactionCancellationTests；现有服务表、审批矩阵、宿主归属和
聊天标题测试补新操作。在具备 Xcode 的环境执行 make check、make harness 和两包
swift test，再完整构建主应用及真机验收。本机无法编译 Swift，当前独立逆向扩展的
构建入口不证明主应用构建。

实际通过：持久化读取、Objective-C Data、Shell 删除守卫、聊天配对、可访问性、格式
字符串、陈旧目录键和完整翻译检查，schema／摘要夹具，以及安卓 16 项、插件桥 24 项
源码契约。锁定及许可证本地子集检查通过；远程 checkout 的完整许可证仍待 CI。
make check 通过 51 项清单后缺少 xcodebuild 停止。模板 no-build 检查随后因环境没有
/private/tmp 停止，未改系统目录或降低门禁。tree-sitter C 检查器已编译签名作基线
对照，但旧 grammar 不支持 Testing 宏等现代语法，不算 Swift 语法或类型检查通过。

本批未安装、提交或推送；附件实际解压、聊天标题、真实计数、自动／手动／工具压缩
取消、登录及更新依赖的旧版 iOS 行为均未验收。实时活动实现、快照及发布器未改；
共用工具图标仅补新枚举的既有兜底映射，不改现有工具图标或布局。


## 原版⑤④⑦⑥⑪⑫选择性修补（2026-12-13，待完整构建）

继续用户已确认的小范围顺序，不搬入上游统一检查器或 Wave 2 大重构。三个取消计时器
Patience、TaskRegistry.attach、ToolRunner.untilCancelled 在睡眠抛出取消时直接退出，
不继续触发超时；既有 worker 隔离、停止宽限及未合作任务的结束策略保持原样。

工具链摘要校验参考 36fe7f3c0：完整摘要匹配优先；只在内存中还原运行标记及薄动态库／
模块库的重签名。重签前逐页验证 SHA-256、4 KB CodeDirectory，再用既有唯一签名器
重建，最后仍须匹配清单的整文件 SHA-256；校验期间取消继续抛出。可执行文件不走库
重签兼容；安装文件及清单不改写。RuntimeBrandTests 新增 dylib／bundle 重签接受、
篡改和篡改后重签拒绝、可执行文件拒绝及不改写安装文件断言，尚未在可运行 Swift
Testing 与 codesign 的主机执行。

保留独立 Scripts/check-persisted-reads.py，新增跨行 guard 解码失败返回空值、无 throws
的自定义 Decoder 初始化器检查。9 项正反例通过；原逐条读取和空值回退规则仍在。
只读微信 worker 回复、Android 默认版本读取在原点说明不写回。模型排除偏好保存前
将无法解码的原始 Data 备份到独立偏好键并核对；失败不覆盖原值，编码失败不清空。
Tests/ModelPicker/ModelExclusionsCheck.swift 使用随机独立偏好域验证真实保存路径，
经 Scripts/test-model-exclusions.sh 接入 make harness，未触碰真实偏好域，待主机执行。

设备运行器参考 36fe7f3c0：确认空闲后先关闭 App，再投递脚本，然后仅启动，避免已
领取的脚本被冷启动中断；关闭失败不得上传。新增 toolchain-in-use 前置条件，删除
测试遇到其他项目占用时跳过，仅扣除本次确实会先清理的测试项目，--no-setup 不扣除。
迁移项目套件自建 Transfer Original，不再依赖 I3 Chain Tweak。8 项离线行为回归通过；
37 份控制台脚本清单检查通过。运行器未连接或操作设备，迁移与占用保护的实际设备
回归仍欠。

⑪不适用项明确保留本地：本地目录仍有六个工具链版本，不照搬 fce262b30 的五版本
断言；Git 提交回归已逐次传入作者，不加修改全局作者的步骤；前台切换测试未采用
上游统一助手的 50 毫秒短超时，不照搬 5dea44bab。用户文档仅更新运行器条件和用法。

本轮实际通过：17 项新 Python 回归、安卓 16 项及既有融合 13 项源码契约；可访问性、
持久化读取、Objective-C Data、Shell 删除守卫、聊天配对、格式字符串、陈旧字符串、
完整翻译检查；新 Shell 回归脚本语法、make -n harness 和 git diff --check。make check
通过全部 51 项清单后因没有 xcodebuild 停止，完整门禁仍欠第一台可运行 Xcode 的主机。
旧 Swift 5.7 前端仅用于临时副本语法解析，去参数尾逗号后 Patience、TaskRegistry、
RuntimeBrand、模型偏好与新增偏好回归等可解析；ToolRunner 与 HEAD 同有六处不支持
的新语法，RuntimeBrandTests 含旧前端不识别的 Testing 宏。上述均非类型检查、链接、
Swift 测试或真机效果证明。取消／超时、库重签兼容与篡改拒绝、偏好备份和运行器设备
行为仍需完整构建和实测。实时活动、桌面小组件及其快照／发布器未纳入本轮；并行
桌宠审批由另一会话负责，本轮没有安装、提交或推送。

## Luros 1.1.2 桌宠和 JS 插件第 1—10 项（2026-12-13，源码接入与隔离回归）

参考 e62b0ca0fa0f0218a76eb42eef7b42d19dfba958，融合版版本保持 1.0.0 / 45。
插件导入基线仍为 93341227eb0d54e5e2cbc53bfe93135f73f8d5f5。14 份选定增量单列在
Scripts/plugin-112-selected-patches.json，来源摘要见 Documents/Research/Plugin-Pinned-Source-Map.json。
修改固定来源文件先逐段审核，再运行 python3 -I -B Scripts/record-plugin-112-selected-patches.py
及 python3 -I -B Scripts/import-pinned-plugin-source.py --check。本轮 20 份重放一致。
回归需要本地可读这两个 Git 对象，重放通过仅证明所记录的版本可复现。

桌宠设置按五组顺序，保留滑动期间不刷新及变更行 reload。预览读取窗口状态，手动模式
只接受当前明确的启停动作。根页点选商店条目后冻结下载与替换目标，提交验证通过才选用。
新选择使先前下载的自动选用失效，目录换代后旧回调不能开始提交，同一角色下载中不可删除。
独立导入页保留审核流程。没有改动实时活动、桌面小组件及其快照发布链。

桌宠直接审批和问题回答经认证镜像、一次性票据、当前任务和原会话审批账本及 worker。
root 授权与其他答案回原会话。插件主动气泡经认证目录绑定运行实例，文本上限 160 个
UTF-16 单元，持续 0.5 至 15 秒，失联租期独立为 3 秒。事件先消费再发送，心跳不重置
首次截止时间。桥接实例的已见 ID 上限为 4096，耗尽后拒收新事件，防止旧事件重放。

插件原生授权修订为 2，旧布尔值不自动扩大。弹窗确认前重查连接、开关与清单，设置写入
失败需回读并提示。停用和撤销在释放状态锁后回收原生对象。GrantPersistenceCheck 使用
独立目录、无通知写入与注入错误，已接入 Scripts/test-chat-transcript.sh，尚未执行。

设备上运行 bash Scripts/test-脚本名.sh --device，测试程序在项目临时目录签名后运行。
arm64 和 arm64e 各 8983 项断言通过，分项为 pet-approval-wire 1291、pet-state-mirror 168、
pet-task-semantics 121、pet-settings 222、pet-settings-geometry 4365、pet-render-assets 328、
pet-pack-core 812、pet-pack-store 342、pet-official-pack 1167、pet-store 138、
plugin-native-invocation 29。全部为隔离回归，未启动正式 HUD、应用或真实插件。

python3 -I -B -m unittest discover -s Tests/目录名 分别检查 PetHUDLifecycle 114 项
（默认跳过 1 项，另用 Tests/PetHUDLifecycle/test_upstream_settings_ui.py --check-catalog
运行全部 14 项通过）、PetStore 27 项、PluginRuntime 84 项、LurosParity 5 项。
持久化读取、Objective-C Data、删除保护、聊天配对、应用退出、可访问性、翻译与格式、
变更脚本语法、make -n harness 及 git diff --check 通过。旧 Swift 前端可解析部分源码，
PluginsController 的 switch 表达式与 HEAD 同有三条诊断，另有既存调用参数尾逗号限制。

make check 通过 51 项清单后因缺少 xcodebuild 停止。需在可用 Xcode 的主机运行 make check、
make harness 和完整应用构建，验证 Swift 类型、链接及授权写入、审批、气泡中继等行为。
新包真机仍需验收生命周期、点按拖动吸边与隐私、设置和商店、真实会话审批与问答、
插件气泡及动作、原生授权与回收、全屏键盘安全区、工具栏和延迟菜单。不能据此认定
第 1—10 项完整 1:1 通过。本轮未安装、提交或推送。

## 保活与真实屏幕前台识别（2026-12-17，待完整构建验收）

修改前基线为 main 49947392036f851245a90d46c0f9bdc3cccee889。场景保持、通知和卡片
逻辑不修改；Background/ForegroundFocusServer.h 在既有 iOS16 ABI 门禁通过后，仅对
当前 iPhone 提供按连接即时读取的真实前台 bundle/PID。iPad 多窗口未核实，不启用新桥。
仅接受系统核实的 uid0/501、磁盘上 root 所有且不可由组或其他用户改写的客户端；
客户端核验 LOCAL_PEERPID 确为当前系统 SpringBoard。缓存目录先 realpath，socket
按当前 SpringBoard PID 命名，不读取旧 PID 端点、不覆盖已有路径，不缓存前台；
每次应答最多1023字节、总等待350毫秒，失败、锁屏或状态未知保持未验证。服务主
队列不等待读入，连接非阻塞，每轮最多8个。不更改系统锁屏和无障碍开关。

诊断包将 icli1.1.0 固定在 Packages/ApelinDiagnostics/Vendor/icli，来源为
62a07b896db2e4b88f28e627f15f22f9f7d86deb，UPSTREAM.json 保留111份原件摘要；
原文件仅改 Launch.m 的统一入口和 Apps.swift 对返回 PID 的复核，新增客户端
FocusBridge.m。界面读取、元素点击、等待元素与外层校验共用该识别；系统已安装
的 icli CLI 本身没有被替换，不能声称其 app frontmost 命令也已修复。未安装桥时
保留原 RunningBoard 识别；桥存在但拒绝或超时不可回退成“已验证”。

可用回归：python3 -I -B Tests/BackgroundKeepAlive/test_contract.py 和
Tests/BackgroundKeepAlive/test_focus_integration.py；SceneCheck.m、FocusCheck.m、
FocusBridgeCheck.m 用 Foundation 编译，设备运行前先用既有 Tool.entitlements 签名。
Makefile harness 包含上述入口。Background/build.sh 各编译 roothide/arm64e 和
rootless/arm64 独立 dylib；Scripts/package-deb.sh 随包携带新增服务的完整对应源码。
本机可运行隔离回归及双架构模块编译，但缺少 xcodebuild，make check 在51项清单
通过后停止；完整 Swift 类型检查、依赖解析、应用构建仍欠第一台可用 Xcode 的主机。
安装后需要确认服务实际加载、保活开/关对照、读界面与点击、切换动画、锁屏和系统
面板，以及 Frida 按 PID 附加。隔离回归不是实际效果证据，不得写成已修好。
