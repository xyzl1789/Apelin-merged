#!/bin/sh
set -e

cd "$(dirname "$0")"
EXEC="${EXEC:-./build/luros-linux-exec}"
ROOTFS="${ROOTFS:-$HOME/Documents/wiki.qaq.apelin/Android/runtime/rootfs-android28}"

if [ ! -x "$EXEC" ]; then
    echo "Missing executable: $EXEC (run ./run.sh first)" >&2
    exit 1
fi

if [ ! -e "$ROOTFS/system/bin/linker64" ]; then
    echo "Missing AOSP rootfs linker64 under: $ROOTFS" >&2
    exit 1
fi

run_with_timeout() {
    out_file="$1"
    timeout_s="$2"
    shift 2
    "$@" >"$out_file" 2>&1 &
    P=$!
    (
        sleep "$timeout_s"
        if [ -n "$P" ] && kill -0 "$P" 2>/dev/null; then
            kill -9 "$P" 2>/dev/null || true
        fi
    ) >/dev/null 2>&1 </dev/null &
    WATCHDOG_PID=$!
    set +e
    wait "$P"
    rc=$?
    set -e
    if [ -n "$WATCHDOG_PID" ] && kill -0 "$WATCHDOG_PID" 2>/dev/null; then
        pkill -P "$WATCHDOG_PID" 2>/dev/null || true
        kill "$WATCHDOG_PID" 2>/dev/null || true
        wait "$WATCHDOG_PID" 2>/dev/null || true
    fi
    cat "$out_file"
    return "$rc"
}

TMP1="$(mktemp "${TMPDIR:-/tmp}/apelin_aosp_1.XXXXXX")"
TMP2="$(mktemp "${TMPDIR:-/tmp}/apelin_aosp_2.XXXXXX")"
cleanup() {
    rm -f "$TMP1" "$TMP2"
}
trap cleanup EXIT INT TERM

echo "=== 1. Real AOSP dynamic linker64 + libc.so + toybox uname -a ==="
run_with_timeout "$TMP1" 15 "$EXEC" --sysroot "$ROOTFS" --stats "$ROOTFS/system/bin/toybox" uname -a
grep -q "Linux luros-arm64" "$TMP1"

echo ""
echo "=== 2. Real AOSP /system/bin/sh pipeline + AID_SHELL id + /system/framework ==="
run_with_timeout "$TMP2" 15 "$EXEC" --sysroot "$ROOTFS" --stats "$ROOTFS/system/bin/sh" -c 'echo AOSP_SH_OK; /system/bin/toybox id; /system/bin/toybox ls /system/framework | /system/bin/toybox head -n 5'
grep -q "AOSP_SH_OK" "$TMP2"
grep -q "uid=2000(shell)" "$TMP2"

echo ""
echo "ALL REAL AOSP USERSPACE CHECKS PASSED"
