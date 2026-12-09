#!/bin/bash
# 直接链接生产反向桥与内核快照；仅当前测试进程socketpair，不访问生产端点。
set -euo pipefail
cd "$(dirname "$0")/.."
device=false
if [[ "${1:-}" == --device ]]; then
    device=true
    shift
fi
[[ $# -eq 1 && -n "${1:-}" && -d "$1" ]] || { printf '用法：test-plugin-reverse-bridge.sh [--device] <已构建的ApelinKit模块目录>\n' >&2; exit 64; }
modules="$1"
if $device; then
    : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
    compiler=(swiftc -target arm64-apple-ios16.0)
    ccompiler=(clang -arch arm64)
else
    command -v xcrun >/dev/null || { printf '未执行：此回归需要完整Xcode与ApelinKit模块。\n' >&2; exit 69; }
    compiler=(xcrun --sdk macosx swiftc -target arm64-apple-macos13.0)
    ccompiler=(xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=13.0)
fi
objects=()
for module in ApelinCore ApelinProtocol; do
    if [[ -f "$modules/$module.o" ]]; then
        objects+=("$modules/$module.o")
    else
        while IFS= read -r object; do objects+=("$object"); done < <(find "$modules/.." "$modules" -maxdepth 2 -path "*/$module.build/*.o" | sort -u)
    fi
done
[[ ${#objects[@]} -ge 2 ]] || { printf '未执行：模块目录没有ApelinCore/ApelinProtocol链接对象。\n' >&2; exit 69; }
mkdir -p .build
work="$(mktemp -d .build/plugin-reverse-bridge.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "未通过，诊断产物保留于 %s\n" "${work:?}" >&2; fi' EXIT
"${ccompiler[@]}" -std=c11 -O2 -Wall -Wextra -Werror \
    -c Shared/ProcessIdentity/ProcessIdentity.c -o "${work:?}/identity.o"
"${compiler[@]}" -swift-version 5 -parse-as-library \
    -I Shared/ProcessIdentity -I Shared/XPCShim -I "$modules" \
    "${objects[@]}" "${work:?}/identity.o" \
    Shared/Protocol/AppProcessRole.swift \
    Shared/Protocol/AppProcessKernelSnapshot.swift \
    Apelin/Plugins/Runtime/PluginRPCFraming.swift \
    Apelin/Plugins/Runtime/PluginExecutorConnection.swift \
    Apelin/Plugins/Runtime/PluginNativeBridge.swift \
    Tests/PluginRuntime/PluginReverseBridgeCheck.swift \
    -o "${work:?}/plugin-reverse-bridge-check"
if $device; then
    ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/plugin-reverse-bridge-check"
else
    codesign --force --sign - "${work:?}/plugin-reverse-bridge-check"
fi
# 看门狗只监管本次已签名的项目回归程序，不启动生产插件宿主。
python3 -I -B Tests/PluginRuntime/run_probe.py "${work:?}/plugin-reverse-bridge-check"
