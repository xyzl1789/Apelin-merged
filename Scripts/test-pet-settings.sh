#!/bin/bash
# 仅以进程内依赖编译生产 LPSettings.m；不会读取用户偏好、发送系统通知或启动真实 HUD。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet-settings.XXXXXX)"
: "${work:?}"
trap 'rm -rf -- "${work:?}"' EXIT
case "${1:-}" in
    --device)
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        root="$APELIN_PROJECT_ROOT"
        compiler=(clang)
        ;;
    "") root="$PWD"; compiler=(xcrun --sdk iphoneos clang -miphoneos-version-min=16.0) ;;
    *) printf '只支持 --device 或不传参数。\n' >&2; exit 64 ;;
esac
for arch in arm64 arm64e; do
    mkdir -p "${work:?}/$arch"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -O2 -Wall -Wextra -Werror \
        -include Tests/PetHUDLifecycle/settings_dependencies.h -IApelin/PetHUD \
        Apelin/PetHUD/LPSettings.m Tests/PetHUDLifecycle/settings_preferences.m \
        -framework Foundation -framework QuartzCore -o "${work:?}/$arch/settings-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/settings-probe"
        "${root:?}/${work:?}/$arch/settings-probe"
    fi
    printf '架构 %s 的生产偏好与内存依赖严格编译链接通过。\n' "$arch"
done
