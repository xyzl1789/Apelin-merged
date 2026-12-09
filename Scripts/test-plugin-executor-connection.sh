#!/bin/bash
# 仅当前测试进程的socketpair；不连接生产宿主、不读取插件或改变系统服务。
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-}" in
    --device)
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        compiler=(swiftc -target arm64-apple-ios16.0)
        ccompiler=(clang -arch arm64)
        ;;
    "")
        command -v xcrun >/dev/null || { printf '未执行：此回归需要完整Xcode，设备上请显式传--device。\n' >&2; exit 69; }
        compiler=(xcrun --sdk macosx swiftc -target arm64-apple-macos13.0)
        ccompiler=(xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=13.0)
        ;;
    *) printf '只支持--device或不传参数。\n' >&2; exit 64 ;;
esac
mkdir -p .build
work="$(mktemp -d .build/plugin-executor.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "未通过，诊断产物保留于 %s\n" "${work:?}" >&2; fi' EXIT
"${ccompiler[@]}" -std=c11 -O2 -Wall -Wextra -Werror \
    -c Shared/ProcessIdentity/ProcessIdentity.c -o "${work:?}/identity.o"
"${compiler[@]}" -swift-version 5 -parse-as-library -I Shared/ProcessIdentity \
    "${work:?}/identity.o" \
    Shared/Protocol/AppProcessRole.swift \
    Shared/Protocol/AppProcessKernelSnapshot.swift \
    Apelin/Plugins/Runtime/PluginRPCFraming.swift \
    Apelin/Plugins/Runtime/PluginExecutorConnection.swift \
    Tests/PluginRuntime/PluginExecutorConnectionCheck.swift \
    -o "${work:?}/plugin-executor-check"
if [[ "${1:-}" == --device ]]; then
    ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/plugin-executor-check"
else
    codesign --force --sign - "${work:?}/plugin-executor-check"
fi
# 看门狗只终止本次项目内回归子进程，签名前绝不运行。
python3 -I -B Tests/PluginRuntime/run_probe.py "${work:?}/plugin-executor-check"
