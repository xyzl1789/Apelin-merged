#!/bin/bash
# 只编译生产纯函数；不读写偏好、不建窗口，不操作屏幕。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet112-geometry.XXXXXX)"
: "${work:?}"
case "${1:-}" in
    --device)
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        compiler=(clang)
        ;;
    "") compiler=(xcrun --sdk iphoneos clang -miphoneos-version-min=16.0) ;;
    *) printf '只支持 --device 或不传参数。\n' >&2; exit 64 ;;
esac
for arch in arm64 arm64e; do
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -O2 -Wall -Wextra -Werror \
        -IApelin/PetHUD Tests/PetHUDLifecycle/SettingsGeometryCheck.m Apelin/PetHUD/LPSettings.m \
        -framework Foundation -framework UIKit -framework QuartzCore -o "${work:?}/geometry-$arch"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/geometry-$arch"
        "${APELIN_PROJECT_ROOT:?}/${work:?}/geometry-$arch"
    fi
    printf '架构 %s 的生产设置／热区几何严格编译链接通过。\n' "$arch"
done
# 仅成功后清理本次项目临时目录；失败保留现场。
rm -rf -- "${work:?}"
