#!/bin/bash
# 只编译项目内跨 UID 夹具；设备上由单独的 root 调用显式运行，不触碰生产端点。
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${1:-}" == --run-fixtures ]]; then
    [[ $# == 2 && "$(id -u)" == 0 ]] || { echo '本步骤须由单独的 root 测试调用运行。' >&2; exit 64; }
    work="$2"
    [[ "$work" =~ ^\.build/pet-daemon-control\.[A-Za-z0-9]+$ && -d "$work" && ! -L "$work" ]] || exit 64
    : "${APELIN_PROJECT_ROOT:?}"
    for arch in arm64 arm64e; do
        for fixture in identity server; do
            (cd "${work:?}/$arch/$fixture" && "${APELIN_PROJECT_ROOT:?}/${work:?}/$arch/$fixture/install/usr/libexec/apelind")
        done
    done
    exit 0
fi
mkdir -p .build
work="$(mktemp -d .build/pet-daemon-control.XXXXXX)"
: "${work:?}"
case "${1:-}" in
    --device)
        [[ "$(id -u)" != 0 ]] || { echo '测试程序必须先由 mobile 编译和签名。' >&2; exit 64; }
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        compiler=(clang)
        ;;
    "") compiler=(xcrun --sdk iphoneos clang -miphoneos-version-min=16.0) ;;
    *) printf '只支持 --device 或 --run-fixtures <本次夹具目录>。\n' >&2; exit 64 ;;
esac
for arch in arm64 arm64e; do
    mkdir -p "${work:?}/$arch/identity/install/usr/libexec" "${work:?}/$arch/server/install/usr/libexec"
    flags=(-arch "$arch" -O2 -g -Wall -Wextra -Werror -Wframe-larger-than=16384
        -IShared/ProcessIdentity -IShared/PetControl -IApelin/PetHUD)
    "${compiler[@]}" "${flags[@]}" Shared/ProcessIdentity/ProcessIdentity.c Shared/PetControl/PetControl.c \
        Tests/PetHUDLifecycle/host_peer_identity.c -o "${work:?}/$arch/identity/install/usr/libexec/apelind"
    "${compiler[@]}" "${flags[@]}" -fobjc-arc -fmodules \
        -include Tests/PetHUDLifecycle/control_server_dependencies.h -c Apelin/PetHUD/LPControl.m \
        -o "${work:?}/$arch/test-control.o"
    sources=()
    for source in Apelin/PetHUD/*.m; do
        [[ "$source" == Apelin/PetHUD/LPControl.m ]] || sources+=("$source")
    done
    "${compiler[@]}" "${flags[@]}" -fobjc-arc -fmodules \
        Shared/ProcessIdentity/ProcessIdentity.c Shared/PetControl/PetControl.c \
        "${sources[@]}" Tests/PetHUDLifecycle/host_control_server.m "${work:?}/$arch/test-control.o" \
        -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics \
        -framework CoreText -framework ImageIO -o "${work:?}/$arch/server/install/usr/libexec/apelind"
    if [[ "${1:-}" == --device ]]; then
        for fixture in identity server; do
            ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/$fixture/install/usr/libexec/apelind"
        done
    fi
    printf '架构 %s 的跨 UID 生产身份和异步服务器严格编译链接通过。\n' "$arch"
done
if [[ "${1:-}" == --device ]]; then
    printf '已签名夹具目录：%s；须另行批准 root 测试，不自动启动。\n' "$work"
else
    rm -rf -- "${work:?}"
fi
