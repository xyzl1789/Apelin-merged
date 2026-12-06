#!/bin/bash
# 只运行项目内无窗口生产服务器探针，不建立生产端点或读写真实偏好。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet-control-server.XXXXXX)"
: "${work:?}"
passed=false
trap 'if $passed; then rm -rf -- "${work:?}"; else printf "服务器回归现场保留：%s\n" "$work" >&2; fi' EXIT
case "${1:-}" in
    --device)
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
        root="$APELIN_PROJECT_ROOT"; compiler=(clang)
        ;;
    "") root="$PWD"; compiler=(xcrun --sdk iphoneos clang -miphoneos-version-min=16.0) ;;
    *) printf '只支持 --device 或不传参数。\n' >&2; exit 64 ;;
esac
for arch in arm64 arm64e; do
    mkdir -p "${work:?}/$arch"
    flags=(-arch "$arch" -fobjc-arc -fmodules -O2 -g -Wall -Wextra -Werror
        -IApelin/PetHUD -IShared/ProcessIdentity -IShared/PetControl)
    # 无测试替换的生产对象也必须严格编译；不运行或连接它。
    "${compiler[@]}" "${flags[@]}" -c Apelin/PetHUD/LPControl.m -o "${work:?}/$arch/production-control.o"
    "${compiler[@]}" "${flags[@]}" -include Tests/PetHUDLifecycle/control_server_dependencies.h \
        -c Apelin/PetHUD/LPControl.m -o "${work:?}/$arch/test-control.o"
    sources=()
    for source in Apelin/PetHUD/*.m; do
        [[ "$source" == Apelin/PetHUD/LPControl.m ]] || sources+=("$source")
    done
    "${compiler[@]}" "${flags[@]}" Shared/ProcessIdentity/ProcessIdentity.c Shared/PetControl/PetControl.c \
        "${sources[@]}" Tests/PetHUDLifecycle/control_server.m "${work:?}/$arch/test-control.o" \
        -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics \
        -framework CoreText -framework ImageIO -o "${work:?}/$arch/control-server-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/control-server-probe"
        (cd "${work:?}/$arch" && "${root:?}/${work:?}/$arch/control-server-probe")
    fi
    printf '架构 %s 的真实控制服务器严格编译链接通过。\n' "$arch"
done
passed=true
