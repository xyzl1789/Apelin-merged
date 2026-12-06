#!/bin/bash
# 只运行项目内签名的离屏图层夹具，不读取屏幕、真实插件、偏好或系统服务。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/plugin-native-values.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "原生类型回归失败，诊断产物保留于 %s\n" "${work:?}" >&2; fi' EXIT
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
        -IApelin/Plugins/Native Apelin/Plugins/Native/APPluginNativeValues.m Tests/PluginRuntime/native_values.m \
        -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics -o "${work:?}/$arch/native-values-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/native-values-probe"
        python3 -I -B Tests/PluginRuntime/run_probe.py "${root:?}/${work:?}/$arch/native-values-probe"
    fi
    printf '架构 %s 的原生类型层严格编译链接通过；不代表完整 ctx.native 已接通。\n' "$arch"
done
