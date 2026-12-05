#!/bin/bash
# 只运行项目内签名的合成控件，不读取用户插件或启动生产宿主。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/plugin-ui.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "界面回归失败，诊断产物保留于 %s\n" "${work:?}" >&2; fi' EXIT
case "${1:-}" in
    --device)
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        root="$APELIN_PROJECT_ROOT"; compiler=(clang)
        ;;
    "") root="$PWD"; compiler=(xcrun --sdk iphoneos clang -miphoneos-version-min=16.0) ;;
    *) printf '只支持 --device 或不传参数。\n' >&2; exit 64 ;;
esac
for arch in arm64 arm64e; do
    mkdir -p "${work:?}/$arch"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        -IApelin/Plugins/Runtime Apelin/Plugins/Runtime/APPluginValidation.m Apelin/Plugins/Storage/APPluginArchive.m \
        Apelin/Plugins/Runtime/APPluginRuntime.m Tests/PluginRuntime/ui_core.m \
        -framework Foundation -framework JavaScriptCore -lz -o "${work:?}/$arch/plugin-ui-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/plugin-ui-probe"
        python3 -I -B Tests/PluginRuntime/run_probe.py "${root:?}/${work:?}/$arch/plugin-ui-probe"
    fi
    printf '架构 %s 的界面核心严格编译链接通过；窗口及 Swift 渲染仍待统一验收。\n' "$arch"
done
