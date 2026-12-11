#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles standalone `qemu-system-aarch64` (TCG JIT, VNC, SLIRP,
# virtio-gpu-pci, UEFI edk2-aarch64-code.fd) for jailbroken iOS arm64 (16.0+)
# on a macOS host using UTM's pinned open-source dependency versions and patches.

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
OUT_TAR="${1:-$PWD/build/qemu-ios-dist/luros-qemu-aarch64-ios-arm64.tar.zst}"
OUT_DIR="$(dirname "$OUT_TAR")"

WORK_ROOT="${RUNNER_TEMP:-$PWD/build}/qemu-ios-work"
SRC_CACHE="$WORK_ROOT/src"
PATCH_CACHE="$WORK_ROOT/patches"
HOST_BIN="$WORK_ROOT/host-bin"
BUILD_ROOT="$WORK_ROOT/build"
PREFIX="$WORK_ROOT/sysroot"
STAGE="$WORK_ROOT/stage"

rm -rf "${BUILD_ROOT:?}" "${PREFIX:?}" "${STAGE:?}" "${HOST_BIN:?}"
mkdir -p "$SRC_CACHE" "$PATCH_CACHE" "$HOST_BIN" "$BUILD_ROOT" \
    "$PREFIX/lib/pkgconfig" "$PREFIX/include" \
    "$STAGE/bin" "$STAGE/lib" "$STAGE/share/qemu" "$OUT_DIR"

REAL_PKG_CONFIG="$(command -v pkg-config || command -v pkgconf)"
cat > "$HOST_BIN/pkg-config" <<EOF
#!/bin/sh
exec env PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig" PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig" "$REAL_PKG_CONFIG" --static "\$@"
EOF
chmod +x "$HOST_BIN/pkg-config"
export PKG_CONFIG="$HOST_BIN/pkg-config"
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig"
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"

cat > "$PREFIX/lib/pkgconfig/zlib.pc" <<'EOF'
prefix=/usr
exec_prefix=${prefix}
libdir=${exec_prefix}/lib
includedir=${prefix}/include

Name: zlib
Description: zlib compression library (iPhoneOS SDK)
Version: 1.2.12
Libs: -lz
Cflags:
EOF

IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path)"
IOS_CLANG="$(xcrun --sdk iphoneos --find clang)"
IOS_CXX="$(xcrun --sdk iphoneos --find clang++)"
IOS_AR="$(xcrun --sdk iphoneos --find ar)"
IOS_NM="$(xcrun --sdk iphoneos --find nm)"
IOS_RANLIB="$(xcrun --sdk iphoneos --find ranlib)"
IOS_STRIP="$(xcrun --sdk iphoneos --find strip)"
HOST_CLANG="/usr/bin/clang"
NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"

TARGET_TRIPLE="-target arm64-apple-ios16.0"
COMPAT_CFLAGS="-Wno-implicit-function-declaration -Wno-int-conversion -Wno-incompatible-function-pointer-types -Wno-unused-command-line-argument"
ARCH_FLAGS="-arch arm64 -isysroot $IOS_SDK -miphoneos-version-min=16.0 $TARGET_TRIPLE -O2"
CROSS_CPPFLAGS="-arch arm64 -isysroot $IOS_SDK -miphoneos-version-min=16.0 $TARGET_TRIPLE -I$PREFIX/include"
CROSS_CFLAGS="$ARCH_FLAGS -I$PREFIX/include -fPIC $COMPAT_CFLAGS"
CROSS_CXXFLAGS="$ARCH_FLAGS -I$PREFIX/include -fPIC -Wno-unused-command-line-argument"
CROSS_LDFLAGS="$ARCH_FLAGS -L$PREFIX/lib -liconv -framework CoreFoundation"

export ac_cv_func_pipe2=no
export ac_cv_func_dup3=no
export gl_cv_onwards_func_strchrnul=future

# Copy macOS IOKit/libkern headers into sysroot include (UTM approach) so QEMU's
# block/darwin probing builds cleanly targeting iPhoneOS.
if [ -d "$MACOS_SDK/System/Library/Frameworks/IOKit.framework/Headers" ]; then
    cp -R "$MACOS_SDK/System/Library/Frameworks/IOKit.framework/Headers" "$PREFIX/include/IOKit"
    rm -f "$PREFIX/include/IOKit/storage/IOMedia.h"
    find "$PREFIX/include/IOKit" -type f -exec sed -i '' \
        -e 's/#if KERNEL_USER32/#if 0/g' \
        -e 's/#if !KERNEL_USER32/#if 1/g' \
        -e 's/#if KERNEL/#if 0/g' \
        -e 's/#if !KERNEL/#if 1/g' \
        -e 's/__UNAVAILABLE_PUBLIC_IOS;/;/g' {} +
fi
if [ -f "$MACOS_SDK/usr/include/libkern/OSTypes.h" ]; then
    mkdir -p "$PREFIX/include/libkern"
    cp "$MACOS_SDK/usr/include/libkern/OSTypes.h" "$PREFIX/include/libkern/OSTypes.h"
fi

LIBUCONTEXT_REPO="https://github.com/utmapp/libucontext.git"
LIBUCONTEXT_COMMIT="9b1d8f01a6e99166f9808c79966abe10786de8b6"
FFI_URL="https://github.com/libffi/libffi/releases/download/v3.5.0/libffi-3.5.0.tar.gz"
ICONV_URL="https://ftp.gnu.org/gnu/libiconv/libiconv-1.16.tar.gz"
GETTEXT_URL="https://ftp.gnu.org/gnu/gettext/gettext-0.22.5.tar.gz"
GLIB_URL="https://download.gnome.org/sources/glib/2.83/glib-2.83.0.tar.xz"
PIXMAN_URL="https://www.cairographics.org/releases/pixman-0.38.0.tar.gz"
SLIRP_URL="https://github.com/utmapp/libslirp/releases/download/v4.9.1-release-mirror/libslirp-v4.9.1.tar.gz"
QEMU_URL="https://github.com/utmapp/qemu/releases/download/v10.0.12-utm/qemu-10.0.12-utm.tar.xz"

write_meson_cross() {
    local cross_path="$1"
    local sys_name="$2"
    cat > "$cross_path" <<EOF
[binaries]
c = '$IOS_CLANG'
cpp = '$IOS_CXX'
objc = '$IOS_CLANG'
objcpp = '$IOS_CXX'
ar = '$IOS_AR'
nm = '$IOS_NM'
ranlib = '$IOS_RANLIB'
strip = '$IOS_STRIP'
pkgconfig = '$HOST_BIN/pkg-config'
pkg-config = '$HOST_BIN/pkg-config'
python = '$(command -v python3)'
EOF
    if command -v glib-mkenums >/dev/null 2>&1; then
        echo "glib-mkenums = '$(command -v glib-mkenums)'" >> "$cross_path"
    fi
    if command -v glib-compile-resources >/dev/null 2>&1; then
        echo "glib-compile-resources = '$(command -v glib-compile-resources)'" >> "$cross_path"
    fi
    cat >> "$cross_path" <<EOF

[host_machine]
system = '$sys_name'
kernel = 'xnu'
subsystem = 'ios'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'

[built-in options]
c_args = ['-arch', 'arm64', '-isysroot', '$IOS_SDK', '-miphoneos-version-min=16.0', '-target', 'arm64-apple-ios16.0', '-O2', '-I$PREFIX/include', '-fPIC', '-Wno-implicit-function-declaration', '-Wno-int-conversion', '-Wno-unused-command-line-argument']
cpp_args = ['-arch', 'arm64', '-isysroot', '$IOS_SDK', '-miphoneos-version-min=16.0', '-target', 'arm64-apple-ios16.0', '-O2', '-I$PREFIX/include', '-fPIC', '-Wno-unused-command-line-argument']
objc_args = ['-arch', 'arm64', '-isysroot', '$IOS_SDK', '-miphoneos-version-min=16.0', '-target', 'arm64-apple-ios16.0', '-O2', '-I$PREFIX/include', '-fPIC', '-Wno-unused-command-line-argument']
c_link_args = ['-arch', 'arm64', '-isysroot', '$IOS_SDK', '-miphoneos-version-min=16.0', '-target', 'arm64-apple-ios16.0', '-L$PREFIX/lib', '-liconv', '-framework', 'CoreFoundation']
cpp_link_args = ['-arch', 'arm64', '-isysroot', '$IOS_SDK', '-miphoneos-version-min=16.0', '-target', 'arm64-apple-ios16.0', '-L$PREFIX/lib', '-liconv', '-framework', 'CoreFoundation']
objc_link_args = ['-arch', 'arm64', '-isysroot', '$IOS_SDK', '-miphoneos-version-min=16.0', '-target', 'arm64-apple-ios16.0', '-L$PREFIX/lib', '-liconv', '-framework', 'CoreFoundation']

[properties]
needs_exe_wrapper = true
growing_stack = false
has_function_pipe2 = false
has_function_dup3 = false
have_posix_getpwuid_r = true
have_posix_getgrgid_r = true
EOF
}

CROSS_IOS="$WORK_ROOT/meson-ios-arm64.cross"
CROSS_DARWIN="$WORK_ROOT/meson-darwin-arm64.cross"
write_meson_cross "$CROSS_IOS" "ios"
write_meson_cross "$CROSS_DARWIN" "darwin"

fetch_and_unpack() {
    local url="$1"
    local file
    file="$(basename "$url")"
    local archive="$SRC_CACHE/$file"
    if [ ! -f "$archive" ]; then
        echo "=== Downloading $file ===" >&2
        curl -fL --retry 4 --retry-delay 5 "$url" -o "$archive"
    fi
    local name="${file%.tar.*}"
    local dir="$BUILD_ROOT/$name"
    rm -rf "${dir:?}"
    tar -xf "$archive" -C "$BUILD_ROOT"

    case "$name" in
        gettext-0.22.5|glib-2.83.0|pixman-0.38.0|libslirp-v4.9.1|qemu-10.0.12-utm)
            local pfile="$PATCH_CACHE/${name}.patch"
            echo "=== Applying UTM patch ${name}.patch ===" >&2
            curl -fsSL --retry 4 --retry-delay 3 \
                "https://raw.githubusercontent.com/utmapp/UTM/main/patches/${name}.patch" \
                -o "$pfile"
            patch -d "$dir" -p1 < "$pfile" >&2
            ;;
    esac

    echo "$dir"
}

run_autotools() {
    local dir="$1"
    shift
    echo "=== Autotools building $(basename "$dir") ==="
    (
        cd "$dir"
        export CC="$IOS_CLANG"
        export CPP="$IOS_CLANG -E"
        export CXX="$IOS_CXX"
        export AR="$IOS_AR"
        export RANLIB="$IOS_RANLIB"
        export STRIP="$IOS_STRIP"
        export CPPFLAGS="$CROSS_CPPFLAGS"
        export CFLAGS="$CROSS_CFLAGS"
        export CXXFLAGS="$CROSS_CXXFLAGS"
        export LDFLAGS="$CROSS_LDFLAGS"
        ./configure --prefix="$PREFIX" --host=aarch64-apple-darwin --disable-shared --enable-static "$@"
        make -j"$NCPU"
        make install
    )
}

run_meson() {
    local cross_file="$1"
    local dir="$2"
    shift 2
    echo "=== Meson building $(basename "$dir") ==="
    local bdir="$dir/build-ios"
    rm -rf "${bdir:?}"
    meson setup "$bdir" "$dir" \
        --cross-file="$cross_file" \
        --prefix="$PREFIX" \
        --default-library=static \
        --buildtype=release \
        "$@"
    ninja -C "$bdir" -j"$NCPU"
    ninja -C "$bdir" install
}

# 1. libucontext (replaces broken sigaltstack coroutines on iOS)
UCONTEXT_DIR="$BUILD_ROOT/libucontext"
rm -rf "${UCONTEXT_DIR:?}"
git clone "$LIBUCONTEXT_REPO" "$UCONTEXT_DIR"
git -C "$UCONTEXT_DIR" checkout "$LIBUCONTEXT_COMMIT"
run_meson "$CROSS_IOS" "$UCONTEXT_DIR" -Dfreestanding=true
test -f "$PREFIX/lib/libucontext.a"

# 2. libffi
FFI_DIR="$(fetch_and_unpack "$FFI_URL")"
run_autotools "$FFI_DIR"

# 3. libiconv
ICONV_DIR="$(fetch_and_unpack "$ICONV_URL")"
run_autotools "$ICONV_DIR"

# 4. gettext runtime (intl only)
GETTEXT_DIR="$(fetch_and_unpack "$GETTEXT_URL")"
run_autotools "$GETTEXT_DIR/gettext-runtime" \
    --disable-java --disable-csharp --without-emacs \
    --with-libiconv-prefix="$PREFIX"
printf '#include <libintl.h>\nint main(void){return ngettext("a","b",1)==0;}\n' | \
    "$IOS_CLANG" $CROSS_CFLAGS -x c - -o "$WORK_ROOT/test-intl" -lintl $CROSS_LDFLAGS
rm -f "$WORK_ROOT/test-intl"

# 5. glib (uses system='ios' cross file)
GLIB_DIR="$(fetch_and_unpack "$GLIB_URL")"
run_meson "$CROSS_IOS" "$GLIB_DIR" -Dtests=false -Ddtrace=disabled -Dlibmount=disabled -Dselinux=disabled -Dnls=disabled

# 6. pixman
PIXMAN_DIR="$(fetch_and_unpack "$PIXMAN_URL")"
run_autotools "$PIXMAN_DIR" --disable-arm-iwmmxt --disable-arm-simd --disable-arm-neon --disable-arm-a64-neon --disable-gtk

# 7. libslirp (uses system='darwin' cross file)
SLIRP_DIR="$(fetch_and_unpack "$SLIRP_URL")"
run_meson "$CROSS_DARWIN" "$SLIRP_DIR"

# 8. QEMU 10.0.12-utm (aarch64-softmmu with TCG JIT, VNC, SLIRP, virtio-gpu)
QEMU_DIR="$(fetch_and_unpack "$QEMU_URL")"
QEMU_BUILD="$QEMU_DIR/build-ios"
rm -rf "${QEMU_BUILD:?}"
mkdir -p "$QEMU_BUILD"

echo "=== Building QEMU (aarch64-softmmu) ==="
(
    cd "$QEMU_BUILD"
    unset CC CPP CXX OBJC OBJCC CPPFLAGS CFLAGS CXXFLAGS OBJCFLAGS LDFLAGS SDKROOT
    export AR="$IOS_AR"
    export NM="$IOS_NM"
    export RANLIB="$IOS_RANLIB"
    export STRIP="$IOS_STRIP"
    export PKG_CONFIG="$HOST_BIN/pkg-config"
    ../configure \
        --prefix="$PREFIX" \
        --cross-prefix="" \
        --cc="$IOS_CLANG" \
        --cxx="$IOS_CXX" \
        --objcc="$IOS_CLANG" \
        --host-cc="$HOST_CLANG" \
        --python="$(command -v python3)" \
        --cpu=aarch64 \
        --target-list=aarch64-softmmu \
        --enable-tcg \
        --enable-vnc \
        --enable-slirp \
        --enable-ucontext \
        --with-coroutine=libucontext \
        --disable-hvf \
        --extra-cflags="$CROSS_CFLAGS -D_FORTIFY_SOURCE=0" \
        --extra-cxxflags="$CROSS_CXXFLAGS -D_FORTIFY_SOURCE=0" \
        --extra-objcflags="$CROSS_CFLAGS" \
        --extra-ldflags="$CROSS_LDFLAGS -framework Foundation -framework CoreFoundation" \
        --disable-cocoa \
        --disable-sdl \
        --disable-gtk \
        --disable-spice \
        --disable-coreaudio \
        --disable-libusb \
        --disable-curl \
        --disable-curses \
        --disable-docs \
        --disable-tools \
        --disable-guest-agent \
        --disable-slirp-smbd \
        --disable-gnutls \
        --disable-gcrypt \
        --disable-nettle \
        --disable-zstd \
        --disable-vnc-jpeg \
        --disable-vnc-sasl \
        --disable-debug-info \
        --disable-werror
    ninja -j"$NCPU" qemu-system-aarch64
)

cp "$QEMU_BUILD/qemu-system-aarch64" "$STAGE/bin/qemu-system-aarch64"
chmod +x "$STAGE/bin/qemu-system-aarch64"

if [ -f "$QEMU_DIR/pc-bios/edk2-aarch64-code.fd.bz2" ]; then
    bzip2 -dc "$QEMU_DIR/pc-bios/edk2-aarch64-code.fd.bz2" > "$STAGE/share/qemu/edk2-aarch64-code.fd"
elif [ -f "$QEMU_BUILD/pc-bios/edk2-aarch64-code.fd" ]; then
    cp "$QEMU_BUILD/pc-bios/edk2-aarch64-code.fd" "$STAGE/share/qemu/edk2-aarch64-code.fd"
else
    echo "error: edk2-aarch64-code.fd not found in QEMU build" >&2
    exit 1
fi

# Rebase any non-system dylibs if dynamically linked
while IFS= read -r dep; do
    case "$dep" in
        /System/*|/usr/lib/*|@*|""|*"qemu-system-aarch64"*)
            ;;
        *)
            base="$(basename "$dep")"
            if [ -f "$dep" ]; then
                cp -L "$dep" "$STAGE/lib/$base"
                chmod +x "$STAGE/lib/$base"
                install_name_tool -id "@rpath/$base" "$STAGE/lib/$base"
                install_name_tool -change "$dep" "@executable_path/../lib/$base" "$STAGE/bin/qemu-system-aarch64"
                ldid -S "$STAGE/lib/$base"
            fi
            ;;
    esac
done < <(otool -L "$STAGE/bin/qemu-system-aarch64" | awk 'NR>1 {print $1}')

echo "=== Linked libraries check ==="
otool -L "$STAGE/bin/qemu-system-aarch64"
if otool -L "$STAGE/bin/qemu-system-aarch64" | grep -E '/opt/homebrew|/usr/local' ; then
    echo "error: leaked Homebrew/usr/local dylib reference" >&2
    exit 1
fi

ldid -S"$SCRIPT_DIR/entitlements.plist" "$STAGE/bin/qemu-system-aarch64"
ldid -e "$STAGE/bin/qemu-system-aarch64"

tar -C "$STAGE" -cf - . | zstd -19 -T0 -f -o "$OUT_TAR"
(cd "$OUT_DIR" && shasum -a 256 "$(basename "$OUT_TAR")" > SHA256SUMS && cat SHA256SUMS)
ls -lh "$OUT_TAR"
