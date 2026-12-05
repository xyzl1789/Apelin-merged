#!/bin/bash
# 编译生产 HUD 与镜像测试；--device 仅运行项目内无窗口探针，不建立生产端点或读取实际偏好。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet-state-mirror.XXXXXX)"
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
        -IApelin/PetHUD -IShared/ProcessIdentity -IShared/PetControl \
        Shared/ProcessIdentity/ProcessIdentity.c Shared/PetControl/PetControl.c \
        Apelin/PetHUD/*.m Tests/PetHUDLifecycle/mirror_state.m \
        -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics \
        -framework CoreText -framework ImageIO -o "${work:?}/$arch/mirror-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/mirror-probe"
        "${root:?}/${work:?}/$arch/mirror-probe"
    fi
    printf '架构 %s 的生产镜像严格编译链接通过。\n' "$arch"
done
