#!/bin/bash
# 仅构造本进程离屏 UIView 树与合成方法；不访问真实窗口、不截图、不安装包。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/plugin-native-session.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "原生会话测试失败，产物保留于 %s\n" "${work:?}" >&2; fi' EXIT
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
    for suite in native_session native_hooks; do
        "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
            -IApelin/Plugins/Native Apelin/Plugins/Native/APPluginNativeValues.m \
            Apelin/Plugins/Native/APPluginNativePolicy.m Apelin/Plugins/Native/APPluginNativeHooks.m \
            Apelin/Plugins/Native/APPluginNativeSession.m "Tests/PluginRuntime/$suite.m" \
            -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics \
            -o "${work:?}/$arch/$suite"
        if [[ "${1:-}" == --device ]]; then
            ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/$suite"
            python3 -I -B Tests/PluginRuntime/run_probe.py "${root:?}/${work:?}/$arch/$suite"
        fi
        printf '架构 %s 的 %s 严格编译链接完成。\n' "$arch" "$suite"
    done
done
printf '此回归仅验证执行器与合成资源，不代表生产 JS/授权传输或可见界面已经验收。\n'
