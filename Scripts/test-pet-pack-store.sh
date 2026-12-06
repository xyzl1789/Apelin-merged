#!/bin/bash
# 所有文件均为项目临时夹具；不安装、不访问真实偏好或角色目录、不启动 HUD。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet-pack-store.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "失败诊断产物保留于 %s\n" "${work:?}" >&2; fi' EXIT
case "${1:-}" in
    --device)
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        root="$APELIN_PROJECT_ROOT"; compiler=(clang)
        python3 -I -B Tests/PetHUDLifecycle/zip_fixtures.py generate "${work:?}/fixtures"
        ;;
    "") root="$PWD"; compiler=(xcrun --sdk iphoneos clang -miphoneos-version-min=16.0) ;;
    *) printf '只支持 --device 或不传参数。\n' >&2; exit 64 ;;
esac
for arch in arm64 arm64e; do
    mkdir -p "${work:?}/$arch"
    flags=(-arch "$arch" -fobjc-arc -fmodules -g -O2 -Wall -Wextra -Werror -IApelin/PetHUD)
    "${compiler[@]}" "${flags[@]}" -include Tests/PetHUDLifecycle/store_dependencies.h \
        -c Apelin/PetHUD/LPPetPackStore.m -o "${work:?}/$arch/store.o"
    "${compiler[@]}" "${flags[@]}" Apelin/PetHUD/LPPetPack.m Apelin/PetHUD/LPPetPackZIP.m Apelin/PetHUD/LPAssets.m \
        Apelin/PetHUD/LPOfficialPetPackAssets.m \
        Tests/PetHUDLifecycle/pack_store.m "${work:?}/$arch/store.o" \
        -framework Foundation -framework ImageIO -framework CoreGraphics -lz -o "${work:?}/$arch/store-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/store-probe"
        "${root:?}/${work:?}/$arch/store-probe" "${root:?}/${work:?}/$arch" "${root:?}/${work:?}/fixtures/good-store.zip"
    else
        xcrun --sdk iphoneos swiftc -typecheck -target "${arch}-apple-ios16.0" \
            -import-objc-header Apelin/PetHUD/LPPetPackStore.h Tests/PetHUDLifecycle/PetPackBridgeCheck.swift
    fi
    printf '架构 %s 的角色包事务存储严格编译链接通过。\n' "$arch"
done
