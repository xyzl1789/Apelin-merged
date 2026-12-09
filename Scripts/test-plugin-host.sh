#!/bin/bash
# 仅项目合成目录与本次自有测试子进程，不启动生产主应用／宿主／系统服务。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/plugin-host.XXXXXX)"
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
    for source in Apelin/Plugins/Host/*.m; do
        name="$(basename "$source" .m)"
        "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
            -c "$source" -o "${directory:?}/${name:?}-production.o"
    done
    for source in Apelin/Plugins/Host/APPluginChannel.m Apelin/Plugins/Host/APPluginHostMain.m Apelin/Plugins/Host/APPluginHostClient.m; do
        name="$(basename "$source" .m)"
        "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror -DAP_PLUGIN_HOST_TEST=1 \
            -include Tests/PluginRuntime/host_dependencies.h -c "$source" -o "${directory:?}/${name:?}-test.o"
    done
    "${compiler[@]}" -arch "$arch" -g -O2 -Wall -Wextra -Werror -c Shared/ProcessIdentity/ProcessIdentity.c -o "${directory:?}/identity.o"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        "${directory:?}/APPluginChannel-test.o" "${directory:?}/APPluginHostMain-test.o" "${directory:?}/APPluginHostClient-test.o" \
        "${directory:?}/identity.o" Apelin/Plugins/Runtime/APPluginRuntime.m Apelin/Plugins/Runtime/APPluginValidation.m \
        Apelin/Plugins/Storage/APPluginArchive.m Apelin/Plugins/Storage/APPluginStore.m Tests/PluginRuntime/host_core.m \
        -framework Foundation -framework JavaScriptCore -lz -o "${directory:?}/plugin-host-probe"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror -dynamiclib \
        "${directory:?}/APPluginChannel-production.o" "${directory:?}/APPluginHostMain-production.o" \
        "${directory:?}/APPluginHostClient-production.o" "${directory:?}/APPluginIsolation-production.o" "${directory:?}/identity.o" \
        Apelin/Plugins/Runtime/APPluginRuntime.m Apelin/Plugins/Runtime/APPluginValidation.m \
        Apelin/Plugins/Storage/APPluginArchive.m Apelin/Plugins/Storage/APPluginStore.m \
        -framework Foundation -framework JavaScriptCore -lz -o "${directory:?}/plugin-host-production.dylib"
    # 按独立 target 的完整源集合链接，禁止靠客户端／存储对象补齐缺失符号；不启动生产宿主。
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        PluginHost/APPluginHostToolMain.m "${directory:?}/APPluginChannel-production.o" \
        "${directory:?}/APPluginHostMain-production.o" "${directory:?}/APPluginIsolation-production.o" "${directory:?}/identity.o" \
        Apelin/Plugins/Runtime/APPluginRuntime.m Apelin/Plugins/Runtime/APPluginValidation.m Apelin/Plugins/Storage/APPluginArchive.m \
        -framework Foundation -framework JavaScriptCore -lz -o "${directory:?}/ApelinPluginHost"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        -include Tests/PluginRuntime/isolation_dependencies.h -c Apelin/Plugins/Host/APPluginIsolation.m -o "${directory:?}/isolation-fixture.o"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        "${directory:?}/isolation-fixture.o" "${directory:?}/APPluginChannel-production.o" "${directory:?}/identity.o" \
        Apelin/Plugins/Runtime/APPluginValidation.m Apelin/Plugins/Storage/APPluginArchive.m Tests/PluginRuntime/isolation_gate.m \
        -framework Foundation -lz -o "${directory:?}/plugin-resource-limits-probe"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        Tests/PluginRuntime/project_layout.m -framework Foundation -o "${directory:?}/plugin-project-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${directory:?}/plugin-project-probe"
        python3 -I -B Tests/PluginRuntime/run_project_probe.py "${root:?}/${directory:?}/plugin-project-probe" "${root:?}/Apelin.xcodeproj/project.pbxproj"
        ldid -SPackaging/ApelinPluginHost.entitlements "${directory:?}/ApelinPluginHost"
        ldid -e "${directory:?}/ApelinPluginHost" >"${directory:?}/host-entitlements.plist"
        python3 -I -B -c 'import plistlib, sys; value = plistlib.load(open(sys.argv[1], "rb")); assert value == {"platform-application": True}, value' "${directory:?}/host-entitlements.plist"
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${directory:?}/plugin-host-probe"
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${directory:?}/plugin-resource-limits-probe"
        python3 -I -B Tests/PluginRuntime/run_probe.py "${root:?}/${directory:?}/plugin-resource-limits-probe"
        python3 -I -B Tests/PluginRuntime/run_host_probe.py "${root:?}/${directory:?}/plugin-host-probe" "${root:?}/${directory:?}/fixtures"
    else
        xcrun --sdk iphoneos swiftc -swift-version 6 -typecheck -target "$arch-apple-ios16.0" \
            -import-objc-header Apelin/Plugins/Host/APPluginHost.h Tests/PluginRuntime/HostBridgeCheck.swift
    fi
    printf '架构 %s 的插件宿主生产文件严格编译、测试文件链接通过。\n' "$arch"
done
