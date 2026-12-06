#!/bin/bash
# 独立双架构检查：只在项目临时目录编译签名并执行无窗口合成探针。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet-task-semantics.XXXXXX)"
: "${work:?}"
passed=0
trap 'if [[ "$passed" == 1 ]]; then rm -rf -- "${work:?}"; else printf "保留失败产物：%s\n" "$work" >&2; fi' EXIT
case "${1:-}" in
    --device)
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        root="$APELIN_PROJECT_ROOT"; compiler=(clang) ;;
    "") root="$PWD"; compiler=(xcrun --sdk iphoneos clang -miphoneos-version-min=16.0) ;;
    *) printf '只支持 --device 或不传参数。\n' >&2; exit 64 ;;
esac
for arch in arm64 arm64e; do
    mkdir -p "${work:?}/$arch"
    python3 -I -B Tests/PetHUDLifecycle/avatar_shortcut_fixtures.py "${work:?}/$arch"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -O2 -g -Wall -Wextra -Werror \
        -IApelin/PetHUD -IShared/ProcessIdentity -IShared/PetControl \
        Shared/ProcessIdentity/ProcessIdentity.c Shared/PetControl/PetControl.c \
        Apelin/PetHUD/*.m Tests/PetHUDLifecycle/task_semantics.m \
        -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics \
        -framework CoreText -framework ImageIO -lz -o "${work:?}/$arch/semantics-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/semantics-probe"
        "${root:?}/${work:?}/$arch/semantics-probe" "${root:?}/${work:?}/$arch"
    fi
    printf '架构 %s 的HUD任务语义生产模块严格编译链接通过。\n' "$arch"
done
passed=1
