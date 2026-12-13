#!/bin/bash
# 仅运行项目内纯编码／真实本地 socket 夹具，不读会话、不连生产端点、不操作屏幕。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet-approval-wire.XXXXXX)"
: "${work:?}"
case "${1:-}" in
    --device)
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        root="$APELIN_PROJECT_ROOT"
        compiler=(clang)
        architectures=(arm64 arm64e)
        ;;
    "")
        root="$PWD"
        compiler=(xcrun --sdk macosx clang -mmacosx-version-min=13.0)
        architectures=(arm64)
        ;;
    *) printf '只支持 --device 或不传参数。\n' >&2; exit 64 ;;
esac
for arch in "${architectures[@]}"; do
    "${compiler[@]}" -arch "$arch" -std=c11 -O2 -g -Wall -Wextra -Werror -Wframe-larger-than=16384 \
        -IShared/ProcessIdentity -IShared/PetControl \
        Shared/ProcessIdentity/ProcessIdentity.c Shared/PetControl/PetControl.c \
        Tests/PetHUDLifecycle/ApprovalWireCheck.c -o "${work:?}/wire-$arch"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/wire-$arch"
    fi
    "${root:?}/${work:?}/wire-$arch"
done
# 成功才清理本次项目内目录，失败保留现场。
rm -rf -- "${work:?}"
