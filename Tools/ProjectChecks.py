#!/usr/bin/env python3
"""1.5.33 起的固定回归检查：版本、尺寸、按键安全、诊断包能力。"""
import json
import plistlib
import re
import pathlib
import sys

root = pathlib.Path(__file__).resolve().parent.parent
failures = []


def check(condition, message):
    if not condition:
        failures.append(message)


plist = plistlib.loads((root / "App/Info.plist").read_bytes())
version = plist.get("CFBundleShortVersionString", "")
build = plist.get("CFBundleVersion", "")
check(re.match(r"^\d+\.\d+\.\d+$", version), f"版本号格式异常: {version}")
check(str(build).isdigit(), f"build 不是数字: {build}")

receiver = (root / "App/ReceiverViewController.swift").read_text(encoding="utf-8")
check('name.contains("AE6 Pro")' in receiver and "width: 2048, height: 968" in receiver,
      "AE6 Pro 2048×968 尺寸分支缺失")
check("ZEEHO-d53115" in receiver, "AE5i 尺寸表缺少 ZEEHO-d53115")

controls = (root / "App/CarPlayControls.swift").read_text(encoding="utf-8")
check("0x2012" in controls and "绝不能映射" in controls,
      "AE6 Pro BACK 0x2012 安全注释缺失")
check("0x1107" in controls and ".siri" in controls, "长按确认 → Siri 映射缺失")

connection = (root / "App/TailingConnection.swift").read_text(encoding="utf-8")
check("StructuredEventLog.shared.record(\"pxc.rx\"" in connection,
      "控制通道 pxc.rx 记录缺失")

zip_code = receiver[receiver.find("enum SimpleZip"):]
check("let method: UInt16 = 0" in zip_code, "诊断包必须使用 store，deflate 曾产出坏包")
check("let useDeflate" not in zip_code, "诊断包禁止启用 deflate")

# 1.5.68：本地化文件必须是合法 JSON；40 FPS 档不能丢。
try:
    json.loads((root / "App/Localization/Localizable.xcstrings").read_text(encoding="utf-8"))
    catalog_ok = True
except Exception:
    catalog_ok = False
check(catalog_ok, "Localizable.xcstrings 不是合法 JSON")
profile = (root / "App/TailingDisplayProfile.swift").read_text(encoding="utf-8")
check("case fps40 = 40" in profile, "40 FPS 档缺失")

if failures:
    print("项目检查失败：")
    for item in failures:
        print(" -", item)
    sys.exit(1)
print(f"项目检查通过：版本 {version}（{build}）")
