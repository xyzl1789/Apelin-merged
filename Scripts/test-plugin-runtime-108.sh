#!/bin/bash
# 独立扩展回归，不改集中入口；只运行项目内本次签名合成夹具。
set -euo pipefail
cd "$(dirname "$0")/.."
: "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
mkdir -p .build
work="$(mktemp -d .build/plugin-runtime108.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "失败诊断保留于 %s\n" "${work:?}" >&2; fi' EXIT
for arch in arm64 arm64e; do
    directory="${work:?}/$arch"; mkdir -p "${directory:?}"
    clang -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        Apelin/Plugins/Runtime/APPluginRuntime.m Apelin/Plugins/Runtime/APPluginValidation.m \
        Apelin/Plugins/Storage/APPluginArchive.m Tests/PluginRuntime/runtime_108_core.m \
        -framework Foundation -framework JavaScriptCore -lz -o "${directory:?}/runtime108"
    ldid -STests/PetHUDLifecycle/Tool.entitlements "${directory:?}/runtime108"
    python3 -I -B Tests/PluginRuntime/run_probe.py "${APELIN_PROJECT_ROOT:?}/${directory:?}/runtime108"
    printf '架构 %s 的上游异步扩展严格编译、签名与合成行为回归通过。\n' "$arch"
done
