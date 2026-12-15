#!/usr/bin/env bash

set -u -o pipefail

label="${XCBUILD_LABEL:-xcodebuild}"
raw_log="$(mktemp -t "apelin-${label//\//_}.raw.XXXXXX.log")"
log="$(mktemp -t "apelin-${label//\//_}.XXXXXX.log")"
trap 'rm -f "$raw_log" "$log"' EXIT

if xcodebuild "$@" >"$raw_log" 2>&1; then
    xcode_status=0
else
    xcode_status=$?
fi

perl -pe 's/\r/\n/g; s/\x08//g; s/\x04//g' "$raw_log" >"$log"

if command -v xcbeautify >/dev/null 2>&1; then
    xcbeautify --disable-colored-output --disable-logging <"$log"
else
    cat "$log"
fi

error_pattern='(^|[[:space:]])error:|^\*\* (BUILD|TEST|ARCHIVE|CLEAN|ANALYZE) FAILED \*\*|^Testing failed:|^Failing tests:'
# Swift 诊断中的源码和指示线仍原样显示，但源码参数 error: 不是编译错误。
# SwiftPM 的可选仓库缓存竞争时可能输出 skipping cache due to an error 警告；
# 这本身不代表构建失败，若构建确实失败，xcode_status 仍为非零。
benign_error_pattern='^[0-9]+:[[:space:]]*(warning:[[:space:]]*)?skipping cache due to an error:'
error_lines="$(grep -En "$error_pattern" "$log" 2>/dev/null \
    | grep -Ev '^[0-9]+:[[:space:]]*([0-9]+[[:space:]]*)?\|' \
    | grep -Ev "$benign_error_pattern" || true)"

if [[ "$xcode_status" -ne 0 ]]; then
    echo "error: [$label] xcodebuild failed (exit status $xcode_status)" >&2
elif [[ -n "$error_lines" ]]; then
    echo "error: [$label] xcodebuild reported errors (below)" >&2
else
    exit 0
fi
if [[ -n "$error_lines" ]]; then
    head -40 <<<"$error_lines" >&2
else
    # No line matched: the failure is one xcodebuild reported in a shape this
    # grep does not know, and the reason went to the log instead. SwiftPM's
    # `Could not resolve package dependencies:` is that shape — its cause is
    # the lines after it, which are not prefixed with `error:`. Keep them.
    echo "no line matched the error pattern; the log's end follows" >&2
    tail -n 80 "$log" >&2
fi
[[ "$xcode_status" -eq 0 ]] || exit "$xcode_status"
exit 1
