#!/bin/bash
# 只在临时签名探针中运行合成 JS，不启动生产宿主，不读取用户插件或偏好。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/plugin-core.XXXXXX)"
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
        -IApelin/Plugins/Runtime -include Tests/PluginRuntime/runtime_dependencies.h \
        -c Apelin/Plugins/Runtime/APPluginRuntime.m -o "${work:?}/$arch/runtime.o"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        -IApelin/Plugins/Runtime Apelin/Plugins/Runtime/APPluginValidation.m Apelin/Plugins/Storage/APPluginArchive.m \
        "${work:?}/$arch/runtime.o" Tests/PluginRuntime/runtime_core.m \
        -framework Foundation -framework JavaScriptCore -lz -o "${work:?}/$arch/plugin-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/plugin-probe"
        python3 -I -B Tests/PluginRuntime/run_probe.py "${root:?}/${work:?}/$arch/plugin-probe"
        python3 -I -B Tests/PluginRuntime/run_probe.py "${root:?}/${work:?}/$arch/plugin-probe" --missing-budget
    fi
    printf '架构 %s 的封闭 JS 核心严格编译链接通过。\n' "$arch"
done
