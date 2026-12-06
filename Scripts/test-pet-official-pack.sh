#!/bin/bash
# 独立官方覆盖回归；只用项目临时夹具，不读屏、不安装、不访问真实角色或偏好。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet-official-pack.XXXXXX)"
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
python3 -I -B Tests/PetHUDLifecycle/zip_fixtures.py generate "${work:?}/fixtures"
python3 -I -B Tests/PetHUDLifecycle/official_zip_fixtures.py "${work:?}/official-fixtures"
sources=(Apelin/PetHUD/LPPetPack.m Apelin/PetHUD/LPPetPackZIP.m Apelin/PetHUD/LPOfficialPetPackStore.m Apelin/PetHUD/LPOfficialPetPackAssets.m)
for arch in arm64 arm64e; do
    mkdir -p "${work:?}/$arch"
    flags=(-arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror -IApelin/PetHUD)
    libraries=(-framework Foundation -framework ImageIO -framework CoreGraphics -lz)
    # 无测试宏的完整生产核心也严格编译链接，故障探针不代替此门禁。
    "${compiler[@]}" "${flags[@]}" "${sources[@]}" Apelin/PetHUD/LPPetPackStore.m \
        Tests/PetHUDLifecycle/official_pack.m "${libraries[@]}" -o "${work:?}/$arch/production-link"
    "${compiler[@]}" "${flags[@]}" -include Tests/PetHUDLifecycle/store_dependencies.h \
        -c Apelin/PetHUD/LPPetPackStore.m -o "${work:?}/$arch/store.o"
    "${compiler[@]}" "${flags[@]}" "${sources[@]}" Tests/PetHUDLifecycle/official_pack.m \
        "${work:?}/$arch/store.o" "${libraries[@]}" -o "${work:?}/$arch/official-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/official-probe"
        "${root:?}/${work:?}/$arch/official-probe" "${root:?}/${work:?}/$arch" "${root:?}/${work:?}/fixtures" "${root:?}/${work:?}/official-fixtures"
    else
        xcrun --sdk iphoneos swiftc -typecheck -target "${arch}-apple-ios16.0" \
            -import-objc-header Apelin/PetHUD/LPOfficialPetPackStore.h Tests/PetHUDLifecycle/OfficialPetPackBridgeCheck.swift
    fi
    printf '架构 %s 的官方覆盖生产链接与独立探针严格编译通过。\n' "$arch"
done
