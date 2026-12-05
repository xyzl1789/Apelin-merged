#!/bin/bash
# 仅操作项目临时目录中的端点与测试线程，不启动真实桌宠或系统服务。
# macOS：不传参数；设备：--device。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet-control.XXXXXX)"
: "${work:?}"
trap 'rm -rf -- "${work:?}"' EXIT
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
    mkdir -p "${work:?}/$arch"
    "${compiler[@]}" -arch "$arch" -std=c11 -O2 -Wall -Wextra -Werror \
        -IShared/ProcessIdentity -IShared/PetControl \
        Shared/ProcessIdentity/ProcessIdentity.c Shared/PetControl/PetControl.c \
        Tests/PetHUDLifecycle/control_transport.c -o "${work:?}/$arch/control-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/control-probe"
    fi
    (cd "${work:?}/$arch" && "${root:?}/${work:?}/$arch/control-probe")
    printf '架构 %s 的桌宠原生控制基础层回归通过。\n' "$arch"
done
