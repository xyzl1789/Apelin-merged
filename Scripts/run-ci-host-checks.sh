#!/bin/bash
# 两条远端构建共用的前置回归；失败不得降级为仅编译或继续发布。
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RUNNER_TEMP:?}" "${GITHUB_RUN_ID:?}" "${GITHUB_RUN_ATTEMPT:?}"
[[ -d "$RUNNER_TEMP" && "$GITHUB_RUN_ID" =~ ^[0-9]+$ && "$GITHUB_RUN_ATTEMPT" =~ ^[0-9]+$ ]] || exit 64
log="${RUNNER_TEMP:?}/host-regressions.log"
scratch="${RUNNER_TEMP:?}/apelin-host-${GITHUB_RUN_ID:?}-${GITHUB_RUN_ATTEMPT:?}"
status=0
make harness "SWIFTPM_SCRATCH=${scratch:?}" 2>&1 | tee "${log:?}" || status=$?
if [[ "$status" -ne 0 ]]; then
    printf '::error title=宿主回归失败::make harness 未通过（退出码 %s），禁止后续打包与发布。\n' "$status"
    # 优先保留最前面的编译／断言诊断，再补末段；Python traceback 不得遮掉真正原因。
    while IFS= read -r line; do
        line="${line//%/%25}"
        line="${line//$'\r'/%0D}"
        printf '::error title=宿主回归诊断::%s\n' "${line:0:2000}"
    done < <(
        grep -E '(^|[[:space:]])(error:|fatal error:|Fatal error:|Precondition failed|FAIL:|ERROR:)' "${log:?}" | head -n 40 || true
        tail -n 20 "${log:?}"
    )
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        {
            printf '## 发布前宿主回归未通过\n\n```text\n'
            tail -n 80 "${log:?}"
            printf '\n```\n'
        } >> "${GITHUB_STEP_SUMMARY:?}"
    fi
    exit "$status"
fi
printf '::notice::完整宿主回归通过，允许继续编译与打包。\n'
