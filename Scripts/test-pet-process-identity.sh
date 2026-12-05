#!/bin/bash
# 只运行生产进程读取器与项目内测试子进程，不启动桌宠、主应用或系统服务。
# macOS：bash Scripts/test-pet-process-identity.sh
# 本机：bash Scripts/test-pet-process-identity.sh --device
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work="$(mktemp -d .build/pet-process-identity.XXXXXX)"
: "${work:?}"
trap 'rm -rf -- "${work:?}"' EXIT

if [[ "${1:-}" == --device ]]; then
    : "${APELIN_PROJECT_ROOT:?}" "${APELIN_TOOLCHAIN_BIN:?}"
    root="$APELIN_PROJECT_ROOT"
    compiler=(clang)
    architectures=(arm64 arm64e)
else
    root="$PWD"
    compiler=(xcrun --sdk macosx clang -mmacosx-version-min=13.0)
    architectures=(arm64)
fi
for arch in "${architectures[@]}"; do
    mkdir -p "${work:?}/$arch"
    # 单独限制生产读取器栈帧；不能让测试程序主线程的大型反例掩盖工作线程问题。
    "${compiler[@]}" -arch "$arch" -std=c11 -O2 -Wall -Wextra -Werror -Wframe-larger-than=16384 \
        -IShared/ProcessIdentity -c Shared/ProcessIdentity/ProcessIdentity.c \
        -o "${work:?}/$arch/process-identity.o"
    "${compiler[@]}" -arch "$arch" -std=c11 -O2 -Wall -Wextra -Werror \
        -IShared/ProcessIdentity "${work:?}/$arch/process-identity.o" \
        Tests/PetHUDLifecycle/process_identity.c -o "${work:?}/$arch/identity-probe"
    if [[ "${1:-}" == --device ]]; then
        ldid -STests/PetHUDLifecycle/Tool.entitlements "${work:?}/$arch/identity-probe"
    fi
    # 本地 socket 使用相对路径，避免 roothide 的真实项目路径超出 sockaddr_un 的上限。
    # 实际执行路径只由本轮环境生成，不写入源码或其他持久记录。
    (cd "${work:?}/$arch" && "${root:?}/${work:?}/$arch/identity-probe")
    printf '架构 %s 的生产内核身份基础层回归通过。\n' "$arch"
done
