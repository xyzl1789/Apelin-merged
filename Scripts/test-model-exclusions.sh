#!/bin/bash
# 用真实协议模块编译模型排除偏好回归；只写随机隔离偏好域。
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
command -v xcrun >/dev/null || { echo '错误：此回归需要 Xcode 的 xcrun。' >&2; exit 69; }
modules="${1:?需要 ApelinKit 模块目录}"
work="$(mktemp -d "${TMPDIR:-/tmp}/apelin-model-exclusions.XXXXXX")"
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
    "$root/Apelin/Service/ModelExclusions.swift" \
    "$root/Tests/ModelPicker/ModelExclusionsCheck.swift" -o "$work/model-exclusions"
"$work/model-exclusions"
