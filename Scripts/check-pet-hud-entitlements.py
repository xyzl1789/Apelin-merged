#!/usr/bin/env python3
"""校验最终签名中的桌宠权限；不把输入配置等同于已签入产物。"""

import argparse
from pathlib import Path
import plistlib
import sys


PET_HUD_ENTITLEMENTS = (
    "com.apple.QuartzCore.displayable-context",
    "com.apple.springboard.accessibility-window-hosting",
    "com.apple.private.hid.client.event-monitor",
    "com.apple.private.hid.client.event-dispatch",
)


DIAGNOSTICS_ENTITLEMENTS = (
    "com.apple.QuartzCore.displayable-context",
    "com.apple.private.hid.client.event-dispatch",
)


def validate(entitlements, role):
    if role not in ("app", "helper", "diagnostics"):
        raise ValueError("未知的签名权限角色")
    if not isinstance(entitlements, dict):
        return ["签名权限必须是属性列表字典"]
    if role == "app":
        return [f"应用最终签名缺少启用的桌宠权限：{key}"
                for key in PET_HUD_ENTITLEMENTS if entitlements.get(key) is not True]
    # 诊断 worker 的截图及触摸工具原本使用这两项权限，不能借桌宠修复增删。
    allowed = DIAGNOSTICS_ENTITLEMENTS if role == "diagnostics" else ()
    errors = [f"辅助产物不得携带额外的桌宠权限：{key}"
              for key in PET_HUD_ENTITLEMENTS if key not in allowed and key in entitlements]
    errors += [f"诊断产物缺少原有显示输入权限：{key}"
               for key in allowed if entitlements.get(key) is not True]
    return errors


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("role", choices=("app", "helper", "diagnostics"))
    parser.add_argument("signed_entitlements", type=Path)
    args = parser.parse_args(argv)
    try:
        entitlements = plistlib.loads(args.signed_entitlements.read_bytes())
    except (OSError, ValueError, TypeError, plistlib.InvalidFileException):
        print("错误：无法读取有效的最终签名权限列表", file=sys.stderr)
        return 65
    errors = validate(entitlements, args.role)
    for error in errors:
        print(f"错误：{error}", file=sys.stderr)
    return 65 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
