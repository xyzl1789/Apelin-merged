#!/bin/bash
# 只运行内存夹具；不访问真实角色、用户偏好、窗口或网络，不构建安装包。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet-store.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "失败产物保留于 %s\n" "${work:?}" >&2; fi' EXIT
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
    "${compiler[@]}" -arch "$arch" -fobjc-arc -fmodules -O2 -g -Wall -Wextra -Werror \
        -IApelin/PetHUD Tests/PetStore/client.m Apelin/PetHUD/LPPetPack.m Apelin/PetHUD/LPPetPackZIP.m \
        -framework Foundation -framework ImageIO -framework CoreGraphics -lz -o "${work:?}/$arch/store-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/store-probe"
        "${root:?}/${work:?}/$arch/store-probe"
    fi
    printf '架构 %s 的生产商店和冻结审核严格编译链接通过。\n' "$arch"
done
