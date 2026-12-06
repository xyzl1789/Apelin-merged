#!/bin/bash
# 直接编译生产索引解析；安装接点是不会执行的测试替身。
set -euo pipefail
cd "$(dirname "$0")/.."
if ! command -v xcrun >/dev/null; then
    printf '此回归需要支持 Swift 6 的 Xcode；本机不能执行，未记为通过。\n' >&2
    exit 69
fi
mkdir -p .build
work="$(mktemp -d .build/plugin-catalog-policy.XXXXXX)"
: "${work:?}"
trap 'status=$?; if [[ $status -eq 0 ]]; then rm -rf -- "${work:?}"; else printf "失败产物保留于 %s\n" "${work:?}" >&2; fi' EXIT
xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos13.0 \
    Apelin/Service/PluginCatalogService.swift Tests/PluginManagementStore/PluginCatalogPolicyCheck.swift \
    -o "${work:?}/check"
ldid -S "${work:?}/check"
python3 -I -B -c 'import subprocess,sys; subprocess.run(sys.argv[1:],check=True,timeout=45)' "${PWD:?}/${work:?}/check"
