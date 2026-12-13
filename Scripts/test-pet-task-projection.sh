#!/bin/bash
# 有Xcode与已构建ApelinCore/ApelinProtocol模块时，执行独立Swift生产模型回归。
# 本机Swift不能加载iOS标准库，语法解析不构成这些断言的执行。
set -euo pipefail
cd "$(dirname "$0")/.."
: "${1:?请传入已构建的ApelinCore与ApelinProtocol模块目录}"
modules="$1"
mkdir -p .build
work="$(mktemp -d .build/pet-task-projection.XXXXXX)"
: "${work:?}"
trap 'rm -rf -- "${work:?}"' EXIT
objects=()
for module in ApelinCore ApelinProtocol; do
    if [[ -f "$modules/$module.o" ]]; then objects+=("$modules/$module.o")
    else
        while IFS= read -r object; do objects+=("$object"); done < <(find "$modules/.." "$modules" -maxdepth 2 -path "*/$module.build/*.o" | sort -u)
    fi
done
[[ ${#objects[@]} -ge 2 ]] || { printf '缺少ApelinCore/ApelinProtocol构建对象。\n' >&2; exit 69; }
xcrun --sdk macosx swiftc -swift-version 5 -target arm64-apple-macos13.0 -I "$modules" \
    "${objects[@]}" Shared/Protocol/AppProcessRole.swift Shared/Protocol/PetHUDMirrorDocument.swift \
    Shared/Protocol/PetHUDApproval.swift Shared/Protocol/PetHUDTaskProjection.swift \
    Tests/PetHUDLifecycle/TaskSemanticsCheck.swift -o "${work:?}/tasks"
"${work:?}/tasks"
xcrun --sdk macosx swiftc -swift-version 5 -target arm64-apple-macos13.0 -I "$modules" \
    "${objects[@]}" Apelind/Session/Agent/AgentPluginRelay.swift \
    Tests/PetHUDLifecycle/PluginBubbleRelayCheck.swift -o "${work:?}/bubbles"
"${work:?}/bubbles"
xcrun --sdk macosx swiftc -swift-version 5 -target arm64-apple-macos13.0 -I "$modules" \
    "${objects[@]}" Apelind/Session/Agent/AgentPluginRelay.swift Apelind/Dispatch/AgentPluginHandler.swift \
    Tests/PetHUDLifecycle/PluginBubbleHandlerCheck.swift -o "${work:?}/handler"
"${work:?}/handler"
