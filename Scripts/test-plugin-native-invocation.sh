#!/bin/bash
# 只使用签名测试进程中的合成对象，不访问真实插件、屏幕或系统服务。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/plugin-native-invocation.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; fi' EXIT
case "${1:-}" in
    --device)
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        root="$APELIN_PROJECT_ROOT"; compiler=(clang)
        ;;
    "") root="$PWD"; compiler=(xcrun --sdk iphoneos clang -miphoneos-version-min=16.0) ;;
    *) printf '只支持 --device 或不传参数。\n' >&2; exit 64 ;;
esac
for arch in arm64 arm64e; do
    output="${work:?}/native-$arch"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -O2 -Wall -Wextra -Werror \
        Apelin/Plugins/Native/PluginNativeExceptionGuard.m Tests/PluginRuntime/native_invocation.m \
        -framework Foundation -framework UIKit -o "${output:?}"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${output:?}"
        python3 -I -B Tests/PluginRuntime/run_probe.py "${root:?}/${output:?}"
    fi
done
