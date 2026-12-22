#!/usr/bin/env python3
"""確認 Info.plist 的版本跟標籤一樣。用法：check_version.py <Info.plist> <標籤>"""
import plistlib
import sys

with open(sys.argv[1], "rb") as f:
    d = plistlib.load(f)
got = [d.get("CFBundleShortVersionString"), d.get("CFBundleVersion")]
if got != [sys.argv[2][1:]] * 2 or sys.argv[2][0] != "v":
    sys.exit("拒絕：Info.plist 的版本是 %s，標籤是 %s" % (got, sys.argv[2]))
