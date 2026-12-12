#!/bin/bash
# 用已构建的 ApelinKit 模块独立检查通知标题同步，不打开 App、不调用真实通知服务。
# 用法：bash Scripts/test-notice-title-sync.sh <ApelinKit modules directory>
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
python3 -I -B "$root/Tests/NoticeTitleSync/test_contract.py"
command -v xcrun >/dev/null || { echo '错误：此回归需要 Xcode 的 xcrun。' >&2; exit 69; }
modules="${1:?需要 ApelinKit 模块目录}"
work="$(mktemp -d "${TMPDIR:-/tmp}/apelin-notice-title.XXXXXX")"
trap 'rm -rf -- "${work:?}"' EXIT
objects=()
for module in ApelinCore ApelinProtocol; do
    if [[ -f "$modules/$module.o" ]]; then
        objects+=("$modules/$module.o")
    else
        while IFS= read -r object; do objects+=("$object"); done < <(find "$modules/.." "$modules" -maxdepth 2 -path "*/$module.build/*.o" | sort -u)
    fi
done
[[ ${#objects[@]} -ge 2 ]] || { echo '错误：未找到 ApelinKit 模块对象。' >&2; exit 1; }
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" "${objects[@]}" \
    "$root/Apelin/Interface/Chats/ChatSummary.swift" \
    "$root/Apelin/Interface/Chats/ChatNoticeTitleSync.swift" \
    "$root/Tests/NoticeTitleSync/NoticeTitleSyncCheck.swift" -o "$work/notice-title-sync"
"$work/notice-title-sync"
