#!/bin/bash
# 只访问项目内合成目录；不链接 JSC、不运行宿主、不读真实插件或偏好。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/plugin-management.XXXXXX)"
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
    directory="${work:?}/$arch"; mkdir -p "${directory:?}"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        -include Tests/PluginRuntime/store_dependencies.h -c Apelin/Plugins/Storage/APPluginStore.m -o "${directory:?}/store.o"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        -c Apelin/Plugins/Management/APPluginManagement.m -o "${directory:?}/management-production.o"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        -include Tests/PluginRuntime/management_dependencies.h -c Apelin/Plugins/Management/APPluginManagement.m -o "${directory:?}/management-test.o"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        "${directory:?}/store.o" "${directory:?}/management-test.o" Apelin/Plugins/Runtime/APPluginValidation.m \
        Apelin/Plugins/Storage/APPluginArchive.m Tests/PluginRuntime/management_core.m -framework Foundation -lz -o "${directory:?}/plugin-management-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${directory:?}/plugin-management-probe"
        python3 -I -B Tests/PluginRuntime/run_store_probe.py "${root:?}/${directory:?}/plugin-management-probe" "${root:?}/${directory:?}/fixtures"
    else
        xcrun --sdk iphoneos swiftc -swift-version 6 -typecheck -target "$arch-apple-ios16.0" \
            -import-objc-header Apelin/Plugins/Management/APPluginManagement.h Tests/PluginRuntime/ManagementBridgeCheck.swift
    fi
    printf '架构 %s 的一次性插件人工确认严格编译链接通过。\n' "$arch"
done
if [[ "${1:-}" == --device ]]; then
    printf '本机未执行 Swift 6 桥接或维护并发模型；须在 Xcode 环境运行集中回归。\n'
else
    # 直接编译生产租约模型；停止／文件操作只是可控暂停替身，不代表生产宿主验收。
    xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos13.0 \
        Apelin/Plugins/Management/PluginMaintenanceLedger.swift Tests/PluginRuntime/PluginMaintenanceCheck.swift \
        -o "${work:?}/plugin-maintenance-check"
    ldid -S "${work:?}/plugin-maintenance-check"
    python3 -I -B Tests/PluginRuntime/run_maintenance_probe.py "${root:?}/${work:?}/plugin-maintenance-check"
fi
