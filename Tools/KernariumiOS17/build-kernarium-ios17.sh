#!/usr/bin/env bash
set -euo pipefail

# Experimental CI backport script: builds Kernarium's mainline Linux 6.18 UML
# Android 17 CLI host targeting physical iOS 17.0 arm64 using Kernarium's
# Mesa llvmpipe/virglrenderer software GPU path (avoiding Metal 4 / KosmicKrisp)
# + VNC + SLIRP ADB forwarding.

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_REPO="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"
OUT_TAR="${1:-$ROOT_REPO/build/kernarium-ios17-dist/luros-kernarium-ios17-arm64.tar.zst}"
OUT_DIR="$(dirname "$OUT_TAR")"

WORK_ROOT="${RUNNER_TEMP:-$ROOT_REPO/build}/kernarium-ios17-work"
SRC_DIR="$WORK_ROOT/Kernarium"
BUILD_DIR="$WORK_ROOT/build-ios"
STAGE="$WORK_ROOT/stage"

rm -rf "${WORK_ROOT:?}"
mkdir -p "$WORK_ROOT" "$STAGE/bin" "$STAGE/share/kernel" "$OUT_DIR"

echo "=== 1. Cloning upstream imxieyi/Kernarium ==="
git clone --depth 1 https://github.com/imxieyi/Kernarium.git "$SRC_DIR"

echo "=== 2. Patching deployment floor (26.0 -> 17.0) and enabling software Virgl GPU for iOS 17 ==="
python3 - "$SRC_DIR" <<'PY'
import pathlib, re, sys

root = pathlib.Path(sys.argv[1])

def replace_checked(rel_path: str, old: str, new: str) -> None:
    p = root / rel_path
    if not p.exists():
        return
    txt = p.read_text(encoding="utf-8")
    if old in txt:
        p.write_text(txt.replace(old, new), encoding="utf-8")

# Lower iOS deployment floor from 26.0 -> 17.0 across CMake & dependency scripts
for rel in (
    "cmake/toolchains/Apple.cmake",
    "dependencies/build-ios-network.sh",
    "dependencies/build-apple-gpu.sh",
    "dependencies/VerifyAppleGpuPrefix.cmake",
    "dependencies/cmake/VerifyAppleGpuPrefix.cmake",
):
    replace_checked(rel, "set(_uml_apple_deployment_target 26.0)", "set(_uml_apple_deployment_target 17.0)")
    replace_checked(rel, "DEPLOYMENT_TARGET=26.0", "DEPLOYMENT_TARGET=17.0")
    replace_checked(rel, "-miphoneos-version-min=26.0", "-miphoneos-version-min=17.0")

# Allow UML_GPU_SOFTWARE_RENDERER on iOS device when UML_FORCE_SOFTWARE_GPU=ON
cmake_root = root / "CMakeLists.txt"
txt = cmake_root.read_text(encoding="utf-8")
txt = txt.replace(
    'if(UML_APPLE_PLATFORM STREQUAL "ios-simulator")',
    'if(UML_APPLE_PLATFORM STREQUAL "ios-simulator" OR UML_FORCE_SOFTWARE_GPU)',
)
cmake_root.write_text(txt, encoding="utf-8")

# Allow macOS/CLI targets to configure for iOS device headless launcher when UML_FORCE_HEADLESS_IOS=ON
darwin_cmake = root / "darwin/CMakeLists.txt"
if darwin_cmake.exists():
    dtxt = darwin_cmake.read_text(encoding="utf-8")
    dtxt = dtxt.replace(
        'if(NOT UML_TARGET_MACOS)\n        message(FATAL_ERROR "The CLI is currently supported only for macOS")\n    endif()',
        'if(NOT UML_TARGET_MACOS AND NOT UML_FORCE_HEADLESS_IOS)\n        message(FATAL_ERROR "The CLI is currently supported only for macOS")\n    endif()',
    )
    darwin_cmake.write_text(dtxt, encoding="utf-8")

# Point build-apple-gpu.sh --platform ios to software rasterizer variant when Luros backports iOS 17
gpu_sh = root / "dependencies/build-apple-gpu.sh"
if gpu_sh.exists():
    gtxt = gpu_sh.read_text(encoding="utf-8")
    gtxt = re.sub(
        r'(ios-simulator\))',
        r'ios|ios-simulator)',
        gtxt,
        count=1,
    )
    gpu_sh.write_text(gtxt, encoding="utf-8")
PY

cd "$SRC_DIR"
echo "=== 3. Preparing Kernarium dependency sources ==="
sh dependencies/prepare.sh --product ios-network --product apple-gpu-vulkan-experiment

echo "=== 4. Building iOS network (GLib + libslirp) & iOS 17 software GPU (virglrenderer + Mesa llvmpipe) ==="
NET_PREFIX="$WORK_ROOT/prefix-ios-net"
GPU_PREFIX="$WORK_ROOT/prefix-ios-gpu"
sh dependencies/build-ios-network.sh --platform ios --prefix "$NET_PREFIX"
sh dependencies/build-apple-gpu.sh --platform ios --prefix "$GPU_PREFIX"

echo "=== 5. Configuring & building Android 17 UML CLI for iOS 17 arm64 ==="
cmake -S "$SRC_DIR" -B "$BUILD_DIR" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$SRC_DIR/cmake/toolchains/Apple.cmake" \
    -DCMAKE_BUILD_TYPE=Release \
    -DUML_APPLE_PLATFORM=ios \
    -DUML_FORCE_SOFTWARE_GPU=ON \
    -DUML_FORCE_HEADLESS_IOS=ON \
    -DUML_BUILD_ANDROID17_CLI=ON \
    -DUML_BUILD_KERNEL_RUNNER=ON \
    -DUML_BUILD_NETWORK_PROVIDER=ON \
    -DUML_BUILD_GPU=ON \
    -DUML_BUILD_AUDIO=OFF \
    -DUML_BUILD_UNIT_TESTS=OFF \
    -DUML_BUILD_TOOLING_TESTS=OFF \
    -DUML_NETWORK_DEPENDENCY_PREFIX="$NET_PREFIX" \
    -DUML_APPLE_GPU_DEPENDENCY_PREFIX="$GPU_PREFIX"

NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
cmake --build "$BUILD_DIR" -j"$NCPU"

CLI_BIN="$(find "$BUILD_DIR" -type f \( -name "*android17*" -o -name "uml-android*" \) -perm +111 | head -n 1 || true)"
if [ -z "$CLI_BIN" ] || [ ! -f "$CLI_BIN" ]; then
    echo "error: failed to locate built Kernarium android17 binary in $BUILD_DIR" >&2
    find "$BUILD_DIR" -maxdepth 4 -type f -perm +111
    exit 1
fi

cp "$CLI_BIN" "$STAGE/bin/kernarium-android"
chmod +x "$STAGE/bin/kernarium-android"

echo "=== 6. Bundling prebuilt Kernarium 6.18 4K Android kernel ==="
KERN_TAR="$WORK_ROOT/android-kernel.tar.gz"
curl -fL --retry 4 --retry-delay 5 \
    "https://github.com/imxieyi/Kernarium/releases/download/andarium-1.2/android-6.18-arm64-4k-order3-fix-d1.tar.gz" \
    -o "$KERN_TAR"
tar -xzf "$KERN_TAR" -C "$STAGE/share/kernel"

if command -v ldid >/dev/null 2>&1; then
    ldid -S"$ROOT_REPO/Tools/QEMUiOS/entitlements.plist" "$STAGE/bin/kernarium-android"
fi

tar -C "$STAGE" -cf - . | zstd -19 -T0 -f -o "$OUT_TAR"
(cd "$OUT_DIR" && shasum -a 256 "$(basename "$OUT_TAR")" > SHA256SUMS && cat SHA256SUMS)
ls -lh "$OUT_TAR"
