#!/bin/bash
# 仅编译运行内存授权夹具；不读写真实偏好、插件或窗口。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/plugin-native-permissions.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "原生授权回归失败，产物保留于 %s\n" "${work:?}" >&2; fi' EXIT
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
        -IApelin/Plugins/Native Apelin/Plugins/Native/APPluginNativePermissions.m \
        Tests/PluginRuntime/native_permissions.m -framework Foundation -framework CoreFoundation \
        -o "${work:?}/$arch/native-permissions-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/native-permissions-probe"
        python3 -I -B Tests/PluginRuntime/run_probe.py "${root:?}/${work:?}/$arch/native-permissions-probe"
    fi
    printf '架构 %s 的原生授权严格编译链接通过；不是完整应用验收。\n' "$arch"
done
