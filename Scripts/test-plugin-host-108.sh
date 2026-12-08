#!/bin/bash
# 双架构真实父子通信扩展夹具；资源限额仍由显式测试替身提供。
set -euo pipefail
cd "$(dirname "$0")/.."
: "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
mkdir -p .build
work="$(mktemp -d .build/plugin-host108.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "失败诊断保留于 %s\n" "${work:?}" >&2; fi' EXIT
for arch in arm64 arm64e; do
    directory="${work:?}/$arch"; mkdir -p "${directory:?}"
    for source in Apelin/Plugins/Host/APPluginChannel.m Apelin/Plugins/Host/APPluginHostMain.m Apelin/Plugins/Host/APPluginHostClient.m; do
        name="$(basename "$source" .m)"
        clang -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror -DAP_PLUGIN_HOST_TEST=1 \
            -include Tests/PluginRuntime/host_dependencies.h -c "$source" -o "${directory:?}/${name:?}.o"
    done
    clang -arch "$arch" -g -O2 -Wall -Wextra -Werror -c Shared/ProcessIdentity/ProcessIdentity.c -o "${directory:?}/identity.o"
    clang -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        "${directory:?}/APPluginChannel.o" "${directory:?}/APPluginHostMain.o" "${directory:?}/APPluginHostClient.o" "${directory:?}/identity.o" \
        Apelin/Plugins/Runtime/APPluginRuntime.m Apelin/Plugins/Runtime/APPluginValidation.m \
        Apelin/Plugins/Storage/APPluginArchive.m Apelin/Plugins/Storage/APPluginStore.m Tests/PluginRuntime/host_108_core.m \
        -framework Foundation -framework JavaScriptCore -lz -o "${directory:?}/host108"
    ldid -STests/PetHUDLifecycle/Tool.entitlements "${directory:?}/host108"
    python3 -c 'import subprocess,sys; raise SystemExit(subprocess.run(sys.argv[1:],timeout=90,check=False).returncode)' \
        "${APELIN_PROJECT_ROOT:?}/${directory:?}/host108" "${APELIN_PROJECT_ROOT:?}/${directory:?}/fixtures"
    printf '架构 %s 的持续认证宿主扩展严格编译、签名与行为回归通过。\n' "$arch"
done
