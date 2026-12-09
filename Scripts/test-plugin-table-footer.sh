#!/bin/bash
# 仅本次签名探针的离屏UIKit对象；不访问屏幕、用户插件、主应用或任何服务。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/plugin-footer.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "页脚组合未通过，产物保留于 %s\n" "${work:?}" >&2; fi' EXIT
case "${1:-}" in
    --device)
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        root="$APELIN_PROJECT_ROOT"; compiler=(clang)
        ;;
    "") root="$PWD"; compiler=(xcrun --sdk iphoneos clang -miphoneos-version-min=16.0) ;;
    *) printf '只支持 --device 或不传参数。\n' >&2; exit 64 ;;
esac
for arch in arm64 arm64e; do
    directory="${work:?}/$arch"; mkdir -p "${directory:?}"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        Apelin/Interface/Plugins/APPluginTableFooter.m Tests/PluginRuntime/table_footer.m \
        -framework Foundation -framework UIKit -framework QuartzCore -o "${directory:?}/plugin-footer-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${directory:?}/plugin-footer-probe"
        python3 -I -B Tests/PluginRuntime/run_probe.py "${root:?}/${directory:?}/plugin-footer-probe"
    else
        xcrun --sdk iphoneos swiftc -swift-version 6 -typecheck -target "$arch-apple-ios16.0" \
            -import-objc-header Apelin/Interface/Plugins/APPluginTableFooter.h \
            Tests/PluginRuntime/TableFooterBridgeCheck.swift
    fi
    printf '架构 %s 的页脚生产组合器严格编译链接通过。\n' "$arch"
done
