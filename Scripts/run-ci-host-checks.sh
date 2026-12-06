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
    # 检查批注可由公开 API 读取；即使完整日志暂不可读，也保留真实失败末段。
    while IFS= read -r line; do
        line="${line//%/%25}"
        line="${line//$'\r'/%0D}"
        printf '::error title=宿主回归诊断::%s\n' "${line:0:2000}"
    done < <(tail -n 20 "${log:?}")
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
