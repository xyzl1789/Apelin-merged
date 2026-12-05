#!/bin/bash
# 只操作项目内临时合成插件，不访问真实插件目录、偏好、窗口或系统服务。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/plugin-store.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "失败诊断产物保留于 %s\n" "${work:?}" >&2; fi' EXIT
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
        -IApelin/Plugins/Runtime -IApelin/Plugins/Storage -include Tests/PluginRuntime/store_dependencies.h \
        -c Apelin/Plugins/Storage/APPluginStore.m -o "${work:?}/$arch/store.o"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        -IApelin/Plugins/Runtime -IApelin/Plugins/Storage Apelin/Plugins/Runtime/APPluginValidation.m \
        Apelin/Plugins/Storage/APPluginArchive.m "${work:?}/$arch/store.o" Tests/PluginRuntime/store_core.m \
        -framework Foundation -lz -o "${work:?}/$arch/plugin-store-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/plugin-store-probe"
        python3 -I -B Tests/PluginRuntime/run_store_probe.py "${root:?}/${work:?}/$arch/plugin-store-probe" "${root:?}/${work:?}/$arch/fixtures"
    else
        xcrun --sdk iphoneos swiftc -swift-version 6 -typecheck -target "$arch-apple-ios16.0" \
            -import-objc-header Apelin/Plugins/Storage/APPluginStore.h Tests/PluginRuntime/StoreBridgeCheck.swift
    fi
    printf '架构 %s 的插件存储严格编译链接通过。\n' "$arch"
done
