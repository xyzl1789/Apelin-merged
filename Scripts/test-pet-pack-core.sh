#!/bin/bash
# 只在项目临时目录读写合成角色包；不安装、不启用 HUD、不访问真实偏好。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet-pack-core.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "失败诊断产物保留于 %s\\n" "${work:?}" >&2; fi' EXIT
case "${1:-}" in
    --device)
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        root="$APELIN_PROJECT_ROOT"
        compiler=(clang)
        python3 -I -B Tests/PetHUDLifecycle/zip_fixtures.py generate "${work:?}/fixtures"
        ;;
    "")
        root="$PWD"
        compiler=(xcrun --sdk iphoneos clang -miphoneos-version-min=16.0)
        ;;
    *) printf '只支持 --device 或不传参数。\n' >&2; exit 64 ;;
esac
for arch in arm64 arm64e; do
    mkdir -p "${work:?}/$arch"
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror \
        -IApelin/PetHUD Apelin/PetHUD/LPPetPack.m Apelin/PetHUD/LPPetPackZIP.m \
        Tests/PetHUDLifecycle/pack_core.m -framework Foundation -framework ImageIO \
        -framework CoreGraphics -lz -o "${work:?}/$arch/pack-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/pack-probe"
        "${root:?}/${work:?}/$arch/pack-probe" "${root:?}/${work:?}/$arch" "${root:?}/${work:?}/fixtures"
    fi
    printf '架构 %s 的角色包核心严格编译链接通过。\n' "$arch"
done
if [[ "${1:-}" == --device ]]; then
    python3 -I -B Tests/PetHUDLifecycle/zip_fixtures.py verify "${work:?}"
fi
