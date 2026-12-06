#!/bin/bash
# 只运行项目内合成文件，不读取真实插件，不启动宿主或系统服务。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/plugin-management-support.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "失败产物保留于 %s\n" "${work:?}" >&2; fi' EXIT
case "${1:-}" in
    --device) : "${APELIN_PROJECT_ROOT:?}"; compiler=(clang); root="$APELIN_PROJECT_ROOT" ;;
    "") compiler=(xcrun --sdk iphoneos clang -miphoneos-version-min=16.0); root="$PWD" ;;
    *) printf '只支持 --device 或不传参数。\n' >&2; exit 64 ;;
esac
for arch in arm64 arm64e; do
    directory="${work:?}/$arch"
    mkdir -p "${directory:?}"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        Apelin/Plugins/Management/APPluginManagementSupport.m Apelin/Plugins/Management/APPluginManagement.m Apelin/Plugins/Storage/APPluginStore.m \
        Apelin/Plugins/Storage/APPluginArchive.m Apelin/Plugins/Runtime/APPluginValidation.m \
        Tests/PluginManagementStore/management_support.m -framework Foundation -lz -o "${directory:?}/probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${directory:?}/probe"
        python3 -I -B -c 'import subprocess,sys; subprocess.run(sys.argv[1:],check=True,timeout=45)' \
            "${root:?}/${directory:?}/probe" "${root:?}/${directory:?}/fixtures"
    else
        xcrun --sdk iphoneos swiftc -swift-version 6 -typecheck -target "$arch-apple-ios16.0" \
            -import-objc-header Apelin/Plugins/Management/APPluginManagement.h Tests/PluginManagementStore/ManagementSupportBridge.swift
    fi
done
if [[ "${1:-}" == --device ]]; then
    printf '以上仅为原生模块合成回归；未进行 Swift 类型检查、完整应用编译或界面验收。\n'
fi
