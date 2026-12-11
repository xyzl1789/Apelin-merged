#!/bin/sh
set -e

cd "$(dirname "$0")"
mkdir -p build build/test_sysroot/bin build/test_sysroot/system/etc

HOST_CLANG="$(command -v clang)"
LDID="$(command -v ldid)"
IOS_SDK="${IOS_SDK:-${SDKROOT:-$HOME/Documents/wiki.qaq.apelin/SDKs/iphoneos17.4-8618351c}}"
NDK_BIN="${NDK_BIN:-$HOME/Documents/wiki.qaq.apelin/Android/sdk/ndk/27.3.13750724/toolchains/llvm/prebuilt/darwin-x86_64/bin}"
NDK_CLANG="$NDK_BIN/aarch64-linux-android29-clang"
NDK_CLANG35="$NDK_BIN/aarch64-linux-android35-clang"
NDK_CXX="$NDK_BIN/aarch64-linux-android29-clang++"
ADB_BIN="${ADB_BIN:-$HOME/Documents/wiki.qaq.apelin/Android/sdk/platform-tools/adb}"

BINDERD_PID=""
ADBD_PID=""
cleanup() {
    if [ -n "$ADBD_PID" ]; then
        kill "$ADBD_PID" 2>/dev/null || true
    fi
    if [ -n "$BINDERD_PID" ]; then
        kill "$BINDERD_PID" 2>/dev/null || true
    fi
    rm -f build/test_binder.sock build/test_display.shm build/test_input.sock
}
trap cleanup EXIT INT TERM

"$HOST_CLANG" -arch arm64 -isysroot "$IOS_SDK" -miphoneos-version-min=16.0 -O2 -Wall -Wextra \
    probe.c -o build/probe
"$LDID" -Sentitlements.plist build/probe

"$HOST_CLANG" -arch arm64 -isysroot "$IOS_SDK" -miphoneos-version-min=16.0 -O2 -Wall -Wextra \
    -Isrc src/main.c src/elf_loader.c src/fast_trampoline.c src/trap.c src/syscalls.c src/vfs.c src/net_epoll.c src/binder_client.c src/display_bridge.c src/x18_emu.c src/entry.S \
    -o build/luros-linux-exec
"$LDID" -Sentitlements.plist build/luros-linux-exec

"$HOST_CLANG" -arch arm64 -isysroot "$IOS_SDK" -miphoneos-version-min=16.0 -O2 -Wall -Wextra \
    -Isrc src/binderd.c -o build/luros-binderd
"$LDID" -Sentitlements.plist build/luros-binderd

"$NDK_CLANG" -nostdlib -pie -Wl,--no-dynamic-linker -Wl,-e,_start tests/01_raw_asm.S -o build/01_raw_asm.elf
"$NDK_CLANG" -O2 -static-pie tests/02_bionic_hello.c -o build/02_bionic_hello_4k.elf
"$NDK_CLANG" -O2 -static-pie -Wl,-z,max-page-size=16384 tests/02_bionic_hello.c -o build/02_bionic_hello_16k.elf

"$HOST_CLANG" -arch arm64 -isysroot "$IOS_SDK" -miphoneos-version-min=16.0 -O2 -Wall -Wextra \
    tests/03_native_bench.c -o build/03_native_bench.macho
"$LDID" -Sentitlements.plist build/03_native_bench.macho
"$NDK_CLANG" -O2 -static-pie tests/03_native_bench.c -o build/03_native_bench.elf

"$NDK_CXX" -std=c++17 -O2 -static-pie tests/04_bionic_threads.cpp -o build/04_bionic_threads.elf
"$NDK_CLANG" -O2 -static-pie tests/05_vfs_proc_test.c -o build/05_vfs_proc_test.elf
"$NDK_CLANG" -O2 -static-pie tests/06_net_epoll_test.c -o build/06_net_epoll_test.elf
"$NDK_CLANG" -O2 -static-pie tests/07_child_helper.c -o build/test_sysroot/bin/child_helper
"$NDK_CLANG" -O2 -static-pie tests/07_fork_exec_scm_test.c -o build/07_fork_exec_scm_test.elf
"$NDK_CLANG" -O2 -static-pie tests/08_binder_ipc_test.c -o build/08_binder_ipc_test.elf
"$NDK_CLANG" -O2 -static-pie tests/09_signals_ashmem_props_test.c -o build/09_signals_ashmem_props_test.elf
"$NDK_CLANG" -O2 -static-pie tests/10_mini_adbd_test.c -o build/10_mini_adbd_test.elf
"$NDK_CLANG35" -O2 -static-pie -fsanitize=shadow-call-stack -Wl,-z,max-page-size=16384 tests/11_android15_scs_bench.c -o build/11_android15_scs_bench.elf
"$NDK_CLANG35" -O2 -static-pie -fsanitize=shadow-call-stack -Wl,-z,max-page-size=16384 tests/12_android15_gui_demo.c -lm -o build/12_android15_gui_demo.elf

printf "ro.product.cpu.abi=arm64-v8a\nro.build.version.sdk=29\n" > build/test_sysroot/system/etc/build.prop
printf "127.0.0.1 localhost\n" > build/test_sysroot/system/etc/hosts

echo "=== 1. Kernel Primitive Probe ==="
./build/probe

echo ""
echo "=== 2. Test 01: Raw ARM64 Linux ELF (expect exit 42) ==="
set +e
./build/luros-linux-exec --stats ./build/01_raw_asm.elf
rc=$?
set -e
echo "Exit code: $rc"
test "$rc" -eq 42

echo ""
echo "=== 3a. Test 02: Android Bionic libc.a (4 KiB page alignment) ==="
./build/luros-linux-exec --stats ./build/02_bionic_hello_4k.elf

echo ""
echo "=== 3b. Test 02: Android Bionic libc.a (16 KiB page alignment) ==="
./build/luros-linux-exec --stats ./build/02_bionic_hello_16k.elf

echo ""
echo "=== 4a. Test 03: Native iOS Mach-O Benchmark ==="
./build/03_native_bench.macho

echo ""
echo "=== 4b. Test 03: Android Bionic ELF Benchmark (on A16 native via luros-linux-exec) ==="
./build/luros-linux-exec --stats ./build/03_native_bench.elf

echo ""
echo "=== 5. Test 04: Multi-threaded C++17 Bionic std::thread + futex + TLS ==="
./build/luros-linux-exec --stats ./build/04_bionic_threads.elf

echo ""
echo "=== 6. Test 05: --sysroot VFS + getdents64 + /proc/self/* ==="
./build/luros-linux-exec --sysroot ./build/test_sysroot --stats ./build/05_vfs_proc_test.elf hello_arg

echo ""
echo "=== 7. Test 06: TCP + abstract AF_UNIX + epoll + eventfd ==="
./build/luros-linux-exec --stats ./build/06_net_epoll_test.elf

echo ""
echo "=== 8. Test 07 (M2-A): fork + execve + memfd_create + SCM_RIGHTS ==="
./build/luros-linux-exec --sysroot ./build/test_sysroot --stats ./build/07_fork_exec_scm_test.elf

echo ""
echo "=== 9. Test 08 (M2-A): 3-Process Android Binder IPC + FD Passing ==="
./build/luros-binderd --socket build/test_binder.sock &
BINDERD_PID=$!
sleep 0.2
./build/luros-linux-exec --binder-sock build/test_binder.sock --stats ./build/08_binder_ipc_test.elf
kill "$BINDERD_PID" 2>/dev/null || true
wait "$BINDERD_PID" 2>/dev/null || true
BINDERD_PID=""

echo ""
echo "=== 10. Test 09 (M2-B): Guest Signals (SIGUSR1/SIGSEGV) + /dev/ashmem + statfs/sysinfo ==="
./build/luros-linux-exec --stats ./build/09_signals_ashmem_props_test.elf

echo ""
echo "=== 11. Test 10 (M2-C): Official Luros ADB <-> Native Bionic mini-adbd ==="
ADB_PORT=15559
./build/luros-linux-exec --sysroot ./build/test_sysroot ./build/10_mini_adbd_test.elf "$ADB_PORT" &
ADBD_PID=$!
sleep 0.3

ANDROID_USER_HOME="$HOME/Documents/wiki.qaq.apelin/Android/.android" \
    "$ADB_BIN" connect "127.0.0.1:$ADB_PORT"
ADB_OUT="$(ANDROID_USER_HOME="$HOME/Documents/wiki.qaq.apelin/Android/.android" \
    "$ADB_BIN" -s "127.0.0.1:$ADB_PORT" shell "echo luros_native_adb")"
echo "adb shell output: $ADB_OUT"
echo "$ADB_OUT" | grep -q "ADB_CHILD_OK:luros_native_adb:pid="
ANDROID_USER_HOME="$HOME/Documents/wiki.qaq.apelin/Android/.android" \
    "$ADB_BIN" disconnect "127.0.0.1:$ADB_PORT" >/dev/null 2>&1 || true

kill "$ADBD_PID" 2>/dev/null || true
wait "$ADBD_PID" 2>/dev/null || true
ADBD_PID=""
echo "ALL REAL ADB LOOPBACK CHECKS PASSED"

echo ""
echo "=== 12. Test 11: Android 15 (API 35) 16 KiB + ShadowCallStack Zero-Trap Benchmark ==="
SCS_OUT="$(./build/luros-linux-exec --stats ./build/11_android15_scs_bench.elf 2>&1)"
echo "$SCS_OUT"
echo "$SCS_OUT" | grep -q "ALL ANDROID 15 SCS CHECKS PASSED"
echo "$SCS_OUT" | grep -q "tls_reads=0"
echo "$SCS_OUT" | grep -vq "fast_scs=0"

echo ""
echo "=== 13. Test 12: Android 15 (API 35) Zero-Copy Display SHM & Touch Input Bridge ==="
GUI_OUT="$(./build/luros-linux-exec --display-shm build/test_display.shm --input-sock build/test_input.sock --stats ./build/12_android15_gui_demo.elf --frames 5 2>&1)"
echo "$GUI_OUT"
echo "$GUI_OUT" | grep -q "ALL ANDROID 15 GUI BRIDGE CHECKS PASSED"
echo "$GUI_OUT" | grep -q "tls_reads=0"
