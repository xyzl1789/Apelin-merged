#!/bin/bash
# 设备：--device 在项目临时目录运行无窗口测试；默认只编译 iOS 两架构。
# 不启动主应用、桌宠窗口或系统服务，不读取实际会话和偏好。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet-render-assets.XXXXXX)"
: "${work:?}"
trap 'rm -rf -- "${work:?}"' EXIT

case "${1:-}" in
    --device)
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        root="$APELIN_PROJECT_ROOT"
        compiler=(clang)
        ;;
    "")
        root="$PWD"
        compiler=(xcrun --sdk iphoneos clang -miphoneos-version-min=16.0)
        ;;
    *) printf '只支持 --device 或不传参数。\n' >&2; exit 64 ;;
esac
for arch in arm64 arm64e; do
    mkdir -p "${work:?}/$arch/fixtures"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -O2 -Wall -Wextra -Werror \
        -IApelin/PetHUD -IShared/ProcessIdentity -IShared/PetControl \
        Shared/ProcessIdentity/ProcessIdentity.c Shared/PetControl/PetControl.c \
        Apelin/PetHUD/*.m Apelin/Application/PetHUDProcessExecutor.m Tests/PetHUDLifecycle/render_assets.m \
        -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics \
        -framework CoreText -framework ImageIO -lz -o "${work:?}/$arch/render-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/render-probe"
        "${root:?}/${work:?}/$arch/render-probe" "${root:?}/${work:?}/$arch/fixtures" \
            "${root:?}/Apelin.xcodeproj/project.pbxproj"
    fi
    printf '架构 %s 的全部桌宠 ObjC 模块编译链接通过。\n' "$arch"
done
